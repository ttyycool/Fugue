//! Follow a conversation selection across text runs and the empty space
//! between them. Windows can deliver the last position only on button-up.
use super::*;
use gpui::{Bounds, Point};
use std::{cell::RefCell, rc::Rc};
type Position = Point<Pixels>;

struct Entry {
    row: usize,
    piece: usize,
    layout: gpui::TextLayout,
    frame: Bounds<Pixels>,
}
#[derive(Default)]
struct Frames {
    labels: Vec<Entry>,
    barriers: Vec<Bounds<Pixels>>,
}
#[derive(Clone, Copy)]
struct Press {
    down: Position,
    last: Position,
    anchor: Cursor,
    moved: bool,
    threshold: f32,
}
#[derive(Default)]
pub(super) struct Tracker {
    frames: Rc<RefCell<Frames>>,
    press: Option<Press>,
    ticker: Option<gpui::Task<()>>,
}
impl Tracker {
    pub(super) fn start(&mut self, at: Position, anchor: Cursor, threshold: f32) {
        self.end();
        self.press = Some(Press {
            down: at,
            last: at,
            anchor,
            moved: false,
            threshold,
        });
    }
    pub(super) fn end(&mut self) {
        self.ticker = None;
        self.press = None;
    }
    pub(super) fn record(
        &self,
        row: usize,
        piece: usize,
        layout: gpui::TextLayout,
    ) -> impl IntoElement {
        let frames = self.frames.clone();
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                let frame = layout.bounds();
                if frame.intersects(&w.content_mask().bounds) {
                    frames.borrow_mut().labels.push(Entry {
                        row,
                        piece,
                        layout,
                        frame,
                    });
                }
            },
        )
        .absolute()
        .inset_0()
    }
    pub(super) fn barrier(&self) -> impl IntoElement {
        let frames = self.frames.clone();
        gpui::canvas(
            |_, _, _| (),
            move |b, _, _, _| frames.borrow_mut().barriers.push(b),
        )
        .absolute()
        .inset_0()
    }
}
impl Frames {
    fn nearest(&self, point: Position, start: bool) -> Option<Cursor> {
        let mut beside = None;
        let mut above = None;
        let mut first = None;
        let mut distance = f32::INFINITY;
        for label in &self.labels {
            let b = label.frame;
            let at = Cursor {
                row: label.row,
                piece: label.piece,
                offset: 0,
            };
            first.get_or_insert(at);
            if point.y < b.top() {
                continue;
            }
            if point.y > b.bottom() {
                above = Some(Cursor {
                    offset: label.layout.len(),
                    ..at
                });
                continue;
            }
            let dx = f32::from(b.left() - point.x)
                .max(f32::from(point.x - b.right()))
                .max(0.);
            if dx < distance {
                distance = dx;
                let offset = label
                    .layout
                    .index_for_position(point)
                    .unwrap_or_else(|i| i)
                    .min(label.layout.len());
                beside = Some(Cursor { offset, ..at });
            }
        }
        if start
            && beside.is_none()
            && self
                .barriers
                .iter()
                .any(|b| point.y >= b.top() && point.y <= b.bottom())
        {
            return None;
        }
        beside.or(above).or(first)
    }
}
fn edge(y: f32, top: f32, bottom: f32) -> f32 {
    ((y - y.clamp(top, bottom)) * 0.5).clamp(-60., 60.)
}
fn drag_far(a: Position, b: Position, threshold: f32) -> bool {
    f32::from(a.x - b.x).hypot(f32::from(a.y - b.y)) >= threshold
}
fn clicked(text: &str, offset: usize, count: usize) -> Range<usize> {
    use unicode_segmentation::UnicodeSegmentation;
    let mut i = offset.min(text.len());
    while !text.is_char_boundary(i) {
        i -= 1
    }
    if count >= 3 {
        let start = text[..i].rfind(['\n', '\r']).map_or(0, |at| at + 1);
        let end = text[i..].find(['\n', '\r']).map_or(text.len(), |at| at + i);
        return start..end;
    }
    if count == 2 {
        let index = i.min(text.len().saturating_sub(1));
        if let Some((start, word)) = text
            .split_word_bound_indices()
            .find(|(start, word)| start + word.len() > index)
        {
            return start..start + word.len();
        }
    }
    i..i
}
impl Timeline {
    pub(in crate::workspace_view::deck) fn begin_frame(&self) {
        let mut f = self.tracker.frames.borrow_mut();
        f.labels.clear();
        f.barriers.clear();
    }
    pub(super) fn begin_text(&mut self, at: Cursor, e: &MouseDownEvent, origin: Origin) {
        let conversation = matches!(origin, Origin::Reply(_));
        let shift_anchor = self
            .selection
            .map(|(a, _)| a)
            .filter(|_| e.modifiers.shift && (conversation || matches!(origin, Origin::Drawer)));
        let (a, b) = if let Some(a) = shift_anchor {
            (a, at)
        } else {
            let range = clicked(
                &self.docs[at.row].pieces[at.piece].text,
                at.offset,
                e.click_count,
            );
            (
                Cursor {
                    offset: range.start,
                    ..at
                },
                Cursor {
                    offset: range.end,
                    ..at
                },
            )
        };
        self.selection = Some((a, b));
        self.dragging = e.click_count < 2 && shift_anchor.is_none();
        if conversation {
            self.tracker
                .start(e.position, a, if e.click_count >= 2 { 3. } else { 1. });
        }
    }
    fn extend(&mut self, point: Position, bounds: Bounds<Pixels>) -> bool {
        let Some(p) = self.tracker.press.as_mut() else {
            return false;
        };
        p.last = point;
        if !p.moved && !drag_far(p.down, point, p.threshold) {
            return false;
        }
        p.moved = true;
        let mut point = point;
        if bounds.size.height > px(2.) {
            point.y = point
                .y
                .clamp(bounds.top() + px(1.), bounds.bottom() - px(1.));
        }
        let Some(focus) = self.tracker.frames.borrow().nearest(point, false) else {
            return false;
        };
        let next = Some((p.anchor, focus));
        if self.selection == next {
            return false;
        }
        self.selection = next;
        true
    }
    pub(in crate::workspace_view::deck) fn select_message(&mut self) -> bool {
        let Some((_, focus)) = self.selection else {
            return false;
        };
        let row = focus.row;
        let Some(doc) = self.docs.get(row) else {
            return false;
        };
        let mut pieces = doc.pieces.iter().enumerate().filter(|(n, p)| {
            !p.text.is_empty()
                && self.work.visible(row, *n)
                && (*n >= doc.sent.len() || self.expanded.contains(&(row, *n)))
        });
        let Some((first, body)) = pieces.next() else {
            return false;
        };
        let (last, end) = pieces.next_back().unwrap_or((first, body));
        let offset = end.text.len();
        self.release();
        self.selection = Some((
            Cursor {
                row,
                piece: first,
                offset: 0,
            },
            Cursor {
                row,
                piece: last,
                offset,
            },
        ));
        true
    }
}
impl Agents {
    pub(in crate::workspace_view::deck) fn conversation_margin(
        &mut self,
        e: &MouseDownEvent,
        cx: &mut Context<Self>,
    ) {
        let t = &mut self.thread.timeline;
        let at = t.tracker.frames.borrow().nearest(e.position, true);
        let previous = t.selection.map(|(a, _)| a).filter(|_| e.modifiers.shift);
        t.clear();
        if let Some(at) = at {
            if let Some(a) = previous {
                t.selection = Some((a, at));
            }
            t.tracker.start(e.position, previous.unwrap_or(at), 3.);
        }
        self.thread.approval.text.clear();
        self.thread.dialog_text.clear();
        self.thread.side_text.clear();
        self.thread.opening.buffer.clear();
        self.inspector.preview.file_text.clear();
        self.inspector.preview.source_text.clear();
        self.inspector.blur();
        self.drawer.blur();
        self.composer.blur();
        cx.stop_propagation();
        cx.notify();
    }
    fn selection_step(&mut self, cx: &mut Context<Self>) -> bool {
        let sc = &self.thread.scroll;
        let bounds = sc.bounds();
        let t = &mut self.thread.timeline;
        let Some(p) = t.tracker.press.filter(|p| p.moved) else {
            return false;
        };
        if bounds.size.height <= px(2.) {
            return false;
        }
        let step = edge(p.last.y.into(), bounds.top().into(), bounds.bottom().into());
        if step == 0. {
            return false;
        }
        if t.extend(p.last, bounds) {
            cx.notify();
        }
        let mut offset = sc.offset();
        let next = (offset.y - px(step)).clamp(-sc.max_offset().height, px(0.));
        if next == offset.y {
            return false;
        }
        offset.y = next;
        sc.set_offset(offset);
        cx.notify();
        true
    }
    fn track_reply(&mut self, point: Position, up: bool, cx: &mut Context<Self>) -> bool {
        let t = &mut self.thread.timeline;
        if t.tracker.press.is_none() {
            return false;
        }
        let bounds = self.thread.scroll.bounds();
        if t.extend(point, bounds) {
            cx.notify();
        }
        let moved = t.tracker.press.is_some_and(|p| p.moved);
        if up {
            // A plain click still reaches the link handler in the bubble phase.
            if moved {
                t.release();
            } else {
                t.tracker.end();
            }
        } else if moved
            && t.tracker.ticker.is_none()
            && (point.y < bounds.top() || point.y > bounds.bottom())
        {
            t.tracker.ticker = Some(cx.spawn(async move |weak, cx| loop {
                cx.background_executor()
                    .timer(Duration::from_secs_f64(1. / 30.))
                    .await;
                if !weak
                    .update(cx, |v, cx| {
                        let more = v.selection_step(cx);
                        if !more {
                            if let Some(t) = v.thread.timeline.tracker.ticker.take() {
                                t.detach();
                            }
                        }
                        more
                    })
                    .unwrap_or(false)
                {
                    break;
                }
            }));
        }
        moved
    }
    pub(in crate::workspace_view::deck) fn selection_capture(
        &self,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let movement = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            if e.pressed_button != Some(MouseButton::Left) {
                v.cancel_editor_selection();
                return;
            }
            if v.track_editor_selection(e.position, false, cx) || v.track_reply(e.position, false, cx) {
                cx.stop_propagation();
            }
        });
        let up = cx.listener(|v, e: &MouseUpEvent, _, cx| {
            if v.track_editor_selection(e.position, true, cx) || v.track_reply(e.position, true, cx) {
                cx.stop_propagation();
            }
        });
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if phase.capture() {
                        movement(e, w, cx)
                    }
                });
                w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                    if phase.capture() && e.button == MouseButton::Left {
                        up(e, w, cx)
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }
}

#[derive(Copy, Clone)]
enum Kind<'a> {
    Text,
    Quote,
    Code(&'a str),
    List(usize, Option<u16>),
    Table(usize, usize),
}
fn kinds(doc: &Document) -> Vec<Kind<'_>> {
    let mut map = vec![Kind::Text; doc.pieces.len()];
    map.iter_mut()
        .take(doc.sent.len())
        .for_each(|k| *k = Kind::Quote);
    for (index, block) in doc.blocks.iter().enumerate() {
        match block {
            Block::Code(language, n) => map[*n] = Kind::Code(language),
            Block::List(items) => {
                for (marker, n) in items {
                    map[*n] = Kind::List(index, *marker)
                }
            }
            Block::Table(rows) => {
                for (line, cells) in rows.iter().enumerate() {
                    for &n in cells {
                        map[n] = Kind::Table(index, line);
                    }
                }
            }
            _ => {}
        }
    }
    map
}
impl Timeline {
    pub(super) fn selection_text(&self, only: Option<usize>) -> Option<String> {
        let (a, b) = self.selection?;
        if only.is_some_and(|r| a.row != r || b.row != r) {
            return None;
        }
        let across = (a.row, a.piece) != (b.row, b.piece);
        let mut out = String::new();
        for row in a.row.min(b.row)..=a.row.max(b.row) {
            let doc = self.docs.get(row)?;
            let map = kinds(doc);
            let mut previous = None;
            for (n, p) in doc.pieces.iter().enumerate() {
                let Some(range) = self.selected(row, n, p.text.len()) else {
                    continue;
                };
                if !self.work.visible(row, n)
                    || n < doc.sent.len() && !self.expanded.contains(&(row, n))
                {
                    continue;
                }
                let start = range.start;
                let text = p.text.get(range)?;
                if !across {
                    return Some(text.to_string());
                }
                let kind = map[n];
                if !out.is_empty() {
                    out.push_str(match (previous, kind) {
                        (Some(Kind::Table(x, r)), Kind::Table(y, s)) if x == y => {
                            if r == s {
                                "\t"
                            } else {
                                "\n"
                            }
                        }
                        (Some(Kind::List(x, _)), Kind::List(y, _)) if x == y => "\n",
                        _ => "\n\n",
                    });
                }
                match kind {
                    Kind::Code(lang) => {
                        out.push_str(&format!("```{lang}\n{text}"));
                        if !text.ends_with('\n') {
                            out.push('\n')
                        }
                        out.push_str("```");
                    }
                    Kind::List(_, marker) if start == 0 => {
                        if let Some(num) = marker {
                            out.push_str(&format!("{num}. "))
                        } else {
                            out.push_str("- ")
                        }
                        out.push_str(text);
                    }
                    Kind::Quote => out.push_str(&super::super::quotes::blockquote(text)),
                    _ => out.push_str(text),
                }
                previous = Some(kind);
            }
        }
        (!out.is_empty()).then_some(out)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_selection_survives_append_but_not_repaint() {
        let mut t = Timeline::default();
        t.plain_buffer("你好");
        let start = Cursor {
            row: 0,
            piece: 0,
            offset: 0,
        };
        t.selection = Some((start, Cursor { offset: 6, ..start }));
        t.plain_buffer("你好\nworld");
        assert_eq!(t.selection_text(None).as_deref(), Some("你好"));
        assert!(t.select_message());
        assert_eq!(t.selection_text(None).as_deref(), Some("你好\nworld"));
        t.plain_buffer("OK");
        assert_eq!(t.selection_text(None), None);
    }
    #[test]
    fn click_units_preserve_unicode_and_exclude_code_newlines() {
        let s = "abc 💡\nsecond row\nlast";
        assert_eq!(&s[clicked(s, 1, 3)], "abc 💡");
        assert_eq!(&s[clicked(s, 10, 3)], "second row");
        assert_eq!(&s[clicked(s, s.len(), 2)], "last");
        assert_eq!(clicked("", 0, 2), 0..0);
    }
    #[test]
    fn blank_space_requires_three_points_and_edge_scrolling_is_bounded() {
        let at = gpui::point(px(2.), px(2.));
        assert!(!drag_far(at, gpui::point(px(4.), px(4.)), 3.));
        assert!(drag_far(at, gpui::point(px(5.), px(2.)), 3.));
        assert_eq!(edge(-500., 50., 500.), -60.);
        assert_eq!(edge(520., 50., 500.), 10.);
        assert_eq!(edge(200., 50., 500.), 0.);
    }
    #[test]
    fn copy_preserves_list_numbers_table_cells_and_code_fences() {
        let mut t=Timeline::document(Document::parse("Title\n\n3. left\n4. right\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n\n```rust\nlet x = 1;\n```",false));
        let c = Cursor {
            row: 0,
            piece: 0,
            offset: 0,
        };
        t.selection = Some((c, c));
        assert!(t.select_message());
        assert_eq!(
            t.selection_text(None).unwrap(),
            "Title\n\n3. left\n4. right\n\nA\tB\n1\t2\n\n```rust\nlet x = 1;\n```"
        );
        let second = Cursor {
            piece: 1,
            offset: 1,
            ..c
        };
        t.selection = Some((
            second,
            Cursor {
                offset: 4,
                ..second
            },
        ));
        assert_eq!(t.selection_text(None).unwrap(), "eft");
    }
    #[test]
    fn select_all_stays_on_focus_message_in_reverse_drag() {
        let mut t = Timeline::default();
        t.docs = vec![
            Document::parse("first\n\nsecond", false),
            Document::parse("newest", true),
        ];
        let c = Cursor {
            row: 0,
            piece: 0,
            offset: 0,
        };
        t.selection = Some((
            Cursor {
                row: 1,
                offset: 3,
                ..c
            },
            c,
        ));
        assert_eq!(t.selection_text(None).unwrap(), "first\n\nsecond\n\nnew");
        assert!(t.select_message());
        assert_eq!(t.selection_text(None).unwrap(), "first\n\nsecond");
    }
}
