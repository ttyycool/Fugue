//! Read-only text and scroller for the paste confirmation. Keep this view's
//! selection and viewport independent from the terminal behind the sheet.
use super::*;
use gpui::{point, size, Bounds, Pixels, Point, ScrollHandle, TextLayout};
use std::{cell::RefCell, rc::Rc};

const LINE: f32 = 15.;
const TRACK_WIDTH: f32 = 11.;

#[derive(Clone, Copy)]
enum Drag {
    Text {
        pointer: Point<Pixels>,
        origin: (usize, usize),
        clicks: usize,
    },
    Thumb(Pixels),
}

#[derive(Default)]
pub(super) struct Review {
    text: String,
    anchor: usize,
    end: usize,
    // The same byte can be at the end of one soft-wrapped row or
    // the beginning of the next. Keep the side chosen by the gesture.
    downstream: bool,
    preferred_x: Option<Pixels>,
    scroll: ScrollHandle,
    // Store only a painted layout. Its origin includes that frame's scroll.
    painted: Rc<RefCell<Option<(TextLayout, Pixels)>>>,
    drag: Option<Drag>,
    #[cfg(windows)]
    capture: Option<Rc<std::cell::Cell<bool>>>,
    timer: Option<gpui::Task<()>>,
}

#[derive(Clone, Copy)]
struct Thumb {
    top: Pixels,
    height: Pixels,
    travel: Pixels,
}

fn thumb(height: Pixels, max: Pixels, offset: Pixels) -> Option<Thumb> {
    let track = height - px(6.);
    if max <= px(0.) || track <= px(18.) {
        return None;
    }
    let length = (track * (height / (height + max))).max(px(18.));
    let travel = track - length;
    let top = px(3.) + travel * (-offset / max).clamp(0., 1.);
    (travel > px(0.)).then_some(Thumb {
        top,
        height: length,
        travel,
    })
}

fn boundary(text: &str, index: usize) -> usize {
    if index >= text.len() {
        return text.len();
    }
    text.grapheme_indices(true)
        .take_while(|(i, _)| *i <= index)
        .last()
        .map_or(0, |(i, _)| i)
}

fn unit(text: &str, index: usize, clicks: usize) -> Range<usize> {
    let start = boundary(text, index);
    if clicks >= 3 {
        let lo = text[..start].rfind('\n').map_or(0, |i| i + 1);
        let hi = text[start..]
            .find('\n')
            .map_or(text.len(), |i| start + i + 1);
        return lo..hi;
    }
    if clicks == 2 {
        if let Some((i, word)) = text
            .split_word_bound_indices()
            .find(|(i, s)| start < i + s.len())
        {
            return i..i + word.len();
        }
    }
    start..start
}

// NSTextView extends a double/triple click in whole words/lines. Preserve
// the original unit when the pointer crosses it or autoscroll reverses.
fn extend_unit(origin: (usize, usize), target: Range<usize>) -> (usize, usize) {
    if target.start < origin.0 {
        (origin.1, target.start)
    } else {
        (origin.0, target.end.max(origin.1))
    }
}

fn caret(layout: &TextLayout, text: &str, index: usize, downstream: bool) -> Option<Point<Pixels>> {
    let p = layout.position_for_index(index)?;
    if downstream && index < text.len() && text.as_bytes()[index] != b'\n' {
        // TextLayout returns the upstream position at a wrap. Only move
        // to the following row if the next grapheme actually starts there.
        let next = settings_line::Line::step(text, index, false, false);
        if let Some(after) = layout.position_for_index(next).filter(|q| q.y > p.y) {
            return Some(point(layout.bounds().left(), after.y));
        }
    }
    Some(p)
}

fn row_hit(layout: &TextLayout, text: &str, mut p: Point<Pixels>) -> (usize, bool) {
    // A pointer exactly on a line boundary otherwise resolves to the
    // start of the preceding paragraph in GPUI's wrapped line layout.
    let top = layout.bounds().top();
    let height = layout.line_height();
    if height <= px(0.) {
        return (0, false);
    }
    p.y = top + height * (((p.y - top) / height).floor() + 0.5);
    let index = layout.index_for_position(p).unwrap_or_else(|i| i);
    let index = boundary(text, index);
    let downstream = layout.position_for_index(index).is_some_and(|q| p.y >= q.y + height);
    (index, downstream)
}

impl Review {
    pub(super) fn new(text: String) -> Self {
        Self {
            text,
            ..Default::default()
        }
    }

    fn range(&self) -> Range<usize> {
        self.anchor.min(self.end)..self.anchor.max(self.end)
    }

    pub(super) fn selected(&self) -> &str {
        &self.text[self.range()]
    }

    pub(super) fn release(&mut self) {
        self.drag = None;
        self.timer = None;
        #[cfg(windows)]
        { self.capture = None; }
    }

    #[cfg(windows)]
    fn watch_capture(&mut self, w: &mut Window, cx: &mut Context<FugueWorkspace>) {
        if self.drag.is_none() {
            return;
        }
        let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
        let live = Rc::new(std::cell::Cell::new(true));
        let cancelled = crate::chrome::capture_drag(hwnd, &live);
        self.capture = Some(live);
        cx.spawn_in(w, async move |owner, cx| {
            if cancelled.await.is_ok() {
                let _ = owner.update_in(cx, |v, _, cx| {
                    if let Some(req) = &mut v.paste_prompt {
                        if req.review.capture_lost() {
                            req.review.release();
                            cx.notify();
                        }
                    }
                });
            }
        }).detach();
    }

    fn capture_lost(&self) -> bool {
        #[cfg(windows)]
        { self.capture.as_ref().is_some_and(|live| !live.get()) }
        #[cfg(not(windows))]
        { false }
    }

    fn scroll_by(&self, distance: Pixels) -> bool {
        let old = self.scroll.offset().y;
        let y = (old - distance).clamp(-self.scroll.max_offset().height, px(0.));
        if y == old {
            return false;
        }
        self.scroll.set_offset(point(px(0.), y));
        true
    }

    fn reveal(&self) {
        let painted = self.painted.borrow();
        let Some((layout, offset)) = painted.as_ref() else {
            return;
        };
        let Some(p) = caret(layout, &self.text, self.end, self.downstream) else {
            return;
        };
        let y = p.y + self.scroll.offset().y - *offset;
        let bounds = self.scroll.bounds();
        let top = bounds.top() + px(6.);
        let bottom = (bounds.bottom() - px(6. + LINE)).max(top);
        self.scroll_by(y - y.clamp(top, bottom));
    }

    fn extend_rows(&mut self, distance: Pixels) {
        let painted = self.painted.borrow();
        let Some((layout, _)) = painted.as_ref() else { return };
        let Some(p) = caret(layout, &self.text, self.end, self.downstream) else { return };
        // Use the same painted layout for both conversions. A pending
        // scroll changes its offset, but not the location of the next row.
        let left = self.scroll.bounds().left();
        let column = *self.preferred_x.get_or_insert(p.x - left);
        let next = point(left + column, p.y + px(LINE * 0.5) + distance);
        (self.end, self.downstream) = row_hit(layout, &self.text, next);
        drop(painted);
        self.reveal();
    }

    fn row_edge(&self, home: bool) -> usize {
        if let Some((layout, _)) = self.painted.borrow().as_ref() {
            if let Some(p) = caret(layout, &self.text, self.end, self.downstream) {
                let bounds = layout.bounds();
                let x = if home { bounds.left() - px(1.) } else { bounds.right() + px(1.) };
                return row_hit(layout, &self.text, point(x, p.y + layout.line_height() * 0.5)).0;
            }
        }
        // An immediate shortcut can arrive before the first painted layout.
        if home {
            self.text[..self.end].rfind('\n').map_or(0, |i| i + 1)
        } else {
            self.text[self.end..].find('\n').map_or(self.text.len(), |i| self.end + i)
        }
    }

    pub(super) fn key(&mut self, k: &gpui::Keystroke) {
        self.release();
        let ctrl = k.modifiers.control;
        let shift = k.modifiers.shift;
        let max = self.scroll.max_offset().height;
        let page = (self.scroll.bounds().size.height - px(LINE)).max(px(LINE));
        if shift && matches!(k.key.as_str(), "up" | "down" | "pageup" | "pagedown") {
            let distance = match k.key.as_str() {
                "up" => -px(LINE),
                "down" => px(LINE),
                "pageup" => -page,
                _ => page,
            };
            self.extend_rows(distance);
            return;
        }
        self.preferred_x = None;
        match k.key.as_str() {
            "a" if ctrl => {
                self.anchor = 0;
                self.end = self.text.len();
                self.downstream = false;
            }
            "home" | "end" if shift => {
                let home = k.key == "home";
                self.end = match (ctrl, home) {
                    (true, true) => 0,
                    (true, false) => self.text.len(),
                    (false, _) => self.row_edge(home),
                };
                self.downstream = home;
                self.reveal();
            }
            "left" | "right" if shift => {
                self.end = settings_line::Line::step(&self.text, self.end, k.key == "left", ctrl);
                self.downstream = k.key == "left";
                self.reveal();
            }
            "home" => {
                self.scroll_by(-max);
            }
            "end" => {
                self.scroll_by(max);
            }
            "pageup" => {
                self.scroll_by(-page);
            }
            "pagedown" => {
                self.scroll_by(page);
            }
            "up" => {
                self.scroll_by(-px(LINE));
            }
            "down" => {
                self.scroll_by(px(LINE));
            }
            _ => {}
        }
    }

    fn hit(&self, mut p: Point<Pixels>) -> (usize, bool) {
        let painted = self.painted.borrow();
        let Some((layout, offset)) = painted.as_ref() else {
            return (0, false);
        };
        p.y += *offset - self.scroll.offset().y;
        row_hit(layout, &self.text, p)
    }

    fn down(&mut self, e: &MouseDownEvent) {
        self.release();
        let b = self.scroll.bounds();
        let max = self.scroll.max_offset().height;
        if let Some(t) = thumb(b.size.height, max, self.scroll.offset().y)
            .filter(|_| e.position.x >= b.right() - px(TRACK_WIDTH))
        {
            let y = e.position.y - b.top();
            if y < t.top || y > t.top + t.height {
                let page = b.size.height - px(LINE);
                self.scroll_by(if y < t.top { -page } else { page });
            } else {
                self.drag = Some(Drag::Thumb(y - t.top));
            }
            return;
        }
        let (index, downstream) = self.hit(e.position);
        let range = unit(&self.text, index, e.click_count);
        self.preferred_x = None;
        let origin = if e.modifiers.shift {
            (self.anchor, self.anchor)
        } else {
            (range.start, range.end)
        };
        (self.anchor, self.end) = extend_unit(origin, range);
        self.downstream = self.end == index && downstream;
        self.drag = Some(Drag::Text {
            pointer: e.position,
            origin,
            clicks: e.click_count,
        });
    }

    fn extend(&mut self, step: bool) -> bool {
        if self.capture_lost() {
            return false;
        }
        let Some(Drag::Text { pointer: mut p, origin, clicks }) = self.drag else {
            return false;
        };
        let b = self.scroll.bounds();
        if b.size.height <= px(14.) || self.painted.borrow().is_none() {
            return false;
        }
        let outside = p.y - p.y.clamp(b.top(), b.bottom());
        let moving = outside != px(0.)
            && (!step
                || self.scroll_by(px(f32::from(outside).signum()
                    * LINE
                    * (1. + f32::from(outside).abs() / 40.).min(4.))));
        p.y = p.y.clamp(b.top() + px(7.), b.bottom() - px(7.));
        let (index, downstream) = self.hit(p);
        (self.anchor, self.end) = extend_unit(origin, unit(&self.text, index, clicks));
        self.downstream = self.end == index && downstream;
        moving
    }

    fn track_thumb(&self, y: Pixels, grab: Pixels) {
        let b = self.scroll.bounds();
        let max = self.scroll.max_offset().height;
        if let Some(t) = thumb(b.size.height, max, self.scroll.offset().y) {
            let ratio = (y - b.top() - grab - px(3.)) / t.travel;
            self.scroll.set_offset(point(px(0.), -max * ratio.clamp(0., 1.)));
        }
    }

    fn finish(&mut self, position: Point<Pixels>) {
        // A final WM_MOUSEMOVE may be coalesced with WM_LBUTTONUP. Apply
        // its coordinates once without advancing the autoscroll clock.
        if !self.capture_lost() {
            match self.drag {
                Some(Drag::Thumb(grab)) => self.track_thumb(position.y, grab),
                Some(Drag::Text { pointer, origin, clicks }) if pointer != position => {
                    self.drag = Some(Drag::Text { pointer: position, origin, clicks });
                    self.extend(false);
                }
                _ => {}
            }
        }
        self.release();
    }

    fn motion(&mut self, opened: Instant, e: &MouseMoveEvent, cx: &mut Context<FugueWorkspace>) {
        if !e.dragging() || self.capture_lost() {
            let was_dragging = self.drag.is_some();
            self.release();
            if was_dragging {
                cx.notify();
            }
            return;
        }
        match self.drag {
            Some(Drag::Thumb(grab)) => self.track_thumb(e.position.y, grab),
            Some(Drag::Text { origin, clicks, .. }) => {
                self.drag = Some(Drag::Text { pointer: e.position, origin, clicks });
                if !self.extend(self.timer.is_none()) {
                    self.timer = None;
                } else if self.timer.is_none() {
                    self.timer = Some(cx.spawn(async move |weak, cx| loop {
                        cx.background_executor()
                            .timer(Duration::from_millis(40))
                            .await;
                        let keep = weak.update(cx, |v, cx| {
                            let Some(req) = v.paste_prompt.as_mut().filter(|r| r.started == opened) else {
                                return false;
                            };
                            let moving = req.review.extend(true);
                            if !moving {
                                req.review.timer = None;
                            }
                            cx.notify();
                            moving
                        });
                        if !keep.unwrap_or(false) {
                            break;
                        }
                    }));
                }
            }
            None => return,
        }
        cx.notify();
    }

    pub(super) fn view(
        &self,
        ws: &FugueWorkspace,
        opened: Option<Instant>,
        cx: &mut Context<FugueWorkspace>,
    ) -> impl IntoElement {
        let live = opened.is_some();
        let t = ws.theme();
        let highlight = gpui::HighlightStyle {
            background_color: Some(t.accent_solid),
            color: Some(t.accent_on_solid),
            ..Default::default()
        };
        let text = gpui::StyledText::new(self.text.clone())
            .with_highlights((!self.range().is_empty()).then_some((self.range(), highlight)));
        let layout = text.layout().clone();
        let painted = self.painted.clone();
        let scroll = self.scroll.clone();
        let rail = scroll.clone();
        let held = matches!(self.drag, Some(Drag::Thumb(_)));
        div()
            .relative()
            .w_full()
            .h(px(110.))
            .flex_shrink_0()
            .child(
                div()
                    .id("paste-preview")
                    .size_full()
                    .rounded(px(6.))
                    .border_1()
                    .border_color(t.border)
                    .bg(t.background)
                    .when_else(live, |d| d.overflow_y_scroll().cursor_text(), |d| d.overflow_hidden())
                    .track_scroll(&self.scroll)
                    .p(px(6.))
                    .pr(px(12.))
                    .text_size(px(11.))
                    .line_height(px(LINE))
                    .font(gpui::font(crate::typography::default_family()))
                    .child(text)
                    .when_some(opened, |d, opened| d.on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |v, e: &MouseDownEvent, _w, cx| {
                            cx.stop_propagation();
                            if let Some(req) = v.paste_prompt.as_mut().filter(|r| r.started == opened) {
                                req.review.down(e);
                                #[cfg(windows)]
                                req.review.watch_capture(_w, cx);
                                cx.notify();
                            }
                        }),
                    )),
            )
            .child(
                gpui::canvas(
                    move |b, w, _| {
                        if !live || thumb(b.size.height, rail.max_offset().height, rail.offset().y).is_none() {
                            return None;
                        }
                        let bounds = Bounds::new(
                            point(b.right() - px(TRACK_WIDTH), b.top()),
                            size(px(TRACK_WIDTH), b.size.height),
                        );
                        Some(w.insert_hitbox(bounds, Default::default()))
                    },
                    move |b, track_hit, w, _| {
                        if let Some(hit) = track_hit {
                            w.set_cursor_style(gpui::CursorStyle::Arrow, &hit);
                        }
                        let y = scroll.offset().y;
                        *painted.borrow_mut() = Some((layout, y));
                        if let Some(track) = thumb(b.size.height, scroll.max_offset().height, y) {
                            let rect = Bounds::new(
                                point(b.right() - px(8.), b.top() + track.top),
                                size(px(5.), track.height),
                            );
                            w.paint_quad(
                                gpui::fill(rect, t.fg_alpha(if held { 0.60 } else { 0.34 }))
                                    .corner_radii(px(2.5)),
                            );
                        }
                    },
                )
                .absolute()
                .inset_0(),
            )
    }
}

impl FugueWorkspace {
    pub(super) fn move_review(
        &mut self,
        opened: Instant,
        e: &MouseMoveEvent,
        cx: &mut Context<Self>,
    ) {
        if let Some(req) = self.paste_prompt.as_mut().filter(|r| r.started == opened) {
            req.review.motion(opened, e, cx);
        }
        cx.stop_propagation();
    }
    pub(super) fn release_review(
        &mut self,
        opened: Instant,
        e: &MouseUpEvent,
        cx: &mut Context<Self>,
    ) {
        if let Some(req) = self.paste_prompt.as_mut().filter(|r| r.started == opened) {
            req.review.finish(e.position);
            cx.notify();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_word_line_and_character_offsets_do_not_split_graphemes() {
        let text = "shell e\u{301} 👩‍💻\n第二行";
        assert_eq!(&text[unit(text, 2, 2)], "shell");
        assert_eq!(&text[unit(text, 9, 3)], "shell e\u{301} 👩‍💻\n");
        assert_eq!(&text[unit(text, text.len(), 3)], "第二行");
        for i in 0..text.len() {
            let x = boundary(text, i);
            assert!(x <= i && text.is_char_boundary(x));
        }
        let emoji = text.find('👩').unwrap();
        assert_eq!(boundary(text, emoji + 5), emoji);
    }

    #[test]
    fn word_and_line_drags_keep_the_original_unit_when_reversing() {
        let text = "start e\u{301}cho end\nsecond\nlast";
        let word = unit(text, 7, 2);
        let origin = (word.start, word.end);
        assert_eq!(&text[word], "e\u{301}cho");
        let (a, b) = extend_unit(origin, unit(text, 1, 2));
        assert_eq!(&text[b..a], "start e\u{301}cho");
        let (a, b) = extend_unit(origin, unit(text, 10, 2));
        assert_eq!(&text[a..b], "e\u{301}cho");
        let (a, b) = extend_unit(origin, unit(text, text.find("end").unwrap(), 2));
        assert_eq!(&text[a..b], "e\u{301}cho end");
        let line = unit(text, text.find("second").unwrap(), 3);
        let origin = (line.start, line.end);
        let (a, b) = extend_unit(origin, unit(text, 0, 3));
        assert_eq!(&text[b..a], "start e\u{301}cho end\nsecond\n");
        let (a, b) = extend_unit(origin, unit(text, text.len(), 3));
        assert_eq!(&text[a..b], "second\nlast");
    }

    #[test]
    fn extending_by_word_follows_windows_editor_boundaries() {
        let mut review = Review::new("start   e\u{301}cho next".into());
        let right = gpui::Keystroke::parse("ctrl-shift-right").unwrap();
        review.key(&right);
        assert_eq!(review.selected(), "start   ");
        review.key(&right);
        assert_eq!(review.selected(), "start   e\u{301}cho ");
        review.key(&gpui::Keystroke::parse("ctrl-shift-left").unwrap());
        assert_eq!(review.selected(), "start   ");
    }

    #[test]
    fn shift_selection_moves_by_full_characters_and_lines() {
        let mut review = Review::new("中e\u{301}👩‍💻\nnext".into());
        for expected in ["中", "中e\u{301}", "中e\u{301}👩‍💻"] {
            review.key(&gpui::Keystroke::parse("shift-right").unwrap());
            assert_eq!(review.selected(), expected);
        }
        review.key(&gpui::Keystroke::parse("shift-left").unwrap());
        assert_eq!(review.selected(), "中e\u{301}");
        review.key(&gpui::Keystroke::parse("shift-end").unwrap());
        assert_eq!(review.selected(), "中e\u{301}👩‍💻");
        review.key(&gpui::Keystroke::parse("ctrl-shift-end").unwrap());
        assert_eq!(review.selected(), review.text);
    }

    #[test]
    fn row_edges_keep_the_document_shortcuts_before_the_first_paint() {
        let mut review = Review::new("abc\n中文e\u{301}\nend".into());
        for (key, expected) in [
            ("shift-end", "abc"),
            ("shift-right", "abc\n"),
            ("shift-end", "abc\n中文e\u{301}"),
            ("shift-home", "abc\n"),
            ("ctrl-shift-end", "abc\n中文e\u{301}\nend"),
            ("ctrl-shift-home", ""),
        ] {
            review.key(&gpui::Keystroke::parse(key).unwrap());
            assert_eq!(review.selected(), expected);
        }
    }

    #[cfg(windows)]
    #[test]
    fn cancelled_preview_drag_ignores_a_late_release() {
        let mut review = Review::new("alpha beta".into());
        review.end = 5;
        review.drag = Some(Drag::Text {
            pointer: point(px(10.), px(12.)),
            origin: (0, 0),
            clicks: 1,
        });
        review.capture = Some(Rc::new(std::cell::Cell::new(false)));
        review.finish(point(px(300.), px(130.)));
        assert_eq!(review.selected(), "alpha");
        assert!(review.drag.is_none() && review.capture.is_none() && review.timer.is_none());
    }

    #[test]
    fn short_text_has_no_thumb_and_long_text_reaches_both_ends() {
        assert!(thumb(px(110.), px(0.), px(0.)).is_none());
        for max in [15., 310., 7000.] {
            let top = thumb(px(110.), px(max), px(0.)).unwrap();
            let bottom = thumb(px(110.), px(max), px(-max)).unwrap();
            assert!(top.height >= px(18.) && top.height == bottom.height);
            assert_eq!(top.top, px(3.));
            assert!((f32::from(bottom.top + bottom.height) - 107.).abs() < 0.001);
        }
    }
}
