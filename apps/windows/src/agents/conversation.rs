//! The timeline uses the same source strings for Copy as the transcript.
//! Selection, in contrast, follows visible UTF-8 text across Markdown blocks.
use super::markdown::{Block, Document, Link, Mark, Piece};
use super::*;
use std::collections::HashMap;
mod events;
mod grid;
pub(super) mod photos;
mod selection;
pub(super) mod subagent;
pub(super) mod work;

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
struct Cursor {
    row: usize,
    piece: usize,
    offset: usize,
}
#[derive(Default)]
pub(super) struct Timeline {
    docs: Vec<Document>,
    // Geometry is reusable only for the unchanged prefix of the last layout.
    pub(super) measured: usize,
    work: work::Log,
    sections: grid::Sections,
    expanded: HashSet<(usize, usize)>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    fold_button: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    quote_button: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    last_layout: std::cell::RefCell<Option<gpui::TextLayout>>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    sample_layouts: std::cell::RefCell<HashMap<(usize, usize), gpui::TextLayout>>,
    selection: Option<(Cursor, Cursor)>,
    dragging: bool,
    tracker: selection::Tracker,
    hot_link: Option<(usize, usize)>,
    hover: HashMap<usize, (Instant, f32, bool)>,
    copied: HashMap<(usize, Option<usize>), Instant>,
}
impl Timeline {
    // Paging adds rows above the visible answer. Keep that answer's expanded
    // sections and text selection attached to the same document.
    pub(super) fn insert(&mut self, at: usize, rows: &[Message]) {
        if rows.is_empty() {
            return;
        }
        let shift = |r: usize| if r >= at { r + rows.len() } else { r };
        self.measured = self.measured.min(at);
        self.sections.insert(at, rows.len());
        self.work.insert(at, rows, &mut self.docs);
        self.expanded = self.expanded.drain().map(|(r, p)| (shift(r), p)).collect();
        if let Some((a, b)) = &mut self.selection {
            a.row = shift(a.row);
            b.row = shift(b.row);
        }
        self.release();
        self.hot_link = None;
        self.hover.clear();
        self.copied = self
            .copied
            .drain()
            .map(|((r, n), until)| ((shift(r), n), until))
            .collect();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        self.sample_layouts.borrow_mut().clear();
    }
    pub fn update(&mut self, old: &[Message], new: &[Message]) {
        let common = old.iter().zip(new).take_while(|(a, b)| a == b).count();
        self.measured = self.measured.min(common);
        self.expanded.retain(|(r, _)| *r < common);
        self.sections.update(common, old, new);
        self.work.update(old, new, common, &mut self.docs);
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        self.sample_layouts
            .borrow_mut()
            .retain(|(row, _), _| *row < common);
        self.hover.retain(|i, _| *i < common);
        self.hot_link = None;
        if self
            .selection
            .is_some_and(|(a, b)| a.row >= common || b.row >= common)
        {
            self.clear();
        }
        self.copied
            .retain(|(row, _), until| *row < common && *until > Instant::now());
    }
    fn show_copied(&mut self, row: usize, code: Option<usize>, now: Instant) -> Duration {
        let duration = Duration::from_millis(if code.is_some() { 1500 } else { 1400 });
        self.copied.retain(|_, until| *until > now);
        self.copied.insert((row, code), now + duration);
        duration
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn has_selection(&self) -> bool {
        self.selection.is_some_and(|(a, b)| a != b)
    }
    pub fn clear(&mut self) {
        self.selection = None;
        self.release();
    }
    pub fn release(&mut self) {
        self.tracker.end();
        self.dragging = false;
    }
    fn selected(&self, row: usize, piece: usize, len: usize) -> Option<Range<usize>> {
        let (a, b) = self.selection?;
        let (lo, hi) = (a.min(b), a.max(b));
        let key = (row, piece);
        if key < (lo.row, lo.piece) || key > (hi.row, hi.piece) {
            return None;
        }
        let start = if key == (lo.row, lo.piece) {
            lo.offset
        } else {
            0
        };
        let end = if key == (hi.row, hi.piece) {
            hi.offset
        } else {
            len
        };
        (start < end).then_some(start..end)
    }
    pub fn copy_selection(&self, cx: &mut App) -> bool {
        if let Some(text) = self.selection_text(None) {
            cx.write_to_clipboard(gpui::ClipboardItem::new_string(text));
            true
        } else {
            false
        }
    }
    fn opacity(&self, row: usize, motion: Motion, w: &mut Window) -> f32 {
        let (alpha, fading) = self.fade(row, motion);
        if fading {
            w.request_animation_frame();
        }
        alpha
    }
    /// The opacity now and whether it is still changing. Event handlers use this one:
    /// an animation frame can only be requested while drawing.
    fn fade(&self, row: usize, motion: Motion) -> (f32, bool) {
        let Some(&(start, from, on)) = self.hover.get(&row) else {
            return (0., false);
        };
        let t = start.elapsed().as_secs_f32() / 0.12;
        let goal = if on { 1. } else { 0. };
        if t >= 1. || motion == Motion::Off || crate::config::reduce_motion() {
            return (goal, false);
        }
        (from + (goal - from) * Motion::ease_in_out(t), true)
    }
}

#[derive(Clone, Copy)]
struct Paint {
    p: Palette,
    dark: bool,
    border: Hsla,
    code: Hsla,
    header: Hsla,
    accent: Hsla,
    green: Hsla,
    zh: bool,
}
impl Paint {
    fn new(p: Palette, dark: bool, zh: bool) -> Self {
        let c = |l, d| Hsla::from(rgb(if dark { d } else { l }));
        Self {
            p,
            dark,
            zh,
            border: if dark {
                hsla(0., 0., 1., 0.075)
            } else {
                hsla(0., 0., 0., 0.08)
            },
            code: c(0xf7f8fa, 0x111215),
            header: c(0xf1f2f5, 0x16171b),
            accent: c(0x2563eb, 0x60a5fa),
            green: c(0x16a34a, 0x34d399),
        }
    }
    fn highlight(self, mark: Mark, is_link: bool, selected: bool) -> gpui::HighlightStyle {
        if let Mark::Terminal(style) = mark {
            let mut span = style.highlight(self.dark, self.code);
            if is_link {
                span.color = Some(self.accent)
            }
            if selected {
                span.background_color = Some(self.accent.opacity(0.28))
            }
            return span;
        }
        let pick = |l, d| Some(Hsla::from(rgb(if self.dark { d } else { l })));
        let color = if is_link {
            Some(self.accent)
        } else {
            match mark {
                Mark::Keyword => pick(0x912ac7, 0xd2a8fe),
                Mark::Type => pick(0x0e7490, 0x7ed3fc),
                Mark::String => pick(0x16853e, 0x86efac),
                Mark::Comment => pick(0x828a99, 0x747c8b),
                Mark::Number => pick(0xc25e0a, 0xfdba74),
                Mark::Addition => Some(self.green),
                Mark::Deletion => pick(0xdc2626, 0xf87171),
                Mark::Hunk => pick(0x1e4ed8, 0x93c5fd),
                _ => None,
            }
        };
        gpui::HighlightStyle {
            color,
            background_color: if selected {
                Some(self.accent.opacity(0.28))
            } else {
                (mark == Mark::Mono).then_some(self.p.selected)
            },
            font_weight: (mark == Mark::Strong).then_some(FontWeight::SEMIBOLD),
            font_style: (mark == Mark::Em).then_some(gpui::FontStyle::Italic),
            ..Default::default()
        }
    }
}

// StyledText expects non-overlapping runs even when an inline link, a
// code style and a drag selection all intersect.
fn styled(piece: &Piece, selected: Option<Range<usize>>, paint: Paint) -> gpui::StyledText {
    let mut cuts = vec![];
    for r in piece
        .styles
        .iter()
        .map(|s| &s.0)
        .chain(piece.links.iter().map(|s| &s.0))
        .chain(selected.iter())
    {
        cuts.extend([r.start, r.end]);
    }
    cuts.sort_unstable();
    cuts.dedup();
    let mut spans = vec![];
    for w in cuts.windows(2) {
        let pos = w[0];
        let idx = piece.styles.partition_point(|(r, _)| r.end <= pos);
        let mark = piece
            .styles
            .get(idx)
            .filter(|(r, _)| r.contains(&pos))
            .map(|(_, m)| *m)
            .unwrap_or_default();
        let idx = piece.links.partition_point(|(r, _)| r.end <= pos);
        let link = piece.links.get(idx).is_some_and(|(r, _)| r.contains(&pos));
        let active = selected.as_ref().is_some_and(|r| r.contains(&pos));
        if active || link || mark != Mark::Plain {
            spans.push((pos..w[1], paint.highlight(mark, link, active)));
        }
    }
    gpui::StyledText::new(piece.text.clone()).with_highlights(spans)
}

// The VT has already resolved SGR attributes. Overlay the selected background
// without dropping foreground colors or handing StyledText overlapping runs.
fn terminal_spans(
    spans: &[(Range<usize>, gpui::HighlightStyle)],
    selected: Option<Range<usize>>,
    accent: Hsla,
) -> Vec<(Range<usize>, gpui::HighlightStyle)> {
    let Some(range) = selected.filter(|r| !r.is_empty()) else {
        return spans.to_vec();
    };
    let fill = gpui::HighlightStyle {
        background_color: Some(accent.opacity(0.28)),
        ..Default::default()
    };
    let mut cursor = range.start;
    let mut result = Vec::with_capacity(spans.len() + 3);
    for (run, style) in spans {
        let start = run.start.clamp(range.start, range.end);
        if cursor < start {
            result.push((cursor..start, fill));
            cursor = start;
        }
        if run.end <= range.start || run.start >= range.end {
            result.push((run.clone(), *style));
            continue;
        }
        if run.start < start {
            result.push((run.start..start, *style));
        }
        cursor = run.end.min(range.end);
        result.push((start..cursor, gpui::HighlightStyle {
            background_color: fill.background_color,
            ..*style
        }));
        if cursor < run.end {
            result.push((cursor..run.end, *style));
        }
    }
    if cursor < range.end {
        result.push((cursor..range.end, fill));
    }
    result
}

/// The preview and the conversation share block layout and hit testing,
/// but each has its own selection, hover and copy state.
#[derive(Debug, Clone, Copy)]
enum Origin {
    Reply(usize),
    Subagent(usize),
    Approval,
    Dialog,
    Side,
    Buffer,
    Drawer,
    File,
    Source,
    Change(usize),
}
impl Origin {
    fn get(self, v: &Agents) -> (&Timeline, usize) {
        match self {
            Self::Reply(row) => (&v.thread.timeline, row),
            Self::Subagent(row) => (&v.thread.child.timeline, row),
            Self::Side => (&v.thread.side_text, 0),
            Self::Buffer => (&v.thread.opening.buffer, 0),
            Self::Drawer => (&v.drawer.output, 0),
            Self::Dialog => (&v.thread.dialog_text, 0),
            Self::Approval => (&v.thread.approval.text, 0),
            Self::File => (&v.inspector.preview.file_text, 0),
            Self::Source => (&v.inspector.preview.source_text, 0),
            Self::Change(file) => (&v.inspector.diff_text, file),
        }
    }
    fn resolve(self, mut dest: Link, v: &Agents) -> Link {
        if let (Self::File, Link::File { path, .. }) = (self, &mut dest) {
            *path = v.inspector.relative_link(path);
        }
        dest
    }
    fn state(self, v: &mut Agents) -> &mut Timeline {
        match self {
            Self::Reply(_) => &mut v.thread.timeline,
            Self::Subagent(_) => &mut v.thread.child.timeline,
            Self::Side => &mut v.thread.side_text,
            Self::Buffer => &mut v.thread.opening.buffer,
            Self::Drawer => &mut v.drawer.output,
            Self::Dialog => &mut v.thread.dialog_text,
            Self::Approval => &mut v.thread.approval.text,
            Self::File => &mut v.inspector.preview.file_text,
            Self::Source => &mut v.inspector.preview.source_text,
            Self::Change(_) => &mut v.inspector.diff_text,
        }
    }
}
impl Timeline {
    pub(super) fn plain_buffer(&mut self, text: &str) {
        if let Some(piece) = self.docs.first_mut().and_then(|d| d.pieces.first_mut()) {
            if piece.text == text {
                return;
            }
            if text.starts_with(&piece.text) {
                piece.text.push_str(&text[piece.text.len()..]);
                return;
            }
        }
        *self = Self::document(Document {
            pieces: vec![Piece {
                text: text.into(),
                ..Default::default()
            }],
            ..Default::default()
        });
    }
    pub(super) fn patches(files: &[changes::Patch]) -> Self {
        Self {
            docs: files
                .iter()
                .map(|f| Document {
                    pieces: f
                        .lines
                        .iter()
                        .map(|l| Piece::plain(&l.text.replace('\t', "    ")))
                        .collect(),
                    ..Default::default()
                })
                .collect(),
            ..Default::default()
        }
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn selected_patch(&self) -> Option<String> {
        self.selection_text(None)
    }
    pub(super) fn document(doc: Document) -> Self {
        Self {
            docs: vec![doc],
            ..Default::default()
        }
    }
}
impl Agents {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn buffer_sample(
        &self,
        needle: &str,
    ) -> Option<(f32, f32, Option<String>)> {
        let t = &self.thread.opening.buffer;
        let piece = t.docs.first()?.pieces.first()?;
        let at = piece.text.find(needle)?;
        let point = t.last_layout.borrow().as_ref()?.position_for_index(at)?;
        Some((
            f32::from(point.x) + 1.,
            f32::from(point.y) + 7.,
            t.selection_text(None),
        ))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn drawer_sample(
        &self, needle: &str,
    ) -> Option<(f32, f32, Option<String>)> {
        let t = &self.drawer.output;
        let at = t.docs.first()?.pieces.first()?.text.find(needle)?;
        let point = t.last_layout.borrow().as_ref()?.position_for_index(at)?;
        Some((f32::from(point.x) + 1., f32::from(point.y) + 7., t.selection_text(None)))
    }
    pub(super) fn drawer_detail(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        self.rich_text(
            Origin::Drawer,
            0,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn buffer_detail(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        self.rich_text(
            Origin::Buffer,
            0,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn side_detail(
        &self,
        index: usize,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        self.rich_text(
            Origin::Side,
            index,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn side_markdown(
        &self,
        range: std::ops::Range<usize>,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let paint = Paint::new(p, self.theme.dark, self.language.is_chinese());
        let mut body = div().w_full().flex().flex_col().gap(px(6.)).whitespace_normal();
        for block in &self.thread.side_text.docs[0].blocks[range] {
            body = body.child(div().w_full().flex_shrink_0().child(self.block(
                Origin::Side, block, paint, w, cx,
            )));
        }
        body
    }
    pub(super) fn dialog_detail(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        self.rich_text(
            Origin::Dialog,
            0,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn approval_detail(&self, p: Palette, cx: &mut Context<Self>) -> gpui::AnyElement {
        self.rich_text(
            Origin::Approval,
            0,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn diff_line(
        &self,
        file: usize,
        n: usize,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        self.rich_text(
            Origin::Change(file),
            n,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn source_line(
        &self,
        n: usize,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        self.rich_text(
            Origin::Source,
            n,
            Paint::new(p, self.theme.dark, self.language.is_chinese()),
            cx,
        )
    }
    pub(super) fn markdown_file(
        &self,
        p: Palette,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let paint = Paint::new(p, self.theme.dark, self.language.is_chinese());
        let mut body = div()
            .id("agents-file-markdown")
            .track_scroll(&self.inspector.preview.document_scroll)
            .map(column::vertical)
            .size_full()
            .flex()
            .flex_col()
            .whitespace_normal()
            .text_size(px(13.8))
            .line_height(px(21.))
            .gap(px(11.))
            .px(px(18.))
            .py(px(14.));
        for block in &self.inspector.preview.file_text.docs[0].blocks {
            body = body.child(div().w_full().flex_shrink_0().child(self.block(
                Origin::File,
                block,
                paint,
                w,
                cx,
            )));
        }
        body.into_any_element()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn reply_position(&self, byte: usize) -> (f32, f32) {
        let layout = self.thread.timeline.last_layout.borrow();
        let label = layout.as_ref().unwrap();
        let p = label.position_for_index(byte).unwrap();
        (f32::from(p.x) + 1., f32::from(p.y) + 10.)
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn source_sample(&self, byte: usize) -> Option<(f32, f32)> {
        let layout = self.inspector.preview.source_text.last_layout.borrow();
        let point = layout.as_ref()?.position_for_index(byte)?;
        Some((f32::from(point.x), f32::from(point.y) + 7.))
    }
    fn rich_text(
        &self,
        origin: Origin,
        n: usize,
        paint: Paint,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let (state, row) = origin.get(self);
        let piece = &state.docs[row].pieces[n];
        let len = piece.text.len();
        let selected = state.selected(row, n, len);
        let label = if matches!(origin, Origin::Drawer) {
            gpui::StyledText::new(piece.text.clone())
                .with_highlights(terminal_spans(&self.screen.spans, selected, paint.accent))
        } else {
            styled(piece, selected, paint)
        };
        let down = label.layout().clone();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if matches!(origin, Origin::Reply(_) | Origin::Buffer | Origin::Drawer | Origin::Source)
            && row + 1 == state.docs.len()
            && n + 1 == state.docs[row].pieces.len()
        {
            state.last_layout.replace(Some(down.clone()));
        }
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if matches!(origin, Origin::Reply(_) | Origin::File) {
            state
                .sample_layouts
                .borrow_mut()
                .insert((row, n), down.clone());
        }
        let registered = down.clone();
        let drag = down.clone();
        let release = down.clone();
        let context = down.clone();
        let wrapper = div()
            .min_w_0()
            .id(gpui::ElementId::Name(
                format!("agents-piece-{origin:?}-{n}").into(),
            ))
            .when(
                !piece.links.is_empty()
                    || matches!(origin, Origin::Reply(_)) && state.selection.is_some(),
                |s| {
                    s.capture_any_mouse_down(
                        cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                            if !links::context_click(e) { return; }
                            let Ok(at) = context.index_for_position(e.position) else {
                                return;
                            };
                            let (timeline, row) = origin.get(v);
                            let Some(piece) =
                                timeline.docs.get(row).and_then(|doc| doc.pieces.get(n))
                            else {
                                return;
                            };
                            if let Some((_, dest)) =
                                piece.links.iter().find(|(range, _)| range.contains(&at))
                            {
                                cx.stop_propagation();
                                v.open_link_menu(origin.resolve(dest.clone(), v), e, cx);
                            } else if matches!(origin, Origin::Reply(_))
                                && timeline
                                    .selected(row, n, piece.text.len())
                                    .is_some_and(|r| r.start <= at && at <= r.end)
                            {
                                if let Some(text) = timeline.selection_text(None) {
                                    cx.stop_propagation();
                                    v.open_selection_menu(text, e, cx);
                                }
                            }
                        }),
                    )
                },
            )
            .cursor(if state.hot_link == Some((row, n)) {
                gpui::CursorStyle::PointingHand
            } else {
                gpui::CursorStyle::IBeam
            })
            .on_hover(cx.listener(move |v, inside: &bool, _, cx| {
                let t = origin.state(v);
                if !*inside && t.hot_link == Some((row, n)) {
                    t.hot_link = None;
                    cx.notify();
                }
            }))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                    if !matches!(origin, Origin::Reply(_)) || !e.modifiers.shift {
                        v.thread.timeline.clear();
                    }
                    v.thread.approval.text.clear();
                    v.thread.dialog_text.clear();
                    v.thread.side_text.clear();
                    v.thread.opening.buffer.clear();
                    v.inspector.preview.file_text.clear();
                    v.inspector.preview.source_text.clear();
                    v.inspector.diff_text.clear();
                    let t = origin.state(v);
                    // A terminal repaint may replace the string between this
                    // frame's hit test and dispatch (including a wide glyph).
                    if t.docs
                        .get(row)
                        .and_then(|d| d.pieces.get(n))
                        .is_none_or(|s| s.text.len() != len)
                    {
                        return;
                    }
                    let idx = down
                        .index_for_position(e.position)
                        .unwrap_or_else(|i| i)
                        .min(len);
                    if !t.docs[row].pieces[n].text.is_char_boundary(idx) {
                        return;
                    }
                    let cursor = Cursor {
                        row,
                        piece: n,
                        offset: idx,
                    };
                    t.begin_text(cursor, e, origin);
                    v.composer.blur();
                    if matches!(origin, Origin::Drawer) {
                        v.drawer.blur_input();
                    } else {
                        v.drawer.blur();
                    }
                    v.inspector.blur();
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                let t = origin.state(v);
                if t.docs
                    .get(row)
                    .and_then(|doc| doc.pieces.get(n))
                    .is_none_or(|piece| piece.text.len() != len)
                {
                    return;
                }
                let hover = drag
                    .index_for_position(e.position)
                    .ok()
                    .filter(|pos| {
                        t.docs[row].pieces[n]
                            .links
                            .iter()
                            .any(|(r, _)| r.contains(pos))
                    })
                    .map(|_| (row, n));
                if t.hot_link != hover {
                    t.hot_link = hover;
                    cx.notify();
                }
                if !matches!(origin, Origin::Reply(_))
                    && t.dragging
                    && e.pressed_button == Some(MouseButton::Left)
                {
                    if let Some((start, prev)) = t.selection {
                        if matches!(origin, Origin::Change(_))
                            && (start.row, start.piece) != (row, n)
                        {
                            return;
                        }
                        let offset = drag
                            .index_for_position(e.position)
                            .unwrap_or_else(|i| i)
                            .min(len);
                        let cursor = Cursor {
                            row,
                            piece: n,
                            offset,
                        };
                        if prev != cursor {
                            t.selection = Some((start, cursor));
                            cx.notify();
                        }
                    }
                }
            }));
        // Mouse down and up can both be dispatched before the next paint.
        // Keep the press with the selection so a short click works and a drag
        // across a link never opens the file or browser on release.
        wrapper
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseUpEvent, _, cx| {
                    let (t, _) = origin.get(v);
                    let Some((a, b)) = t.selection else {
                        return;
                    };
                    if matches!(origin, Origin::Change(_) | Origin::Drawer)
                        && t.dragging
                        && a.row == row
                        && a.piece == n
                    {
                        let offset = release
                            .index_for_position(e.position)
                            .unwrap_or_else(|i| i)
                            .min(len);
                        if t.docs
                            .get(row)
                            .and_then(|d| d.pieces.get(n))
                            .is_some_and(|s| s.text.is_char_boundary(offset))
                        {
                            origin.state(v).selection = Some((
                                a,
                                Cursor {
                                    row,
                                    piece: n,
                                    offset,
                                },
                            ));
                            cx.notify();
                        }
                        return;
                    }
                    if !t.dragging || a != b || a.row != row || a.piece != n {
                        return;
                    }
                    let Ok(end) = release.index_for_position(e.position) else {
                        return;
                    };
                    let Some((_, dest)) = t.docs[row].pieces[n]
                        .links
                        .iter()
                        .find(|(range, _)| range.contains(&a.offset) && range.contains(&end))
                    else {
                        return;
                    };
                    v.follow_link(origin.resolve(dest.clone(), v), e.modifiers.platform, cx);
                }),
            )
            .relative()
            .child(label)
            .when(matches!(origin, Origin::Reply(_)), |s| {
                s.child(state.tracker.record(row, n, registered))
            })
            .into_any_element()
    }

    fn quote_action(&mut self, origin: Origin, cx: &mut Context<Self>) {
        let (timeline, row) = origin.get(self);
        let child = matches!(origin, Origin::Subagent(_));
        let messages = if child {
            &self.thread.child.view.messages
        } else {
            &self.thread.messages
        };
        let Some(message) = messages.get(row) else {
            return;
        };
        let selected = timeline
            .selection_text(Some(row))
            .filter(|text| quotes::excerpt(text, &message.text));
        let text = selected.as_deref().unwrap_or(&message.text).to_owned();
        self.quote_reply(row, child, &text, selected.is_some(), cx);
    }

    fn copy_control(
        &self,
        origin: Origin,
        code: Option<usize>,
        c: Paint,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let (state, row) = origin.get(self);
        let copied = state
            .copied
            .get(&(row, code))
            .is_some_and(|until| *until > Instant::now());
        let help = match (origin, c.zh) {
            (Origin::Reply(_), zh)
                if self.thread.messages.get(row).is_some_and(Message::is_user) =>
            {
                if zh {
                    "复制这条消息"
                } else {
                    "Copy this message"
                }
            }
            (Origin::Reply(_) | Origin::Subagent(_), zh) => {
                if zh {
                    "复制这条回复"
                } else {
                    "Copy this reply"
                }
            }
            (_, true) => "复制",
            _ => "Copy",
        };
        let ink = if copied { c.green } else { c.p.muted };
        let label = match (copied, c.zh) {
            (true, true) => "已复制",
            (false, true) => "复制",
            (true, false) => "Copied",
            _ => "Copy",
        };
        div()
            .id(gpui::ElementId::Name(
                format!("agents-copy-{origin:?}-{code:?}").into(),
            ))
            .when(code.is_none(), |s| {
                s.deck_help(help)
            })
            .flex()
            .gap(px(4.))
            .items_center()
            .text_color(ink)
            .text_size(px(11.))
            .line_height(px(14.))
            .font_weight(FontWeight::MEDIUM)
            .when(code.is_some(), |s| {
                let pill = if c.dark {
                    hsla(0., 0., 1., 0.06)
                } else {
                    hsla(0., 0., 0., 0.05)
                };
                s.px(px(7.)).py(px(3.)).rounded(px(5.)).bg(pill)
            })
            .child(about::copy_symbol(copied, ink))
            .child(label)
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .on_click(cx.listener(move |v, _, _, cx| {
                let Some(text) = (match code {
                    None if matches!(origin, Origin::Subagent(_)) => v
                        .thread
                        .child
                        .view
                        .messages
                        .get(row)
                        .map(|m| m.text.clone()),
                    None => v.thread.messages.get(row).map(|m| m.text.clone()),
                    Some(n) => origin
                        .get(v)
                        .0
                        .docs
                        .get(row)
                        .and_then(|d| d.pieces.get(n))
                        .map(|p| p.text.clone()),
                }) else {
                    return;
                };
                cx.write_to_clipboard(gpui::ClipboardItem::new_string(text));
                let duration = origin.state(v).show_copied(row, code, Instant::now());
                cx.notify();
                cx.spawn(async move |weak, cx| {
                    cx.background_executor().timer(duration).await;
                    let _ = weak.update(cx, |_, cx| cx.notify());
                })
                .detach();
            }))
            .into_any_element()
    }
    fn block(
        &self,
        origin: Origin,
        b: &Block,
        c: Paint,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let rich = |n, cx: &mut Context<Self>| self.rich_text(origin, n, c, cx);
        let (state, row) = origin.get(self);
        let box_id = |n| gpui::ElementId::Name(format!("agents-section-{origin:?}-{n}").into());
        let card = || {
            div()
                .w_full()
                .rounded(px(10.))
                .border_1()
                .border_color(c.border)
                .overflow_hidden()
                .bg(c.code)
        };
        match b {
            Block::Text(n) => rich(*n, cx),
            Block::Heading(level, n) => {
                let size = match level {
                    1 => 18.,
                    2 => 15.5,
                    3 => 14.2,
                    _ => 13.5,
                };
                div()
                    .pt(px(if *level <= 2 { 4. } else { 1. }))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_size(px(size))
                    .line_height(px(size + 6.))
                    .child(rich(*n, cx))
                    .into_any_element()
            }
            Block::Quote(n) => div()
                .pl(px(10.))
                .py(px(2.))
                .border_l(px(2.5))
                .border_color(c.p.muted.opacity(0.35))
                .text_color(c.p.muted)
                .text_size(px(13.5))
                .child(rich(*n, cx))
                .into_any_element(),
            Block::Divider => div()
                .h(px(1.))
                .w_full()
                .my(px(4.))
                .bg(c.border)
                .into_any_element(),
            Block::List(items) => {
                let mut list = div().flex().flex_col().gap(px(6.));
                for (marker, n) in items {
                    let mark = if let Some(number) = marker {
                        div()
                            .min_w(px(18.))
                            .text_right()
                            .font_family("Consolas")
                            .text_size(px(13.))
                            .text_color(c.p.muted)
                            .child(format!("{number}."))
                    } else {
                        div()
                            .size(px(4.5))
                            .rounded_full()
                            .mt(px(9.))
                            .bg(c.p.muted.opacity(0.65))
                    };
                    let ordered = marker.is_some();
                    list = list.child(
                        div()
                            .flex()
                            .items_start()
                            .pl(px(if ordered { 2. } else { 4. }))
                            .gap(px(if ordered { 8. } else { 9. }))
                            .child(mark.flex_shrink_0())
                            .child(div().flex_1().min_w_0().child(rich(*n, cx))),
                    );
                }
                list.into_any_element()
            }
            Block::Code(lang, n) => card()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .justify_between()
                        .bg(c.header)
                        .px(px(12.))
                        .py(px(7.))
                        .border_b_1()
                        .border_color(c.border)
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .text_color(c.p.tertiary())
                                .font_family("Consolas")
                                .font_weight(FontWeight::MEDIUM)
                                .text_size(px(11.))
                                .line_height(px(14.))
                                .child(if lang.is_empty() {
                                    "code".to_string()
                                } else {
                                    lang.clone()
                                }),
                        )
                        .child(self.copy_control(origin, Some(*n), c, cx)),
                )
                .child(
                    div()
                        .id(box_id(*n))
                        .w_full()
                        .map(column::horizontal)
                        .track_scroll(&state.sections.scroll(row, *n))
                        .flex()
                        .child(
                            div()
                                .flex_shrink_0()
                                .px(px(14.))
                                .py(px(12.))
                                .font_family("Consolas")
                                .whitespace_nowrap()
                                .text_size(px(12.2))
                                .line_height(px(18.))
                                .child(rich(*n, cx)),
                        ),
                )
                .child(Self::rail(&state.sections.scroll(row, *n), RailAxis::Horizontal, c.p, cx))
                .into_any_element(),
            Block::Table(rows) => {
                let doc = &state.docs[row];
                let widths = state.sections.widths(row, rows, doc, w);
                let strong = if c.dark {
                    hsla(0., 0., 1., 0.145)
                } else {
                    hsla(0., 0., 0., 0.16)
                };
                let mut table = div()
                    .flex()
                    .flex_col()
                    .flex_shrink_0()
                    .rounded(px(9.))
                    .overflow_hidden()
                    .border_1()
                    .border_color(c.border)
                    .whitespace_nowrap()
                    .w(px(widths.iter().sum::<f32>() + 2.));
                for (index, cells) in rows.iter().enumerate() {
                    let mut line = div()
                        .w_full()
                        .flex()
                        .text_size(px(12.2))
                        .line_height(px(17.))
                        .text_color(c.p.muted)
                        .bg(if index % 2 == 0 {
                            c.p.card().opacity(0.45)
                        } else {
                            c.code
                        })
                        .when(index == 0, |s| {
                            s.bg(c.header)
                                .text_color(c.p.ink)
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_size(px(12.))
                        })
                        .when(index + 1 < rows.len(), |s| {
                            s.border_b_1()
                                .border_color(if index == 0 { strong } else { c.border })
                        });
                    for (col, &n) in cells.iter().enumerate() {
                        line = line.child(
                            div()
                                .w(px(widths[col]))
                                .flex_shrink_0()
                                .px(px(11.))
                                .py(px(if index == 0 { 7.5 } else { 7. }))
                                .when(col > 0, |s| s.border_l_1().border_color(c.border))
                                .child(rich(n, cx)),
                        );
                    }
                    table = table.child(line);
                }
                div()
                    .id(box_id(rows[0][0]))
                    .w_full()
                    .flex()
                    .map(column::horizontal)
                    .track_scroll(&state.sections.scroll(row, rows[0][0]))
                    .child(table)
                    .into_any_element()
            }
        }
    }
    fn sent_card(
        &self,
        row: usize,
        n: usize,
        c: Paint,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = &self.thread.timeline;
        let card = &t.docs[row].sent[n];
        let expanded = t.expanded.contains(&(row, n));
        let mut column = div()
            .min_w_0()
            .flex_grow()
            .flex()
            .flex_col()
            .gap(px(2.))
            .text_color(c.p.muted)
            .text_size(px(11.5))
            .line_height(px(16.))
            .child(
                div()
                    .truncate()
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(c.p.muted.opacity(0.82))
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .child(card.heading.label(c.zh)),
            );
        column = if expanded {
            column.child(self.rich_text(Origin::Reply(row), n, c, cx))
        } else {
            column.child(
                div()
                    .whitespace_normal()
                    .line_clamp(3)
                    .child(card.preview.clone()),
            )
        };
        if card.long {
            let title = match (c.zh, expanded) {
                (true, true) => "收起",
                (true, false) => "展开全部",
                (false, true) => "Collapse",
                (false, false) => "Show all",
            };
            let button = div()
                .id(gpui::ElementId::Name(
                    format!("agents-sent-{row}-{n}").into(),
                ))
                .relative()
                .flex()
                .items_center()
                .gap(px(3.))
                .pt(px(2.))
                .text_color(c.p.muted.opacity(0.82))
                .text_size(px(10.5))
                .line_height(px(14.))
                .font_weight(FontWeight::MEDIUM)
                .child(title)
                .child(crate::chrome::chevron(
                    if expanded { "up" } else { "down" },
                    8.,
                ))
                .on_click(cx.listener(move |v, _, _, cx| {
                    let t = &mut v.thread.timeline;
                    if !t.expanded.remove(&(row, n)) {
                        t.expanded.insert((row, n));
                    }
                    t.clear();
                    cx.notify();
                }));
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            let button = {
                let capture = t.fold_button.clone();
                button.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, _, _| capture.set(Some(bounds)),
                    )
                    .absolute()
                    .inset_0(),
                )
            };
            column = column.child(div().flex().child(button));
        }
        div()
            .flex()
            .gap(px(8.))
            .px(px(8.))
            .py(px(6.))
            .rounded(px(8.))
            .bg(c.p.hover)
            .border_1()
            .border_color(c.border)
            .child(
                div()
                    .flex_shrink_0()
                    .w(px(2.5))
                    .rounded(px(1.))
                    .bg(c.accent.opacity(0.7)),
            )
            .child(column)
            .into_any_element()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn sent_fold(&self) -> (usize, f32, f32) {
        let t = &self.thread.timeline;
        let b = t.fold_button.get().unwrap();
        (
            t.expanded.len(),
            f32::from(b.center().x),
            f32::from(b.center().y),
        )
    }

    pub(super) fn message_row(
        &self,
        row: usize,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let c = Paint::new(p, self.theme.dark, self.language.is_chinese());
        let user = self.thread.messages[row].is_user();
        let timeline = &self.thread.timeline;
        let opacity = timeline.opacity(row, self.motion, w);
        let (base, reuse) = self.segment_layout(row);
        let mut base = base
            .id(("agents-turn", row))
            .w_full()
            .flex()
            .flex_col()
            .flex_shrink_0()
            .text_size(px(13.8))
            .whitespace_normal()
            .line_height(px(21.))
            .gap(px(if user { 4. } else { 10. }))
            .on_hover(cx.listener(move |v, inside: &bool, _, cx| {
                let t = &mut v.thread.timeline;
                let (start, _) = t.fade(row, v.motion);
                t.hover.insert(row, (Instant::now(), start, *inside));
                cx.notify();
            }));
        if !self.thread.messages[row].dialogue() {
            return base
                .relative()
                .child(self.event_row(row, c, cx))
                .child(timeline.tracker.barrier())
                .into_any_element();
        }
        if user {
            base = base.child(
                div().flex().w_full().justify_end().pl(px(72.)).child(
                    div()
                        .min_w_0()
                        .rounded(px(15.))
                        .bg(p.bubble)
                        .border_1()
                        .border_color(c.border)
                        .px(px(14.))
                        .py(px(10.))
                        .flex()
                        .flex_col()
                        .gap(px(8.))
                        .children(
                            (0..timeline.docs[row].sent.len())
                                .map(|n| self.sent_card(row, n, c, cx)),
                        )
                        .when(!timeline.docs[row].blocks.is_empty(), |s| {
                            s.child(self.rich_text(
                                Origin::Reply(row),
                                timeline.docs[row].sent.len(),
                                c,
                                cx,
                            ))
                        })
                        .children(self.photo_grid(row, c, cx)),
                ),
            );
        } else {
            base = base.children(self.assistant_segments(Origin::Reply(row), &reuse, c, w, cx));
            if self.thread.messages[row].text.trim().is_empty() {
                return base.into_any_element();
            }
        }
        if user {
            if let Some(line) = self.queued_line(row, p, cx) {
                return base
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_end()
                            .gap(px(10.))
                            .h(px(16.))
                            .child(div().opacity(opacity).child(self.copy_control(
                                Origin::Reply(row),
                                None,
                                c,
                                cx,
                            )))
                            .child(line),
                    )
                    .into_any_element();
            }
        }
        let mut buttons = div()
            .flex()
            .h(px(16.))
            .flex_shrink_0()
            .items_center()
            .gap(px(12.))
            .opacity(opacity)
            .when(user, |s| s.justify_end());
        if !user {
            if let Some(seq) = self.thread.messages[row].sequence() {
                buttons = buttons.child(
                    div()
                        .flex_1()
                        .text_size(px(11.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(p.tertiary())
                        .child(seq.agent.clone()),
                );
            }
            buttons = buttons.child(
                div()
                    .id(("agents-quote", row))
                    .map(|button| {
                        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                        let button = if row == 1 {
                            let cell = timeline.quote_button.clone();
                            button.relative().child(
                                gpui::canvas(
                                    |_, _, _| (),
                                    move |bounds, _, _, _| cell.set(Some(bounds)),
                                )
                                .absolute()
                                .inset_0(),
                            )
                        } else {
                            button
                        };
                        button
                    })
                    .deck_help(if c.zh {
                        "引用到下一条消息（选中了文字时只引用选中的部分）"
                    } else {
                        "Quote this reply or the selected text in your next message"
                    })
                    .flex()
                    .items_center()
                    .gap(px(4.))
                    .text_color(p.muted)
                    .text_size(px(11.))
                    .line_height(px(14.))
                    .font_weight(FontWeight::MEDIUM)
                    .child(div().text_size(px(17.)).child("“"))
                    .child(if c.zh { "引用" } else { "Quote" })
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .on_click(cx.listener(move |v, _, _, cx| {
                        v.quote_action(Origin::Reply(row), cx);
                    })),
            );
        }
        base.child(buttons.child(self.copy_control(Origin::Reply(row), None, c, cx)))
            .into_any_element()
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn reader_quote_case(&mut self, cx: &mut Context<Self>) {
        self.reader_fixture(2, "", cx);
        let mut previous = self.thread.messages.clone();
        previous[1].text = "Check the **window** before switching.".into();
        let mut history = vec![];
        handoff_history::append(&mut history, &previous, "Claude Code", "Codex");
        self.pending
            .switches
            .history
            .insert(self.selection.unwrap(), history);
        self.thread.snapshot.name = "Codex".into();
        self.refresh_prompts(Some(vec![Message {
            id: "after-switch".into(),
            role: Role::Assistant(None),
            text: "Ready for the next change.".into(),
            images: vec![],
        }]));
        self.thread.follow_latest();
        cx.notify();
    }
    pub(in crate::workspace_view) fn reader_quote_button(&self) -> (f32, f32) {
        let p = self.thread.timeline.quote_button.get().unwrap().center();
        (p.x.into(), p.y.into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_selection_splits_ansi_runs_at_utf8_boundaries() {
        let green: Hsla = rgb(0x16a34a).into();
        let blue: Hsla = rgb(0x2563eb).into();
        let ansi = gpui::HighlightStyle {
            color: Some(green),
            font_weight: Some(FontWeight::BOLD),
            background_color: Some(gpui::black()),
            ..Default::default()
        };
        let text = "a你好 bcd!";
        let spans = vec![(0..7, ansi), (8..11, ansi)];
        let selected = terminal_spans(&spans, Some(1..10), blue);
        let parts: Vec<_> = selected.iter().map(|(r, _)| &text[r.clone()]).collect();
        assert_eq!(parts, ["a", "你好", " ", "bc", "d"]);
        assert_eq!(selected[0].1, ansi);
        assert_eq!(selected[4].1, ansi);
        for (_, style) in &selected[1..4] {
            assert_eq!(style.background_color, Some(blue.opacity(0.28)));
        }
        assert_eq!(selected[1].1.color, Some(green));
        assert_eq!(selected[3].1.font_weight, Some(FontWeight::BOLD));
        assert_eq!(selected[2].1.color, None);
        assert_eq!(terminal_spans(&spans, None, blue), spans);
        assert_eq!(terminal_spans(&spans, Some(4..4), blue), spans);
        assert_eq!(terminal_spans(&[], Some(0..text.len()), blue)[0].0, 0..text.len());
    }

    #[test]
    fn hover_fade_can_be_read_outside_drawing() {
        let mut t = Timeline::default();
        assert_eq!(t.fade(0, Motion::Snappy), (0., false));
        // Started in the future, the fade is still at its first frame.
        let start = Instant::now() + Duration::from_secs(60);
        t.hover.insert(0, (start, 0.25, true));
        if !crate::config::reduce_motion() {
            assert_eq!(t.fade(0, Motion::Snappy), (0.25, true));
        }
        assert_eq!(t.fade(0, Motion::Off), (1., false));
        t.hover.insert(0, (start, 0.25, false));
        assert_eq!(t.fade(0, Motion::Off), (0., false));
    }

    #[test]
    fn copied_feedback_is_independent_for_code_blocks_and_replies() {
        let mut t = Timeline::default();
        let now = Instant::now();
        assert_eq!(t.show_copied(1, None, now), Duration::from_millis(1400));
        assert_eq!(t.show_copied(1, Some(0), now), Duration::from_millis(1500));
        t.show_copied(1, Some(2), now + Duration::from_millis(1450));
        assert!(!t.copied.contains_key(&(1, None)));
        assert!(t.copied.contains_key(&(1, Some(0))));
        assert!(t.copied.contains_key(&(1, Some(2))));
        t.show_copied(3, None, now + Duration::from_millis(1510));
        assert!(!t.copied.contains_key(&(1, Some(0))));
        assert!(t.copied.contains_key(&(1, Some(2))));
    }
    #[test]
    fn sent_card_copy_distinguishes_plain_excerpt_from_quoted_context() {
        let mut t = Timeline::default();
        let src = Message {
            id: String::new(),
            images: Vec::new(),
            role: Role::User,
            text: "> Quoting Codex's reply:\n> 第一行\n>\n> 第二行\n> 第三行\n> 第四行\n\n为什么？"
                .into(),
        };
        t.update(&[], &[src]);
        assert_eq!(t.docs[0].sent.len(), 1);
        t.expanded.insert((0, 0));
        let start = Cursor {
            row: 0,
            piece: 0,
            offset: 0,
        };
        t.selection = Some((start, Cursor { offset: 9, ..start }));
        assert_eq!(t.selection_text(None).as_deref(), Some("第一行"));
        t.selection = Some((
            start,
            Cursor {
                row: 0,
                piece: 1,
                offset: 12,
            },
        ));
        assert_eq!(
            t.selection_text(None).as_deref(),
            Some("> 第一行\n>\n> 第二行\n> 第三行\n> 第四行\n\n为什么？")
        );
    }
    #[test]
    fn backwards_selection_includes_rendered_paragraphs_and_survives_append() {
        let mut t = Timeline::default();
        let a = Message {
            id: String::new(),
            images: Vec::new(),
            role: Role::Assistant(None),
            text: "**测试** A\n\n# Second".into(),
        };
        let b = Message {
            id: String::new(),
            images: Vec::new(),
            role: Role::User,
            text: "next".into(),
        };
        t.update(&[], std::slice::from_ref(&a));
        t.selection = Some((
            Cursor {
                row: 0,
                piece: 1,
                offset: 3,
            },
            Cursor {
                row: 0,
                piece: 0,
                offset: 3,
            },
        ));
        assert_eq!(t.selection_text(Some(0)).as_deref(), Some("试 A\n\nSec"));
        t.update(std::slice::from_ref(&a), &[a.clone(), b.clone()]);
        assert_eq!(t.selection_text(Some(0)).as_deref(), Some("试 A\n\nSec"));
        t.update(&[a], &[b]);
        assert!(t.selection_text(None).is_none());
    }
}
