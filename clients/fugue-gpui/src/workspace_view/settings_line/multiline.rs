//! Wrapped field geometry is shared by painting, selection, keyboard navigation and IME.
use super::*;

const HEIGHT: f32 = 17.;
struct Row {
    range: Range<usize>,
    line: ShapedLine,
}
impl Row {
    fn x(&self, i: usize) -> Pixels {
        self.line
            .x_for_index(i.clamp(self.range.start, self.range.end) - self.range.start)
    }
    fn at(&self, x: Pixels) -> usize {
        self.range.start
            + self
                .line
                .closest_index_for_x(x.max(px(0.)))
                .min(self.range.len())
    }
}

#[derive(Default)]
pub(super) struct Document {
    bounds: Bounds<Pixels>,
    rows: Vec<Row>,
    prompt: bool,
    scroll: Pixels,
    follow: bool,
    preferred_x: Option<Pixels>,
    // An insertion point at a soft break can belong to either visual row.
    upstream: bool,
}
impl Document {
    fn height(&self) -> f32 {
        if self.prompt { 21. } else { HEIGHT }
    }
    fn row(&self, i: usize) -> usize {
        let n = self
            .rows
            .partition_point(|r| r.range.start <= i)
            .saturating_sub(1);
        if self.upstream && n > 0 && self.rows[n - 1].range.end == i {
            n - 1
        } else {
            n
        }
    }
    fn max_scroll(&self) -> Pixels {
        (px(self.height() * self.rows.len() as f32) - self.bounds.size.height).max(px(0.))
    }
    fn y(&self, n: usize) -> Pixels {
        self.bounds.top() - self.scroll + px(n as f32 * self.height())
    }
    pub(super) fn hit(&self, p: Point<Pixels>) -> (usize, bool) {
        let index = ((p.y - self.y(0)) / px(self.height())) as usize;
        let n = index.min(self.rows.len().saturating_sub(1));
        let Some(row) = self.rows.get(n) else { return (0, false) };
        let at = row.at(p.x - self.bounds.left());
        // At a soft break the next row has the very same byte offset.
        let upstream = self.rows.get(n + 1).is_some_and(|next| next.range.start == at);
        (at, upstream)
    }
    pub(super) fn rect(&self, range: Range<usize>) -> Option<Bounds<Pixels>> {
        let n = self.row(range.start);
        let row = self.rows.get(n)?;
        let y = self.y(n).clamp(
            self.bounds.top(),
            (self.bounds.bottom() - px(self.height())).max(self.bounds.top()),
        );
        Some(field_rect(
            Bounds::new(
                point(self.bounds.left(), y),
                size(self.bounds.size.width, px(self.height())),
            ),
            self.bounds.left(),
            &row.line,
            range
                .start
                .saturating_sub(row.range.start)
                .min(row.range.len())
                ..range
                    .end
                    .saturating_sub(row.range.start)
                    .min(row.range.len()),
        ))
    }
    fn navigate(&self, i: usize, key: &str) -> Option<(usize, Option<Pixels>, bool)> {
        let current = self.row(i);
        let row = self.rows.get(current)?;
        if key == "home" {
            return Some((row.range.start, None, false));
        }
        if key == "end" {
            return Some((row.range.end, None, true));
        }
        let x = self.preferred_x.unwrap_or_else(|| row.x(i));
        let step = if key.starts_with("page") {
            (self.bounds.size.height / px(self.height())).floor().max(1.) as usize
        } else {
            1
        };
        let n = if key.ends_with("up") {
            current.saturating_sub(step)
        } else {
            (current + step).min(self.rows.len() - 1)
        };
        let next = &self.rows[n];
        let pos = if n != current {
            next.at(x)
        } else if key.ends_with("up") {
            0
        } else {
            next.range.end
        };
        Some((pos, Some(x), pos == next.range.end))
    }
    fn shape(&mut self, text: &str, font_size: Pixels, color: gpui::Hsla, window: &Window) {
        self.rows.clear();
        let width = (self.bounds.size.width - px(3.)).max(px(20.));
        let font = window.text_style().font();
        let run = |len| TextRun {
            len,
            font: font.clone(),
            color,
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        let mut offset = 0;
        for paragraph in text.split('\n') {
            let mut start = 0;
            let mut emit = |end: usize| {
                let line = window.text_system().shape_line(
                    paragraph[start..end].to_owned().into(),
                    font_size,
                    &[run(end - start)],
                    None,
                );
                self.rows.push(Row {
                    range: offset + start..offset + end,
                    line,
                });
                start = end;
            };
            if !paragraph.is_empty() {
                if let Ok(lines) = window.text_system().shape_text(
                    paragraph.to_owned().into(),
                    font_size,
                    &[run(paragraph.len())],
                    Some(width),
                    None,
                ) {
                    if let Some(line) = lines.first() {
                        let mut breaks = line.wrap_boundaries().iter().peekable();
                        for (index, _) in paragraph.grapheme_indices(true) {
                            let mut wrap = false;
                            while let Some(b) = breaks.peek() {
                                if line.runs()[b.run_ix].glyphs[b.glyph_ix].index > index {
                                    break;
                                }
                                breaks.next();
                                wrap = true;
                            }
                            if wrap && index != 0 {
                                emit(index);
                            }
                        }
                    }
                }
            }
            emit(paragraph.len());
            offset += paragraph.len() + 1;
        }
    }
}

impl Line {
    pub fn enable_prompt(&mut self) {
        self.enable_multiline();
        self.document.as_ref().unwrap().borrow_mut().prompt = true;
    }

    // Measure with the same soft breaks as paint, including the composition.
    // Never replace the last painted bounds before hit testing and IME use them.
    pub fn prompt_height(&self, value: &str, width: Pixels, w: &Window) -> Pixels {
        let mut doc = Document { prompt: true, ..Default::default() };
        doc.bounds.size.width = width;
        doc.shape(&self.displayed(value).0, px(13.5), gpui::black(), w);
        px((doc.rows.len() as f32 * doc.height() + 6.).clamp(54., 208.))
    }

    // DeckPromptEditor checks the start of the selection for Up and its
    // end for Down. Soft wraps and the last painted layout do not count.
    pub fn at_prompt_edge(&self, text: &str, up: bool) -> bool {
        let range = self.selection.range();
        let bytes = text.as_bytes();
        let outside = if up {
            &bytes[..range.start.min(bytes.len())]
        } else {
            &bytes[range.end.min(bytes.len())..]
        };
        !outside.contains(&b'\n')
    }

    pub fn enable_multiline(&mut self) {
        self.document.get_or_insert_with(Default::default);
    }
    pub(super) fn reveal_cursor(&self) {
        if let Some(doc) = &self.document {
            let mut doc = doc.borrow_mut();
            doc.preferred_x = None;
            doc.upstream = false;
            doc.follow = true;
        }
    }
    pub(super) fn move_to_hit(&mut self, at: usize, upstream: bool, extend: bool) -> bool {
        // Dragging from the end of a row to the start of the next can
        // move the caret without changing either selection endpoint.
        if self.drag && self.selection.head == at
            && self.document.as_ref().is_some_and(|d| d.borrow().upstream) == upstream
        {
            return false;
        }
        self.move_to(at, extend);
        if let Some(doc) = &self.document {
            doc.borrow_mut().upstream = upstream;
        }
        true
    }
    pub(super) fn move_row(&mut self, text: &str, key: &str, shift: bool) {
        let Some(doc) = self.document.clone() else {
            return;
        };
        let i = boundary(text, self.selection.head);
        let dest = doc.borrow().navigate(i, key);
        if let Some((pos, preferred, upstream)) = dest {
            self.move_to(boundary(text, pos), shift);
            let mut doc = doc.borrow_mut();
            doc.preferred_x = preferred;
            doc.upstream = upstream;
        } else {
            self.move_to(
                if matches!(key, "home" | "up" | "pageup") {
                    0
                } else {
                    text.len()
                },
                shift,
            );
        }
    }
    pub fn scroll_rows(&self, delta: Pixels) -> bool {
        let Some(doc) = &self.document else {
            return false;
        };
        let mut doc = doc.borrow_mut();
        let prev = doc.scroll;
        doc.scroll = (prev - delta).clamp(px(0.), doc.max_scroll());
        doc.follow = false;
        prev != doc.scroll
    }
    pub fn multiline(
        &self,
        value: &str,
        hint: impl Into<gpui::SharedString>,
        focused: bool,
        mono: bool,
        t: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        let hint = hint.into();
        let doc = self.document.clone().expect("multiline field");
        let layout = self.layout.clone();
        let (text, sel, marked) = self.displayed(value);
        let caret = focused && self.caret_phase().0;
        div().size_full().overflow_hidden().child(
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, win, cx| {
                    layout.borrow_mut().bounds = bounds;
                    let mut d = doc.borrow_mut();
                    let resize = d.bounds.size.width != bounds.size.width;
                    d.bounds = bounds;
                    let height = d.height();
                    let font_size = px(if d.prompt { 13.5 } else if mono { 11.5 } else { 12. });
                    d.shape(&text, font_size, t.foreground, win);
                    let active = focused && super::editor_window_active(win, cx);
                    let n = d.row(sel.head);
                    if focused && (d.follow || resize) {
                        let top = px(height * n as f32);
                        d.scroll = d.scroll.min(top).max(top + px(height) - bounds.size.height);
                    }
                    d.follow = false;
                    d.scroll = d.scroll.clamp(px(0.), d.max_scroll());
                    let left = bounds.left();
                    let range = sel.range();
                    if text.is_empty() {
                        for (i, label) in hint.split('\n').enumerate() {
                            let line = win.text_system().shape_line(
                                label.to_owned().into(),
                                font_size,
                                &[TextRun {
                                    len: label.len(),
                                    font: win.text_style().font(),
                                    color: if d.prompt { t.secondary } else { t.secondary.opacity(if mono { 0.6 } else { 0.7 }) },
                                    background_color: None,
                                    underline: None,
                                    strikethrough: None,
                                }],
                                None,
                            );
                            let _ = line.paint(point(left, d.y(i)), px(height), win, cx);
                        }
                    }
                    for (i, r) in d.rows.iter().enumerate() {
                        let y = d.y(i);
                        if y >= bounds.bottom() {
                            break;
                        }
                        if y + px(height) <= bounds.top() {
                            continue;
                        }
                        let x = |k| left + r.x(k);
                        if active
                            && !range.is_empty()
                            && range.start <= r.range.end
                            && range.end > r.range.start
                        {
                            let right = x(range.end)
                                + if range.end > r.range.end {
                                    px(4.)
                                } else {
                                    px(0.)
                                };
                            win.paint_quad(gpui::fill(
                                Bounds::new(
                                    point(x(range.start), y),
                                    size((right - x(range.start)).max(px(0.)), px(height)),
                                ),
                                t.accent_solid.opacity(0.27),
                            ));
                        }
                        let _ = r.line.paint(point(left, y), px(height), win, cx);
                        if let Some(mark) = &marked {
                            if mark.start < r.range.end && mark.end > r.range.start {
                                win.paint_quad(gpui::fill(
                                    Bounds::new(
                                        point(x(mark.start), y + px(height - 1.)),
                                        size((x(mark.end) - x(mark.start)).max(px(1.)), px(1.)),
                                    ),
                                    t.foreground,
                                ));
                            }
                        }
                        if active && caret && i == n && range.is_empty() {
                            win.paint_quad(gpui::fill(
                                Bounds::new(
                                    point(x(sel.head), y + px(1.)),
                                    size(px(1.5), px(height - 2.)),
                                ),
                                if d.prompt { t.accent_solid } else { rgb(if t.dark { 0x3488ff } else { 0x3478f6 }).into() },
                            ));
                        }
                    }
                    #[cfg(windows)]
                    if active && marked.is_some() {
                        if let Some(rect) = d.rect(sel.head..sel.head) {
                            crate::terminal::ime::defer_candidates(win, cx, rect);
                        }
                    }
                    if d.max_scroll() > px(0.) {
                        let h = bounds.size.height;
                        let thumb = (h * (h / (h + d.max_scroll()))).max(px(16.));
                        let top = bounds.top() + (h - thumb) * (d.scroll / d.max_scroll());
                        win.paint_quad(gpui::fill(
                            Bounds::new(point(bounds.right() - px(3.), top), size(px(3.), thumb)),
                            t.fg_alpha(0.23),
                        ));
                    }
                },
            )
            .size_full(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn drag_across_a_soft_break_updates_affinity_at_the_same_offset() {
        let mut line = Line::default();
        line.enable_prompt();
        line.move_to_hit(3, true, false);
        line.drag = true;
        assert!(!line.move_to_hit(3, true, true));
        assert!(line.move_to_hit(3, false, true));
        assert_eq!(line.selection, Selection::collapsed(3));
        assert!(!line.document.as_ref().unwrap().borrow().upstream);
        assert!(line.move_to_hit(3, true, true));
        assert!(line.document.as_ref().unwrap().borrow().upstream);
    }
    #[test]
    fn prompt_arrows_use_logical_lines_and_both_selection_edges() {
        let mut line = Line::default();
        line.enable_prompt();
        let text = "首行\n🧭\n末行";
        line.focus(text, false);
        assert!(!line.at_prompt_edge(text, true));
        assert!(line.at_prompt_edge(text, false));
        let first = text.find('🧭').unwrap();
        let last = text.find('末').unwrap();
        line.selection = Selection::collapsed(first);
        assert!(!line.at_prompt_edge(text, true));
        assert!(!line.at_prompt_edge(text, false));
        for (anchor, head) in [(0, last), (last, 0)] {
            line.selection = Selection { anchor, head };
            assert!(line.at_prompt_edge(text, true));
            assert!(line.at_prompt_edge(text, false));
        }
        line.selection = Selection::collapsed(0);
        assert!(line.at_prompt_edge(text, true));
        assert!(!line.at_prompt_edge(text, false));
        let long = "没有换行".repeat(100);
        line.focus(&long, false);
        assert!(line.at_prompt_edge(&long, true));
        assert!(line.at_prompt_edge(&long, false));
    }
    #[test]
    fn multiline_utf16_replacement_preserves_newlines_tabs_and_undo() {
        let mut line = Line::default();
        line.enable_multiline();
        let mut text = String::new();
        line.commit(&mut text, None, "a\r\n🧭\r\ttext", false);
        assert_eq!(text, "a\n🧭\n\ttext");
        line.mark(&text, Some(1..5), "中文", Some(1..1));
        assert_eq!(line.marked(&text), Some(1..3));
        assert_eq!(line.platform_selection(&text).range, 2..2);
        line.commit(&mut text, None, "下\n一", false);
        assert_eq!(text, "a下\n一\ttext");
        line.history(&mut text, false);
        assert_eq!(text, "a\n🧭\n\ttext");
        assert_eq!(line.platform_selection(&text).range, 1..5);
        line.history(&mut text, true);
        assert_eq!(text, "a下\n一\ttext");
        let mut plain = Line::default();
        let mut single = String::new();
        plain.commit(&mut single, None, "a\nb\tc", false);
        assert_eq!(single, "a b c");
    }
}
