//! Text editing for settings, including wrapped schedule fields.
//! Keep byte offsets internally, converting only at the platform IME boundary.
use super::*;
mod multiline;
use gpui::{point, size, Bounds, ShapedLine, TextRun};
use std::{cell::{Cell, RefCell}, rc::Rc, time::Instant};
use unicode_segmentation::UnicodeSegmentation;

// An attached alert leaves the HWND active. Paint the field as inactive
// without resetting its horizontal scroll or losing a backwards selection.
fn editor_window_active(window: &Window, cx: &gpui::App) -> bool {
    if !window.is_window_active() {
        return false;
    }
    if let Some(settings) = window.root::<SettingsWindow>().flatten() {
        let settings = settings.read(cx);
        return !settings.attached_alert_visible
            && !settings.owner.upgrade().is_some_and(|owner| {
                let owner = owner.read(cx);
                owner.themes.menu_visible() || owner.settings_editor.menu_visible()
            });
    }
    if let Some(workspace) = window.root::<FugueWorkspace>().flatten() {
        return !workspace.read(cx).imports.alert(false);
    }
    true
}

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
struct Selection {
    anchor: usize,
    head: usize,
}
impl Selection {
    fn range(self) -> Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head)
    }
    fn collapsed(pos: usize) -> Self {
        Self {
            anchor: pos,
            head: pos,
        }
    }
}

fn boundary(s: &str, i: usize) -> usize {
    if i >= s.len() {
        s.len()
    } else {
        s.grapheme_indices(true)
            .take_while(|(k, _)| *k <= i)
            .last()
            .map_or(0, |x| x.0)
    }
}
fn byte(s: &str, offset: usize) -> usize {
    let mut n = 0;
    for (i, c) in s.char_indices() {
        if n >= offset {
            return i;
        }
        n += c.len_utf16();
    }
    s.len()
}
fn bytes(s: &str, r: Range<usize>) -> Range<usize> {
    byte(s, r.start)..byte(s, r.end.max(r.start))
}
fn utf16(s: &str, r: Range<usize>) -> Range<usize> {
    s[..r.start].encode_utf16().count()..s[..r.end].encode_utf16().count()
}

#[derive(Clone, Copy, PartialEq)]
enum FieldStyle {
    Standard,
    SettingsSearch,
    SidebarFilter,
    SessionName,
    Hex,
    PickerHex,
    Session,
    Palette,
}

#[derive(Default)]
struct Layout {
    bounds: Bounds<Pixels>,
    origin: Pixels,
    scroll: Pixels,
    line: Option<ShapedLine>,
    masked: bool,
    omission: Option<Range<usize>>,
    leading_rows: Vec<(usize, ShapedLine)>,
    wrapped: Option<gpui::TextLayout>,
}
/// The active editor owns one wake-up. Schedule the actual edge of its
/// current blink phase, even when another field used to own the timer.
#[derive(Default)]
pub(super) struct CaretTimer {
    deadline: Rc<Cell<Option<Instant>>>,
    task: Option<gpui::Task<()>>,
}

impl CaretTimer {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn armed(&self) -> bool {
        self.deadline.get().is_some()
    }

    pub(super) fn stop(&mut self) {
        self.deadline.set(None);
        self.task = None;
    }

    pub(super) fn schedule<T: 'static>(&mut self, next: Option<Instant>, cx: &mut Context<T>) {
        if self.deadline.get() == next {
            return;
        }
        self.stop();
        let Some(edge) = next else { return };
        self.deadline.set(Some(edge));
        let pending = self.deadline.clone();
        self.task = Some(cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(edge.saturating_duration_since(Instant::now())).await;
            if pending.get() == Some(edge) {
                pending.set(None);
                let _ = weak.update(cx, |_, cx| cx.notify());
            }
        }));
    }
}

struct Composition {
    text: String,
    caret: Range<usize>,
    // A single workspace line can be reused by several different overlays.
    // Keep the identity only while this particular preedit is alive.
    #[cfg(windows)]
    id: Uuid,
}

#[derive(Default)]
pub(super) struct Line {
    selection: Selection,
    document: Option<Rc<RefCell<multiline::Document>>>,
    input_time: Cell<Option<Instant>>,
    drag: bool,
    composition: Option<Composition>,
    layout: Rc<RefCell<Layout>>,
    undo: Vec<(String, Selection)>,
    redo: Vec<(String, Selection)>,
}
// Relay messages can wrap at words. In a URL without spaces, preserve
// the last complete grapheme that fits.
fn wrap_offset(text: &str, edge: usize) -> usize {
    let edge = boundary(text, edge);
    text[..edge]
        .rfind([' ', '：'])
        .map_or(edge, |i| i + text[i..].chars().next().unwrap().len_utf8())
}

/// Indices for a middle-truncated label stay in the original string so that
/// selecting across the ellipsis copies all the omitted characters as well.
fn shorten(text: &str, cells: usize) -> (String, Option<Range<usize>>) {
    let starts: Vec<_> = text.grapheme_indices(true).map(|(i, _)| i).collect();
    if starts.len() <= cells || cells < 3 {
        return (text.into(), None);
    }
    let cut = starts[cells / 2]..starts[starts.len() - (cells - 1) / 2];
    (
        format!("{}…{}", &text[..cut.start], &text[cut.end..]),
        Some(cut),
    )
}

impl Line {
    /// Start a new draft without losing the glyph positions used by mouse-down.
    pub(super) fn can_undo(&self) -> bool {
        !self.undo.is_empty()
    }
    pub(super) fn can_redo(&self) -> bool {
        !self.redo.is_empty()
    }
    pub fn start_edit(&mut self, s: &str) {
        self.undo.clear();
        self.redo.clear();
        self.focus(s, true);
    }
    // ThemePickerHexView replaces the private document's contents while
    // retaining its UTF-16 selection, clamped to the length of "#RRGGBB".
    pub(super) fn sync_picker_hex(&mut self, text: &mut String, rgb: u32) {
        let range = utf16(text, self.selected(text));
        let reversed = self.selection.head < self.selection.anchor;
        self.blur();
        *text = format!("#{rgb:06X}");
        let range = bytes(text, range);
        self.selection = if reversed {
            Selection { anchor: range.end, head: range.start }
        } else {
            Selection { anchor: range.start, head: range.end }
        };
    }
    pub fn focus(&mut self, s: &str, all: bool) {
        self.selection = Selection {
            anchor: if all { 0 } else { s.len() },
            head: s.len(),
        };
        self.blur();
    }
    pub fn caret_phase(&self) -> (bool, Option<Instant>) {
        #[cfg(windows)]
        let period = unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetCaretBlinkTime() };
        #[cfg(not(windows))]
        let period = 530;
        self.caret_at(Instant::now(), period)
    }

    fn caret_at(&self, now: Instant, period_ms: u32) -> (bool, Option<Instant>) {
        if self.selection.head != self.selection.anchor || self.composition.is_some()
            || matches!(period_ms, 0 | u32::MAX)
        {
            return (true, None);
        }
        // A newly created field can already be focused before its first
        // keyboard or mouse event. Anchor once, never to each redraw.
        let start = self.input_time.get().unwrap_or_else(|| {
            self.input_time.set(Some(now));
            now
        });
        let elapsed = now.saturating_duration_since(start).as_nanos();
        let period = u128::from(period_ms) * 1_000_000;
        let remaining = Duration::from_nanos((period - elapsed % period) as u64);
        ((elapsed / period) % 2 == 0, Some(now + remaining))
    }

    pub(super) fn restart_blink(&self) {
        self.input_time.set(Some(Instant::now()));
    }
    pub(super) fn detach_window(&mut self) {
        // The old surface can still paint its final frame. Keep its shaped
        // lines and screen coordinates out of the receiving IME and hit tests.
        self.layout = Default::default();
        self.blur();
    }
    pub fn blur(&mut self) {
        self.restart_blink();
        self.drag = false;
        self.reveal_cursor();
        self.composition = None;
    }
    pub(super) fn discard_preedit(&mut self) -> bool {
        if self.composition.is_none() {
            return false;
        }
        self.blur();
        true
    }
    pub fn selected(&self, s: &str) -> Range<usize> {
        let r = self.selection.range();
        boundary(s, r.start)..boundary(s, r.end)
    }
    pub(super) fn step(s: &str, from: usize, left: bool, word: bool) -> usize {
        if left {
            if word {
                s[..from]
                    .unicode_word_indices()
                    .next_back()
                    .map_or(0, |v| v.0)
            } else {
                s[..from]
                    .grapheme_indices(true)
                    .next_back()
                    .map_or(0, |v| v.0)
            }
        } else if word {
            // Windows Ctrl+Right stops at the start of the next word.
            s.unicode_word_indices()
                .find(|(i, _)| *i > from)
                .map_or(s.len(), |v| v.0)
        } else {
            from + s[from..].graphemes(true).next().map_or(0, str::len)
        }
    }
    fn move_to(&mut self, index: usize, extend: bool) {
        self.restart_blink();
        self.selection.head = index;
        self.reveal_cursor();
        if !extend {
            self.selection.anchor = index;
        }
    }
    pub fn move_key(&mut self, s: &str, key: &str, ctrl: bool, shift: bool) {
        let r = self.selected(s);
        let at = match key {
            "home" => 0,
            "end" => s.len(),
            "left" | "right" if !shift && !ctrl && !r.is_empty() => {
                if key == "left" {
                    r.start
                } else {
                    r.end
                }
            }
            _ => Self::step(s, boundary(s, self.selection.head), key == "left", ctrl),
        };
        self.move_to(at, shift);
    }
    fn replace(&mut self, s: &mut String, r: Range<usize>, insert: &str, secret: bool) {
        let clean = if self.document.is_some() {
            insert.replace("\r\n", "\n").replace('\r', "\n")
                .chars().filter(|c| matches!(c, '\n' | '\t') || !c.is_control()).collect::<String>()
        } else {
            insert.replace(['\n', '\r', '\t'], " ")
                .chars().filter(|c| !c.is_control()).collect::<String>()
        };
        if !secret && s[r.clone()] != clean {
            if self.undo.len() >= 64 {
                self.undo.remove(0);
            }
            self.undo.push((s.clone(), self.selection));
            self.redo.clear();
        }
        let next = r.start + clean.len();
        s.replace_range(r, &clean);
        self.selection = Selection::collapsed(
            s.grapheme_indices(true)
                .find(|(i, _)| *i >= next)
                .map_or(s.len(), |v| v.0),
        );
        self.blur();
    }
    pub fn commit(
        &mut self,
        s: &mut String,
        range: Option<Range<usize>>,
        insert: &str,
        secret: bool,
    ) {
        // Native cancellation after the mark is gone is handled by the
        // input handlers. Internal callers also use "" to delete a selection.
        if self.composition.is_some() && insert.is_empty() && range.is_none() {
            self.blur();
            return;
        }
        let r = range
            .map(|r| bytes(s, r))
            .unwrap_or_else(|| self.selected(s));
        self.replace(s, r, insert, secret)
    }
    pub fn delete(&mut self, s: &mut String, left: bool, word: bool, secret: bool) {
        let r = self.selected(s);
        let r = if r.is_empty() {
            let next = Self::step(s, r.start, left, word);
            next.min(r.start)..next.max(r.start)
        } else {
            r
        };
        self.replace(s, r, "", secret);
    }
    fn history(&mut self, s: &mut String, reverse: bool) {
        let (from, to) = if reverse {
            (&mut self.redo, &mut self.undo)
        } else {
            (&mut self.undo, &mut self.redo)
        };
        if let Some((value, sel)) = from.pop() {
            to.push((std::mem::replace(s, value), self.selection));
            self.selection = sel;
        }
        self.blur();
    }
    // Some(true) means text changed. Some(false) consumes only the key.
    pub fn key(
        &mut self,
        s: &mut String,
        key: &gpui::Keystroke,
        secret: bool,
        cx: &mut gpui::App,
    ) -> Option<bool> {
        let ctrl = key.modifiers.control;
        let shift = key.modifiers.shift;
        if key.modifiers.alt || key.modifiers.platform {
            return None;
        }
        let r = self.selected(s);
        if self.document.is_some() {
            match key.key.as_str() {
                "enter" if !ctrl => {
                    self.replace(s, r, "\n", false);
                    return Some(true);
                }
                "up" | "down" | "pageup" | "pagedown" | "home" | "end" if !ctrl => {
                    self.move_row(s, &key.key, shift);
                    return Some(false);
                }
                _ => {}
            }
        }
        let changed = match key.key.as_str() {
            "a" if ctrl => {
                self.focus(s, true);
                false
            }
            "c" | "x" if ctrl => {
                if secret || r.is_empty() {
                    return Some(false);
                }
                cx.write_to_clipboard(ClipboardItem::new_string(s[r.clone()].to_owned()));
                if key.key == "x" {
                    self.replace(s, r, "", secret);
                    true
                } else {
                    false
                }
            }
            "z" | "y" if ctrl => {
                if secret {
                    return Some(false);
                }
                self.history(s, key.key == "y" || shift);
                true
            }
            "v" if ctrl => {
                if let Some(text) = cx.read_from_clipboard().and_then(|i| i.text()) {
                    self.replace(s, r, &text, secret);
                    true
                } else {
                    false
                }
            }
            "left" | "right" | "home" | "end" => {
                self.move_key(s, &key.key, ctrl, shift);
                false
            }
            "backspace" | "delete" => {
                self.delete(s, key.key == "backspace", ctrl, secret);
                true
            }
            _ => return None,
        };
        Some(changed)
    }
    pub(super) fn commit_composition(&mut self, s: &mut String) {
        if let Some(mark) = self.composition.take() {
            self.commit(s, None, &mark.text, false);
        }
    }
    #[cfg(windows)]
    pub(super) fn composition_id(&self) -> Option<Uuid> {
        self.composition.as_ref().map(|mark| mark.id)
    }
    pub fn mark(
        &mut self,
        s: &str,
        range: Option<Range<usize>>,
        text: &str,
        sel: Option<Range<usize>>,
    ) {
        if text.is_empty() {
            self.blur();
            return;
        }
        if let Some(r) = range.filter(|_| self.composition.is_none()) {
            let r = bytes(s, r);
            self.selection = Selection {
                anchor: r.start,
                head: r.end,
            };
        }
        self.reveal_cursor();
        self.composition = Some(Composition {
            text: text.to_string(),
            caret: sel.map(|r| bytes(text, r)).unwrap_or(text.len()..text.len()),
            #[cfg(windows)]
            id: self.composition_id().unwrap_or_else(Uuid::new_v4),
        });
    }
    fn displayed(&self, s: &str) -> (String, Selection, Option<Range<usize>>) {
        let mut text = s.to_owned();
        if let Some(Composition { text: value, caret, .. }) = &self.composition {
            let r = self.selected(s);
            let start = r.start;
            text.replace_range(r, value);
            (
                text,
                Selection {
                    anchor: start + caret.start,
                    head: start + caret.end,
                },
                Some(start..start + value.len()),
            )
        } else {
            (
                text,
                Selection {
                    anchor: boundary(s, self.selection.anchor),
                    head: boundary(s, self.selection.head),
                },
                None,
            )
        }
    }
    pub fn platform_selection(&self, s: &str) -> UTF16Selection {
        let (text, sel, _) = self.displayed(s);
        UTF16Selection {
            range: utf16(&text, sel.range()),
            reversed: sel.head < sel.anchor,
        }
    }
    pub fn marked(&self, s: &str) -> Option<Range<usize>> {
        let (text, _, r) = self.displayed(s);
        r.map(|v| utf16(&text, v))
    }
    pub fn substring(&self, s: &str, r: Range<usize>, adjust: &mut Option<Range<usize>>) -> String {
        let (text, _, _) = self.displayed(s);
        let r = bytes(&text, r);
        *adjust = Some(utf16(&text, r.clone()));
        text[r].to_owned()
    }
    fn hit(&self, s: &str, point: Point<Pixels>) -> (usize, bool) {
        if let Some(doc) = &self.document {
            let (index, upstream) = doc.borrow().hit(point);
            return (boundary(s, index), upstream);
        }
        (self.layout_hit(s, point), false)
    }
    fn layout_hit(&self, s: &str, point: Point<Pixels>) -> usize {
        let layout = self.layout.borrow();
        if let Some(wrapped) = &layout.wrapped {
            let i = wrapped.index_for_position(point).unwrap_or_else(|i| i);
            return boundary(s, i);
        }
        let Some(line) = &layout.line else {
            return s.len();
        };
        let x = (point.x - layout.origin).max(px(0.));
        let mut offset = 0;
        let height = layout.bounds.size.height / (layout.leading_rows.len() + 1) as f32;
        let mut bottom = layout.bounds.top() + height;
        for (end, row) in &layout.leading_rows {
            if point.y < bottom {
                return boundary(s, offset + row.closest_index_for_x(x));
            }
            offset = *end;
            bottom += height;
        }
        let i = offset + line.closest_index_for_x(x);
        if let Some(cut) = &layout.omission {
            return boundary(
                s,
                if i > cut.start {
                    cut.end + i.saturating_sub(cut.start + "…".len())
                } else {
                    i
                },
            );
        }
        if layout.masked {
            s.grapheme_indices(true)
                .nth(i / "•".len())
                .map_or(s.len(), |v| v.0)
        } else {
            boundary(s, i)
        }
    }
    #[cfg(windows)]
    pub(super) fn insert_at_point(&mut self, s: &mut String, position: Point<Pixels>, text: &str) {
        let (index, _) = self.hit(s, position);
        self.replace(s, index..index, text, false);
    }

    pub fn platform_hit(&self, s: &str, p: Point<Pixels>) -> Option<usize> {
        if !self.layout.borrow().bounds.contains(&p) {
            return None;
        }
        let (text, _, _) = self.displayed(s);
        let (index, _) = self.hit(&text, p);
        Some(text[..index].encode_utf16().count())
    }
    pub fn platform_bounds(&self, s: &str, r: Range<usize>) -> Option<Bounds<Pixels>> {
        let layout = self.layout.borrow();
        let (text, selection, _) = self.displayed(s);
        let r = if r.start == usize::MAX { selection.range() } else { bytes(&text, r) };
        if let Some(doc) = &self.document {
            return doc.borrow().rect(r);
        }
        let line = layout.line.as_ref()?;
        Some(field_rect(
            layout.bounds,
            layout.origin,
            line,
            display_index(&text, r.start, layout.masked)..display_index(&text, r.end, layout.masked),
        ))
    }
    pub fn down(&mut self, s: &str, e: &MouseDownEvent) {
        self.blur();
        let (index, upstream) = self.hit(s, e.position);
        if e.click_count >= 3 {
            if self.document.is_some() {
                self.selection = Selection {
                    anchor: s[..index].rfind('\n').map_or(0, |i| i + 1),
                    head: s[index..].find('\n').map_or(s.len(), |i| index + i + 1),
                };
            } else {
                self.focus(s, true);
            }
        } else if e.click_count == 2 {
            if let Some((i, word)) = s
                .split_word_bound_indices()
                .find(|(i, w)| *i + w.len() > index.min(s.len().saturating_sub(1)))
            {
                self.selection = Selection {
                    anchor: i,
                    head: i + word.len(),
                };
            }
        } else {
            self.move_to_hit(index, upstream, e.modifiers.shift);
            self.drag = true;
        }
    }
    pub fn drag(&mut self, s: &str, e: &MouseMoveEvent) -> bool {
        if !self.drag {
            return false;
        }
        if e.pressed_button != Some(MouseButton::Left) {
            self.drag = false;
            return false;
        }
        self.drag_to(s, e.position)
    }
    pub fn dragging(&self) -> bool {
        self.drag
    }
    pub fn drag_to(&mut self, s: &str, position: Point<Pixels>) -> bool {
        if !self.drag {
            return false;
        }
        let (index, upstream) = self.hit(s, position);
        self.move_to_hit(index, upstream, true)
    }
    pub fn release(&mut self) {
        self.drag = false;
    }
    /// Native wrapping sizes a status or error row to its text. Use the same
    /// layout for both selection and hit testing, even across soft wraps.
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub fn wrapped_bounds(&self) -> Bounds<Pixels> {
        self.layout.borrow().wrapped.as_ref().expect("label painted").bounds()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub fn label_rect(&self, rows: usize, cut: bool) -> Bounds<Pixels> {
        let l = self.layout.borrow();
        assert!(l.line.is_some(), "label was not painted");
        assert_eq!(l.leading_rows.len() + 1, rows, "{:?}", l.bounds);
        assert_eq!(l.omission.is_some(), cut);
        l.bounds
    }

    pub fn wrapped_label(&self, text: &str, highlight: Hsla) -> gpui::StyledText {
        let range = self.selected(text);
        let selected = (!range.is_empty()).then_some((
            range,
            gpui::HighlightStyle {
                background_color: Some(highlight),
                ..Default::default()
            },
        ));
        let label = gpui::StyledText::new(text.to_owned()).with_highlights(selected);
        self.layout.borrow_mut().wrapped = Some(label.layout().clone());
        label
    }

    /// A selectable, read-only label uses the same shaped glyph boundaries
    /// as the editable fields without introducing a caret or an IME client.
    pub fn label(
        &self,
        text: &str,
        size_pt: f32,
        color: Hsla,
        highlight: Hsla,
    ) -> impl IntoElement {
        self.readonly_label(text, size_pt, color, highlight, gpui::TextAlign::Center)
    }
    pub fn readonly_label(
        &self,
        text: &str,
        size_pt: f32,
        color: Hsla,
        highlight: Hsla,
        align: gpui::TextAlign,
    ) -> impl IntoElement {
        let text = text.to_owned();
        let selection = self.selected(&text);
        let layout = self.layout.clone();
        gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                let run = TextRun {
                    len: text.len(),
                    font: window.text_style().font(),
                    color,
                    background_color: None,
                    underline: None,
                    strikethrough: None,
                };
                let shape = |window: &Window, s: &str| {
                    window.text_system().shape_line(
                        s.to_owned().into(),
                        px(size_pt),
                        &[TextRun {
                            len: s.len(),
                            ..run.clone()
                        }],
                        None,
                    )
                };
                let mut line = shape(window, &text);
                let mut leading_rows = Vec::new();
                let mut y = bounds.top();
                let mut offset = 0;
                let rows = if align == gpui::TextAlign::Left {
                    (f32::from(bounds.size.height) / 14.).round().clamp(1., 3.) as usize
                } else {
                    1
                };
                while leading_rows.len() + 1 < rows && line.width > bounds.size.width {
                    let tail = &text[offset..];
                    let edge = line.closest_index_for_x(bounds.size.width);
                    let edge = if line.x_for_index(edge) > bounds.size.width {
                        edge.saturating_sub(1)
                    } else {
                        edge
                    };
                    let split = wrap_offset(tail, edge);
                    if split == 0 || split == tail.len() {
                        break;
                    }
                    offset += split;
                    leading_rows.push((offset, shape(window, &tail[..split])));
                    line = shape(window, &text[offset..]);
                }
                let height = bounds.size.height / (leading_rows.len() + 1) as f32;
                let mut start = 0;
                for (end, row) in &leading_rows {
                    if selection.start < *end && selection.end > start && !selection.is_empty() {
                        let left = row.x_for_index(selection.start.saturating_sub(start));
                        let right = row.x_for_index(selection.end.min(*end) - start);
                        window.paint_quad(gpui::fill(
                            Bounds::new(point(bounds.left() + left, y), size(right - left, height)),
                            highlight,
                        ));
                    }
                    let _ = row.paint(point(bounds.left(), y), height, window, cx);
                    start = *end;
                    y += height;
                }
                let tail = &text[offset..];
                let mut omission = None;
                if align != gpui::TextAlign::Center && line.width > bounds.size.width {
                    let mut cells = (tail.graphemes(true).count() as f32
                        * f32::from(bounds.size.width)
                        / f32::from(line.width))
                    .floor() as usize;
                    while cells >= 3 && line.width > bounds.size.width {
                        let (short, cut) = shorten(tail, cells);
                        line = shape(window, &short);
                        omission = cut.map(|r| offset + r.start..offset + r.end);
                        cells -= 1;
                    }
                }
                let visible = |i: usize| match &omission {
                    Some(cut) if i > cut.start => {
                        cut.start - offset + "…".len() + i.saturating_sub(cut.end)
                    }
                    _ => i.saturating_sub(offset),
                };
                let origin = match align {
                    gpui::TextAlign::Left => bounds.left(),
                    gpui::TextAlign::Center => bounds.left() + (bounds.size.width - line.width) / 2.,
                    gpui::TextAlign::Right => bounds.right() - line.width,
                };
                if !selection.is_empty() && selection.end > offset {
                    let start = line.x_for_index(visible(selection.start));
                    let end = line.x_for_index(visible(selection.end));
                    window.paint_quad(gpui::fill(
                        Bounds::new(point(origin + start, y), size(end - start, height)),
                        highlight,
                    ));
                }
                let _ = line.paint(point(origin, y), height, window, cx);
                *layout.borrow_mut() = Layout {
                    bounds,
                    origin,
                    line: Some(line),
                    omission,
                    leading_rows,
                    ..Default::default()
                };
            },
        )
        .size_full()
    }
    pub fn field(
        &self,
        s: &str,
        hint: &str,
        focused: bool,
        masked: bool,
        right: bool,
        font_size: f32,
        t: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.field_with_suffix(s, hint, focused, masked, right, font_size, t, String::new())
    }
    pub fn field_with_suffix(
        &self,
        s: &str,
        hint: &str,
        focused: bool,
        masked: bool,
        right: bool,
        font_size: f32,
        t: crate::theme::ThemeColors,
        suffix: String,
    ) -> impl IntoElement {
        self.draw_field(s, hint, focused, masked, right, font_size, t, suffix, FieldStyle::Standard)
    }

    pub(super) fn session_name_field(
        &self,
        text: &str,
        hint: &str,
        focused: bool,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, hint, focused, false, false, 11., theme, String::new(), FieldStyle::SessionName)
    }

    // WorkspaceModel.isPointInsideSidebarSessionRenameField uses the
    // field's real frame, including its small editing margin.
    pub(super) fn in_session_name(&self, p: Point<Pixels>) -> bool {
        let r = self.layout.borrow().bounds;
        r.size.width > px(0.) && r.size.height > px(0.)
            && p.x >= r.left() - px(4.) && p.x < r.right() + px(4.)
            && p.y >= r.top() - px(3.) && p.y < r.bottom() + px(3.)
    }

    pub(super) fn sidebar_filter_field(
        &self,
        text: &str,
        hint: &str,
        focused: bool,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, hint, focused, false, false, 12., theme, String::new(), FieldStyle::SidebarFilter)
    }

    pub(super) fn settings_search_field(
        &self,
        text: &str,
        hint: &str,
        focused: bool,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, hint, focused, false, false, 13., theme, String::new(), FieldStyle::SettingsSearch)
    }

    pub(super) fn hex_field(
        &self,
        text: &str,
        focused: bool,
        size: f32,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, "Hex", focused, false, false, size, theme, String::new(), FieldStyle::Hex)
    }

    pub(super) fn picker_hex_field(
        &self,
        text: &str,
        focused: bool,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, "", focused, false, false, 11., theme, String::new(), FieldStyle::PickerHex)
    }

    pub(super) fn session_field(
        &self,
        text: &str,
        hint: &str,
        focused: bool,
        theme: crate::theme::ThemeColors,
    ) -> impl IntoElement {
        self.draw_field(text, hint, focused, false, false, 13., theme, String::new(), FieldStyle::Session)
    }

    pub(super) fn palette_field(
        &self,
        text: &str,
        hint: &str,
        focused: bool,
        chinese: bool,
        theme: crate::theme::ThemeColors,
        scale: f32,
    ) -> impl IntoElement {
        // The same shaped line positions the text, caret, selection and IME.
        let size = if chinese { 14. } else { 14.5 } * scale;
        self.draw_field(text, hint, focused, false, false, size, theme, String::new(), FieldStyle::Palette)
    }

    fn draw_field(
        &self,
        s: &str,
        hint: &str,
        focused: bool,
        masked: bool,
        right: bool,
        font_size: f32,
        t: crate::theme::ThemeColors,
        suffix: String,
        style: FieldStyle,
    ) -> impl IntoElement {
        let layout = self.layout.clone();
        // Reserve the same two points for the insertion bar that the field
        // already excludes from the text viewport, including the right edge.
        let picker = style == FieldStyle::PickerHex;
        let caret_width = if picker { 1. } else if style == FieldStyle::Session { 1.5 } else { 2. };
        let show_caret = focused && self.caret_phase().0;
        let (text, sel, marked) = self.displayed(s);
        let empty = text.is_empty();
        let visible = if empty {
            hint.to_owned()
        } else if masked {
            "•".repeat(text.graphemes(true).count())
        } else {
            text.clone()
        };
        let anchor = display_index(&text, sel.anchor, masked);
        let head = display_index(&text, sel.head, masked);
        let marked = marked
            .map(|r| display_index(&text, r.start, masked)..display_index(&text, r.end, masked));
        div().flex_1().min_w_0().h(px(if picker { 13. } else { 18. })).overflow_hidden().child(
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, window, cx| {
                    let color = if empty && style == FieldStyle::SidebarFilter {
                        t.fg_alpha(0.7)
                    } else if empty && style == FieldStyle::SessionName {
                        t.fg_alpha(0.45)
                    } else if empty && style == FieldStyle::Session {
                        t.tertiary
                    } else if empty {
                        // AppKit field prompts use neutral system ink even
                        // when the surrounding chrome is tinted by the theme.
                        hsla(
                            0.,
                            0.,
                            if t.dark { 1. } else { 0. },
                            match (style, t.dark) {
                                (FieldStyle::SettingsSearch, true) => 0.46,
                                (FieldStyle::SettingsSearch, false) => 0.49,
                                (_, true) => 0.53,
                                (_, false) => 0.52,
                            },
                        )
                    } else {
                        t.foreground
                    };
                    let run = TextRun {
                        len: visible.len(),
                        font: window.text_style().font(),
                        color,
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    };
                    let height = bounds.size.height;
                    let width = (bounds.size.width - px(2.)).max(px(0.));
                    let shape = |text: gpui::SharedString| {
                        let mut run = run.clone();
                        run.len = text.len();
                        window.text_system().shape_line(text, px(font_size), &[run], None)
                    };
                    let visible: gpui::SharedString = visible.into();
                    let mut line = shape(visible.clone());
                    // AppKit's plain palette field clips the prompt at the
                    // viewport edge. Only session labels insert an ellipsis.
                    if empty && style == FieldStyle::Session && line.width > width {
                        let available = width - shape("…".into()).width;
                        let prompt = abbreviated_hint(&visible, |i| line.x_for_index(i) <= available);
                        line = shape(prompt.into());
                    }
                    let caret = line.x_for_index(head);
                    let mut l = layout.borrow_mut();
                    l.scroll = if empty || (!focused && matches!(style, FieldStyle::Standard | FieldStyle::SettingsSearch | FieldStyle::SidebarFilter | FieldStyle::Hex)) {
                        px(0.)
                    } else if !focused {
                        // Fade from the same visible substring even after keyboard focus
                        // has already moved to the terminal.
                        l.scroll.min((line.width - width).max(px(0.)))
                    } else {
                        l.scroll
                            .min(caret)
                            .max(caret - width)
                            .clamp(px(0.), (line.width - width).max(px(0.)))
                    };
                    let origin = if style == FieldStyle::Hex && line.width <= width {
                        bounds.left() + (bounds.size.width - line.width) * 0.5
                    } else if right && (line.width <= width || (!focused && !empty)) {
                        bounds.right() - line.width - px(2.)
                    } else {
                        bounds.left() - l.scroll
                    };
                    let x = |i| {
                        if empty && right {
                            bounds.right() - px(2.)
                        } else {
                            origin + line.x_for_index(i)
                        }
                    };
                    let active = focused && editor_window_active(window, cx);
                    if focused && anchor != head && (active || matches!(style, FieldStyle::Standard | FieldStyle::SettingsSearch | FieldStyle::SidebarFilter | FieldStyle::Hex)) {
                        window.paint_quad(gpui::fill(
                            Bounds::new(
                                point(x(anchor.min(head)), bounds.top()),
                                size((x(head) - x(anchor)).abs(), height),
                            ),
                            if active { t.accent_solid.opacity(0.27) } else { t.fg_alpha(0.16) },
                        ));
                    }
                    // DirectWrite places the single-line search label one point
                    // above the center of the magnifying glass.
                    let y = bounds.top() + if right || picker { px(0.) } else { px(1.) };
                    if !suffix.is_empty()
                        && !empty
                        && marked.is_none()
                        && line.width + px(8.) < bounds.size.width
                    {
                        let available = bounds.right() - origin - line.width;
                        let ghost_line = |text: gpui::SharedString| {
                            let mut ghost_run = run.clone();
                            ghost_run.color = t.tertiary;
                            ghost_run.len = text.len();
                            window.text_system().shape_line(text, px(font_size), &[ghost_run], None)
                        };
                        let mut ghost = ghost_line(suffix.clone().into());
                        if ghost.width > available {
                            let room = available - ghost_line("…".into()).width;
                            if room >= px(0.) {
                                let clipped = abbreviated_hint(&suffix, |i| ghost.x_for_index(i) <= room);
                                ghost = ghost_line(clipped.into());
                            }
                        }
                        if ghost.width <= available {
                            let _ = ghost.paint(point(origin + line.width, y), height, window, cx);
                        }
                    }
                    let _ = line.paint(point(origin, y), height, window, cx);
                    if let Some(r) = marked {
                        #[cfg(windows)]
                        if active {
                            let caret = field_rect(bounds, origin, &line, anchor.min(head)..anchor.max(head));
                            crate::terminal::ime::defer_candidates(window, cx, caret);
                        }
                        window.paint_quad(gpui::fill(
                            Bounds::new(
                                point(x(r.start), bounds.bottom() - px(1.)),
                                size((x(r.end) - x(r.start)).max(px(1.)), px(1.)),
                            ),
                            color,
                        ));
                    }
                    if active && show_caret && anchor == head {
                        window.paint_quad(gpui::fill(
                            Bounds::new(
                                point(x(head), bounds.top() + px(1.)),
                                size(px(caret_width), height - px(2.)),
                            ),
                            if picker { t.foreground } else { rgb(if t.dark { 0x3488ff } else { 0x3478f6 }).into() },
                        ));
                    }
                    l.masked = masked;
                    l.bounds = bounds;
                    l.origin = if empty && right {
                        bounds.right() - px(2.)
                    } else {
                        origin
                    };
                    l.line = Some(line);
                },
            )
            .size_full(),
        )
    }
}
pub(super) fn abbreviated_hint(hint: &str, fits: impl Fn(usize) -> bool) -> String {
    let end = hint.grapheme_indices(true)
        .take_while(|(index, _)| fits(*index))
        .last().map_or(0, |(index, _)| index);
    format!("{}…", hint[..end].trim_end())
}

// Match the field's horizontal scroll and clipping for both GPUI queries
// and the Windows candidate window, including right-aligned masked values.
fn field_rect(bounds: Bounds<Pixels>, origin: Pixels, line: &ShapedLine, r: Range<usize>) -> Bounds<Pixels> {
    let x = |i| origin + line.x_for_index(i);
    let left = x(r.start).clamp(bounds.left(), (bounds.right() - px(1.)).max(bounds.left()));
    let width = (x(r.end).min(bounds.right()) - left).max(px(1.));
    Bounds::new(point(left, bounds.top()), size(width, bounds.size.height))
}

fn display_index(text: &str, index: usize, masked: bool) -> usize {
    if masked {
        text[..index].graphemes(true).count() * "•".len()
    } else {
        index
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn session_name_margin_tracks_the_field_on_either_sidebar() {
        let line = Line::default();
        assert!(!line.in_session_name(point(px(0.), px(0.))));
        for x in [22., 1062.] {
            line.layout.borrow_mut().bounds =
                Bounds::new(point(px(x), px(115.)), size(px(158.), px(18.)));
            let inside = |dx, y| line.in_session_name(point(px(x + dx), px(y)));
            assert!(inside(-4., 112.));
            assert!(inside(161.9, 135.9));
            assert!(!inside(-4.1, 120.));
            assert!(!inside(0., 111.9));
            assert!(!inside(162., 120.));
            assert!(!inside(0., 136.));
        }
    }

    #[test]
    fn picker_echo_preserves_reversed_utf16_selection_and_clamps_it() {
        let mut line = Line::default();
        let mut text = "🌊01234567".to_owned();
        line.selection = Selection { anchor: text.len(), head: "🌊0".len() };
        line.sync_picker_hex(&mut text, 0x0969da);
        assert_eq!(text, "#0969DA");
        let after = line.platform_selection(&text);
        assert_eq!(after.range, 3..7);
        assert!(after.reversed);
        assert!(!line.can_undo());
    }

    #[test]
    fn initially_focused_field_blinks_on_the_first_system_interval() {
        let line = Line::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        assert_eq!(line.caret_at(start, 530), (true, Some(at(530))));
        assert_eq!(line.caret_at(at(529), 530), (true, Some(at(530))));
        assert_eq!(line.caret_at(at(530), 530), (false, Some(at(1060))));
        assert_eq!(line.caret_at(at(1060), 530), (true, Some(at(1590))));
        // A late wakeup skips missed phases instead of replaying them.
        assert_eq!(line.caret_at(at(2800), 530), (false, Some(at(3180))));
    }

    #[test]
    fn typing_moves_the_deadline_but_submillisecond_redraws_do_not() {
        let mut line = Line::default();
        let mut text = String::new();
        let old = Instant::now() - Duration::from_millis(750);
        line.input_time.set(Some(old));
        assert_eq!(line.caret_at(old + Duration::from_millis(750), 500).0, false);
        line.commit(&mut text, None, "名", false);
        let typed = line.input_time.get().unwrap();
        let edge = typed + Duration::from_millis(500);
        for us in [0, 500, 21_100, 499_900] {
            assert_eq!(line.caret_at(typed + Duration::from_micros(us), 500), (true, Some(edge)));
        }
        assert_eq!(line.caret_at(edge, 500), (false, Some(edge + Duration::from_millis(500))));
        assert_eq!(line.platform_selection(&text).range, 1..1);
    }

    #[test]
    fn selection_composition_and_disabled_blink_have_no_wakeups() {
        let mut line = Line::default();
        let text = "server";
        let now = Instant::now();
        for period in [0, u32::MAX] {
            assert_eq!(line.caret_at(now, period), (true, None));
        }
        line.focus(text, true);
        assert_eq!(line.caret_at(now, 500), (true, None));
        line.move_key(text, "right", false, false);
        line.mark(text, None, "中", Some(1..1));
        assert_eq!(line.caret_at(now, 500), (true, None));
        line.mark(text, None, "", None);
        let resumed = line.input_time.get().unwrap();
        assert_eq!(line.caret_at(resumed, 500), (true, Some(resumed + Duration::from_millis(500))));
        assert_eq!(line.selected(text), text.len()..text.len());
    }

    #[test]
    fn reactivation_restarts_the_caret_without_changing_selection() {
        let mut line = Line::default();
        let s = "端口";
        line.focus(s, true);
        line.blur();
        line.restart_blink();
        assert_eq!(line.selected(s), 0..s.len());
        assert_eq!(line.caret_phase(), (true, None));
        line.move_key(s, "right", false, false);
        line.input_time.set(Some(std::time::Instant::now() - Duration::from_secs(5)));
        let activation = std::time::Instant::now();
        line.restart_blink();
        assert!(line.input_time.get().unwrap() >= activation);
        assert_eq!(line.selected(s), s.len()..s.len());
        assert!(line.caret_phase().0);
    }

    #[test]
    fn label_rows_keep_words_and_complete_graphemes() {
        assert_eq!(wrap_offset("Reachable at https://relay", 20), 13);
        assert_eq!(wrap_offset("地址：https://relay", 12), "地址：".len());
        assert_eq!(wrap_offset("abc👨‍💻de", 8), 3);
        assert_eq!(wrap_offset("https://relay", 7), 7);
        assert_eq!(wrap_offset("abc", 0), 0);
    }

    #[test]
    fn abbreviated_label_keeps_original_utf8_offsets() {
        let s = "a👨‍💻bcd中ef";
        let (label, cut) = shorten(s, 5);
        assert_eq!(label, "a👨‍💻…ef");
        assert_eq!(&s[cut.unwrap()], "bcd中");
        assert_eq!(shorten(s, 8), (s.to_string(), None));
    }

    #[test]
    fn extended_graphemes_are_indivisible() {
        let mut s = String::from("字e\u{301}👩🏽‍💻国");
        let mut edit = Line::default();
        edit.focus(&s, false);
        edit.move_key(&s, "left", false, false);
        edit.delete(&mut s, true, false, false);
        assert_eq!(s, "字e\u{301}国");
        edit.move_key(&s, "left", false, true);
        assert_eq!(edit.platform_selection(&s).range, 1..3);
        assert!(edit.platform_selection(&s).reversed);
        edit.commit(&mut s, None, "体", false);
        assert_eq!(s, "字体国");
        edit.history(&mut s, false);
        assert_eq!(&s[edit.selected(&s)], "e\u{301}");
        edit.history(&mut s, true);
        assert_eq!(s, "字体国");
    }
    #[test]
    fn covering_an_editor_discards_only_the_uncommitted_candidate() {
        let mut line = Line::default();
        let text = "保留 draft";
        line.focus(text, true);
        line.mark(text, None, "ni", Some(2..2));
        assert!(line.discard_preedit());
        assert!(line.marked(text).is_none());
        assert_eq!(line.selected(text), 0..text.len());
        assert!(!line.can_undo());
        assert!(!line.discard_preedit());
    }

    #[test]
    fn composition_is_temporary_and_uses_utf16() {
        let mut s = String::from("x🌙主题");
        let mut edit = Line::default();
        edit.mark(&s, Some(3..5), "工具", Some(1..1));
        assert_eq!(edit.platform_selection(&s).range, 4..4);
        assert_eq!(edit.marked(&s), Some(3..5));
        assert_eq!(edit.substring(&s, 1..4, &mut None), "🌙工");
        edit.mark(&s, None, "工具栏", None);
        assert_eq!(edit.marked(&s), Some(3..6));
        edit.commit(&mut s, None, "", false);
        assert_eq!(s, "x🌙主题");
        edit.commit(&mut s, Some(1..3), "a", false);
        assert_eq!(s, "xa主题");
        edit.mark(&s, Some(2..4), "配置", None);
        edit.commit(&mut s, None, "设置", false);
        assert_eq!(s, "xa设置");
        assert!(edit.marked(&s).is_none());
    }
    #[cfg(windows)]
    #[test]
    fn composition_identity_survives_updates_but_not_editor_reuse() {
        let mut edit = Line::default();
        edit.mark("", None, "p", None);
        let first = edit.composition_id().unwrap();
        edit.mark("", None, "pin", Some(1..1));
        assert_eq!(edit.composition_id(), Some(first));
        edit.start_edit("");
        assert_eq!(edit.composition_id(), None);
        edit.mark("", None, "pin", None);
        assert_ne!(edit.composition_id().unwrap(), first);
        edit.mark("", None, "", None);
        assert_eq!(edit.composition_id(), None);
    }

    #[test]
    fn ime_cancel_restores_selection_for_clear_and_undo() {
        let mut s = String::from("A🙂项目");
        let mut edit = Line::default();
        edit.focus(&s, false);
        edit.move_key(&s, "left", false, true);
        edit.mark(&s, None, "wen", Some(1..1));
        assert_eq!(edit.platform_selection(&s).range, 5..5);
        edit.mark(&s, None, "", None);
        assert_eq!(s, "A🙂项目");
        assert_eq!(edit.platform_selection(&s).range, 4..5);
        assert!(edit.platform_selection(&s).reversed);
        assert!(!edit.can_undo());
        edit.commit(&mut s, None, "", false);
        assert_eq!(s, "A🙂项");
        edit.history(&mut s, false);
        assert_eq!(&s[edit.selected(&s)], "目");
    }

    #[test]
    fn words_and_secret_history() {
        let mut s = String::from("new tab option");
        let mut edit = Line::default();
        edit.focus(&s, false);
        edit.move_key(&s, "left", true, true);
        assert_eq!(&s[edit.selected(&s)], "option");
        edit.delete(&mut s, true, false, true);
        edit.commit(&mut s, None, "masked", true);
        assert_eq!(s, "new tab masked");
        assert!(edit.undo.is_empty() && edit.redo.is_empty());
        assert_eq!(display_index("a👩‍💻", "a👩‍💻".len(), true), "••".len());
    }
}

#[test]
fn hint_abbreviation_keeps_graphemes_and_drops_trailing_spaces() {
    assert_eq!(abbreviated_hint("Select Fade Inactive Panes…", |n| n <= 12), "Select Fade…");
    assert_eq!(abbreviated_hint("光标🧑‍💻样式", |n| n <= 10), "光标…");
    assert_eq!(abbreviated_hint("No space", |_| false), "…");
}
