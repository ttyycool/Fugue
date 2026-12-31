//! Terminal-local marked text. IME offsets are UTF-16, GPUI shapes UTF-8,
//! and the PTY sees only the final commit.
use super::TerminalCanvasMetrics;
use crate::theme::ThemeColors;
use gpui::{
    fill, point, px, size, App, Bounds, Font, Pixels, Point, SharedString, TextRun, UnderlineStyle,
    Window,
};
use std::ops::Range;
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

#[derive(Clone)]
pub(crate) struct Preedit {
    pub owner: Uuid,
    pub text: SharedString,
    pub selection: Range<usize>,
}

// Keep surrogate pairs, combining marks and joined emoji intact.
fn normalize(text: &str, range: Range<usize>) -> (Range<usize>, Range<usize>) {
    let mut start = (0, 0);
    let mut end = (0, 0);
    for g in text.graphemes(true) {
        end = (end.0 + g.encode_utf16().count(), end.1 + g.len());
        if end.0 <= range.start {
            start = end;
        }
        if end.0 >= range.end {
            break;
        }
    }
    if range.is_empty() {
        end = start;
    }
    (start.0..end.0, start.1..end.1)
}

impl Preedit {
    pub fn new(owner: Uuid, text: &str, selection: Option<Range<usize>>) -> Option<Self> {
        if text.is_empty() {
            return None;
        }
        let len = text.encode_utf16().count();
        Some(Self {
            owner,
            text: text.to_owned().into(),
            selection: normalize(text, selection.unwrap_or(len..len)).0,
        })
    }

    pub fn substring(&self, range: Range<usize>, adjusted: &mut Option<Range<usize>>) -> String {
        let (actual, bytes) = normalize(&self.text, range);
        *adjusted = Some(actual);
        self.text[bytes].to_owned()
    }
}

const CARET_WIDTH: f32 = 1.5;

struct Cluster {
    units: Range<usize>,
    rect: Bounds<Pixels>,
}

pub(crate) struct Layout {
    clusters: Vec<Cluster>,
    end: Bounds<Pixels>,
    length: usize,
    caret_limit: Pixels,
}

impl Layout {
    fn new(
        grid: TerminalCanvasMetrics,
        text: &str,
        selection_start: usize,
        scale: f32,
        mut measure: impl FnMut(&str, usize) -> f32,
    ) -> Option<Self> {
        let (column, row) = grid.cursor;
        if !grid.cursor_in_view() || grid.cell_w <= 0. || grid.line_h <= 0. {
            return None;
        }
        let width = grid.cols as f32 * grid.cell_w;
        let mut x = column as f32 * grid.cell_w;
        let mut y = row;
        let mut anchor_row = row;
        let mut length = 0;
        let mut clusters = Vec::new();
        let rect = |x: f32, y: usize, w: f32| {
            Bounds::new(
                point(
                    px(grid.origin_x + x),
                    px(grid.origin_y + (y as f32 - grid.fraction) * grid.line_h),
                ),
                size(px(w), px(grid.line_h)),
            )
        };
        for g in text.graphemes(true) {
            let start = length;
            length += g.encode_utf16().count();
            let newline = matches!(g, "\n" | "\r" | "\r\n");
            let mut advance = measure(g, start).min(width);
            let remaining = width - x;
            if x > 0. && advance > remaining {
                // The grid rounds an M to device pixels, but DirectWrite returns
                // fractional advances. Keep the last cluster on this row only
                // if its right edge rounds to the same physical pixel.
                if remaining > 0. && (advance - remaining) * scale.max(1.) < 0.5 {
                    advance = remaining;
                } else {
                    x = 0.;
                    y += 1;
                }
            }
            if start <= selection_start {
                anchor_row = y;
            }
            clusters.push(Cluster {
                units: start..length,
                rect: rect(x, y, advance),
            });
            if newline {
                x = 0.;
                y += 1;
            } else {
                x += advance;
            }
        }
        // Move only the overlay when it runs past the bottom of the viewport.
        // A tall composition can exceed the whole pane. Start at the top
        // like PreeditLayout, then scroll just enough to keep the active
        // clause in view. Include the empty line after a trailing newline.
        if selection_start >= length {
            anchor_row = y;
        }
        let overflow = (y + 1).saturating_sub(grid.rows);
        let reveal = (anchor_row + 1).saturating_sub(grid.rows);
        let shift = px(overflow.min(row).max(reveal) as f32 * grid.line_h);
        for c in &mut clusters {
            c.rect.origin.y -= shift;
        }
        let mut end = rect(x.min(width), y, 0.);
        end.origin.y -= shift;
        let caret_limit = px(grid.origin_x + (width - CARET_WIDTH).max(0.));
        end.origin.x = end.left().min(caret_limit);
        Some(Self {
            caret_limit,
            clusters,
            end,
            length,
        })
    }

    pub fn first_rect(&self, range: Range<usize>) -> Bounds<Pixels> {
        let mut it = self
            .clusters
            .iter()
            .skip_while(|c| c.units.end <= range.start);
        let Some(first) = it.next() else {
            return self.end;
        };
        let mut rect = first.rect;
        if range.is_empty() {
            rect.size.width = px(0.);
            rect.origin.x = rect.left().min(self.caret_limit);
        } else {
            for c in
                it.take_while(|c| c.units.start < range.end && c.rect.top() == first.rect.top())
            {
                rect.size.width += c.rect.size.width;
            }
        }
        rect
    }

    pub fn hit(&self, at: Point<Pixels>) -> usize {
        if at.y >= self.end.top() && at.x >= self.end.left() {
            return self.length;
        }
        for c in &self.clusters {
            if at.y < c.rect.top() || (at.y < c.rect.bottom() && at.x < c.rect.right()) {
                return c.units.start;
            }
        }
        self.length
    }

    pub fn measure(
        grid: TerminalCanvasMetrics,
        mark: Option<&Preedit>,
        font: &Font,
        win: &Window,
    ) -> Option<Self> {
        let (text, start) = mark.map_or(("", 0), |mark| (mark.text.as_ref(), mark.selection.start));
        Self::new(grid, text, start, win.scale_factor(), |g, _| {
            if matches!(g, "\r" | "\n" | "\r\n") {
                0.
            } else {
                shape(g, grid, font, gpui::black(), win).width.into()
            }
        })
    }
}

fn shape(
    text: &str,
    grid: TerminalCanvasMetrics,
    font: &Font,
    color: gpui::Hsla,
    win: &Window,
) -> gpui::ShapedLine {
    let run = TextRun {
        len: text.len(),
        font: font.clone(),
        color,
        background_color: None,
        underline: Some(UnderlineStyle {
            thickness: px(1.),
            color: Some(color),
            wavy: false,
        }),
        strikethrough: None,
    };
    win.text_system().shape_line(
        SharedString::from(text.to_owned()),
        px(grid.font_size),
        &[run],
        None,
    )
}

pub(super) fn paint(
    mark: &Preedit,
    grid: TerminalCanvasMetrics,
    font: &Font,
    theme: &ThemeColors,
    delegates_background: bool,
    win: &mut Window,
    cx: &mut App,
) {
    let mut glyphs = Vec::new();
    let Some(layout) = Layout::new(
        grid,
        &mark.text,
        mark.selection.start,
        win.scale_factor(),
        |g, start| {
            if matches!(g, "\r" | "\n" | "\r\n") {
                glyphs.push(None);
                return 0.;
            }
            let selected = mark.selection.contains(&start);
            let line = shape(
                g,
                grid,
                font,
                if selected {
                    theme.selection_foreground
                } else {
                    theme.foreground
                },
                win,
            );
            let width = line.width.into();
            let background = if selected {
                Some(theme.selection)
            } else {
                (!delegates_background).then_some(theme.background)
            };
            glyphs.push(Some((line, background)));
            width
        },
    ) else {
        return;
    };
    let caret = layout.first_rect(mark.selection.clone());
    let viewport = Bounds::new(
        point(px(grid.origin_x), px(grid.origin_y)),
        size(
            px(grid.cell_w * grid.cols as f32),
            px(grid.line_h * grid.rows as f32),
        ),
    );
    win.with_content_mask(Some(gpui::ContentMask { bounds: viewport }), |win| {
        for (c, glyph) in layout.clusters.iter().zip(&glyphs) {
            if let Some((line, bg)) = glyph {
                if let Some(bg) = bg {
                    win.paint_quad(fill(c.rect, *bg));
                }
                let _ = line.paint(c.rect.origin, c.rect.size.height, win, cx);
            }
        }
        if mark.selection.is_empty() {
            let mut bar = caret;
            bar.size.width = px(CARET_WIDTH);
            win.paint_quad(fill(bar, theme.cursor));
        }
    });
    #[cfg(windows)]
    defer_candidates(win, cx, caret);
}

// Candidate windows are positioned outside paint because IMM can dispatch
// synchronous messages. Keep only the newest painted anchor on the active
// composition. Committing, cancelling or replacing it drops any pending work.
#[cfg(windows)]
pub(crate) fn defer_candidates(win: &Window, cx: &mut App, caret: Bounds<Pixels>) {
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else { return };
    let schedule = WATCH.with_borrow_mut(|map| {
        map.get_mut(&hwnd).is_some_and(|watch| watch.queue_anchor(caret))
    });
    if schedule {
        win.defer(cx, move |win, _| {
            let caret = WATCH.with_borrow_mut(|map| map.get_mut(&hwnd)?.take_anchor());
            if let Some(caret) = caret {
                position_candidates(win, caret);
            }
        });
    }
}

#[cfg(windows)]
fn position_candidates(win: &Window, caret: Bounds<Pixels>) {
    use windows_sys::Win32::{
        Foundation::{POINT, RECT},
        UI::Input::Ime::*,
    };
    if !win.is_window_active() {
        return;
    }
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else {
        return;
    };
    if ended(win) {
        return;
    }
    let scale = |n: Pixels| (f32::from(n) * win.scale_factor()).round() as i32;
    let x = scale(caret.left());
    let y = scale(caret.bottom());
    let top = scale(caret.top());
    let right = scale(caret.right()).max(x + 1);
    // GPUI sets the initial location on WM_IME_STARTCOMPOSITION only.
    // Keep it current through wrapping, caret movement and DPI changes.
    unsafe {
        let ctx = ImmGetContext(hwnd as _);
        if ctx.is_null() {
            return;
        }
        let mut old: CANDIDATEFORM = std::mem::zeroed();
        if ImmGetCandidateWindow(ctx, 0, &mut old) == 0
            || old.dwStyle != CFS_EXCLUDE
            || (
                old.ptCurrentPos.x,
                old.ptCurrentPos.y,
                old.rcArea.left,
                old.rcArea.top,
                old.rcArea.right,
                old.rcArea.bottom,
            ) != (x, y, x, top, right, y)
        {
            let form = CANDIDATEFORM {
                dwIndex: 0,
                dwStyle: CFS_EXCLUDE,
                ptCurrentPos: POINT { x, y },
                rcArea: RECT {
                    left: x,
                    top,
                    right,
                    bottom: y,
                },
            };
            ImmSetCandidateWindow(ctx, &form);
        }
        ImmReleaseContext(hwnd as _, ctx);
    }
}

// GPUI 0.2 handles COMPSTR/RESULTSTR, but some input methods cancel
// with WM_IME_ENDCOMPOSITION alone. Wake the window's editor even when it
// has no blink timer (e.g. a text selection). Never enter GPUI inside the
// native callback. Keep ownership separate from the displayed string:
// opening Find or switching panes can remove it before the next render.
#[cfg(windows)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Owner {
    Terminal(Uuid),
    Field(Uuid),
}

#[cfg(windows)]
enum Watch {
    Active {
        wake: tokio::sync::oneshot::Sender<()>,
        owner: Option<Owner>,
        anchor: Option<Bounds<Pixels>>,
    },
    Ended,
    Cancelled(Uuid),
}

#[cfg(windows)]
impl Watch {
    fn queue_anchor(&mut self, caret: Bounds<Pixels>) -> bool {
        let Self::Active { anchor, .. } = self else { return false };
        anchor.replace(caret).is_none()
    }

    fn take_anchor(&mut self) -> Option<Bounds<Pixels>> {
        let Self::Active { anchor, .. } = self else { return None };
        anchor.take()
    }
}

#[cfg(windows)]
thread_local! {
    static WATCH: std::cell::RefCell<std::collections::HashMap<isize, Watch>> = Default::default();
}

#[cfg(windows)]
pub(crate) fn bind_owner(win: &Window, target: Owner) {
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else { return };
    WATCH.with_borrow_mut(|map| {
        if let Some(Watch::Active { owner, anchor, .. }) = map.get_mut(&hwnd) {
            if *owner != Some(target) {
                *anchor = None;
                *owner = Some(target);
            }
        }
    });
}

#[cfg(windows)]
pub(crate) fn owner(win: &Window) -> Option<Owner> {
    WATCH.with_borrow(|map| {
        if map.is_empty() {
            return None;
        }
        match map.get(&crate::app_icon::native::hwnd(win)?) {
            Some(Watch::Active { owner, .. }) => *owner,
            _ => None,
        }
    })
}

#[cfg(windows)]
fn cancelled(hwnd: isize) -> Option<Uuid> {
    WATCH.with_borrow(|map| match map.get(&hwnd) {
        Some(Watch::Cancelled(token)) => Some(*token),
        _ => None,
    })
}

// Install before the first marked string. GPUI normally asks the shortcut
// handler first, then calls TranslateMessage only for unhandled keys. The
// initial IME key can arrive before the editor has a marked range.
#[cfg(windows)]
pub(crate) fn install(win: &Window) -> Option<isize> {
    use windows_sys::Win32::UI::Shell::SetWindowSubclass;
    let hwnd = crate::app_icon::native::hwnd(win)?;
    let installed = unsafe { SetWindowSubclass(hwnd as _, Some(composition_message), 1, 0) };
    (installed != 0).then_some(hwnd)
}

// Some IMEs commit a segment and start the next preedit in one update.
// GPUI 0.2 reads COMPSTR before RESULTSTR, which otherwise clears the new
// preedit on commit. Leave caret, attributes and clauses with their string.
#[cfg(windows)]
fn split_composition(flags: u32) -> Option<(u32, u32)> {
    use windows_sys::Win32::UI::Input::Ime::*;
    if flags & GCS_RESULTSTR == 0 || flags & GCS_COMPSTR == 0 {
        return None;
    }
    let result = GCS_RESULTSTR | GCS_RESULTCLAUSE | GCS_RESULTREADSTR | GCS_RESULTREADCLAUSE;
    Some((flags & result, flags & !result))
}

// GPUI only reads GCS_CURSORPOS while reading GCS_COMPSTR. Ask for the
// unchanged string too if the IME moved just the insertion point. Never
// synthesize a preedit for a commit, a cancellation or an idle editor.
#[cfg(windows)]
fn caret_update(flags: u32, composing: bool) -> u32 {
    use windows_sys::Win32::UI::Input::Ime::{GCS_COMPSTR, GCS_CURSORPOS, GCS_RESULTSTR};
    if composing && flags & GCS_CURSORPOS != 0 && flags & GCS_RESULTSTR == 0 {
        flags | GCS_COMPSTR
    } else {
        flags
    }
}

#[cfg(windows)]
unsafe extern "system" fn composition_message(
    hwnd: windows_sys::Win32::Foundation::HWND,
    msg: u32,
    w: usize,
    l: isize,
    id: usize,
    _: usize,
) -> isize {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::VK_PROCESSKEY, Shell::*, WindowsAndMessaging::*,
    };
    match msg {
        // VK_PROCESSKEY belongs to the IME even before WM_IME_STARTCOMPOSITION.
        // Resolving its underlying letter here can send it through CSI-u or
        // a shortcut, preventing the IME from starting. GPUI's Windows pump
        // dispatches without translation, so translate exactly once here.
        WM_KEYDOWN | WM_KEYUP if w == VK_PROCESSKEY as usize => {
            if msg == WM_KEYDOWN {
                TranslateMessage(&MSG {
                    hwnd,
                    message: msg,
                    wParam: w,
                    lParam: l,
                    time: GetMessageTime() as u32,
                    pt: windows_sys::Win32::Foundation::POINT { x: 0, y: 0 },
                });
            }
            return 0;
        }
        WM_IME_STARTCOMPOSITION => {
            // An IME can replace a cancelled composition without sending END.
            if cancelled(hwnd as isize).is_some() {
                WATCH.with_borrow_mut(|map| map.remove(&(hwnd as isize)));
            }
        }
        WM_IME_COMPOSITION => {
            if cancelled(hwnd as isize).is_some() {
                return 0;
            }
            if let Some((result, next)) = split_composition(l as u32) {
                DefSubclassProc(hwnd, msg, w, result as isize);
                if IsWindow(hwnd) != 0 && cancelled(hwnd as isize).is_none() {
                    DefSubclassProc(hwnd, msg, w, next as isize);
                }
                // Both slices have already been forwarded. In particular
                // do not ask DefWindowProc to emit the committed text again.
                return 0;
            }
            let active = WATCH.with_borrow(|map| matches!(map.get(&(hwnd as isize)), Some(Watch::Active { .. })));
            let flags = caret_update(l as u32, active);
            if flags != l as u32 {
                return DefSubclassProc(hwnd, msg, w, flags as isize);
            }
        }
        WM_IME_ENDCOMPOSITION => {
            let key = hwnd as isize;
            WATCH.with_borrow_mut(|map| match map.get(&key) {
                Some(Watch::Active { .. }) => {
                    if let Some(Watch::Active { wake, .. }) = map.insert(key, Watch::Ended) {
                        let _ = wake.send(());
                    }
                }
                Some(Watch::Cancelled(_)) => { map.remove(&key); }
                _ => {}
            });
        }
        WM_NCDESTROY => {
            WATCH.with_borrow_mut(|map| map.remove(&(hwnd as isize)));
            RemoveWindowSubclass(hwnd, Some(composition_message), id);
        }
        _ => {}
    }
    DefSubclassProc(hwnd, msg, w, l)
}

#[cfg(windows)]
pub(crate) fn watch_end<T: gpui::EntityInputHandler + 'static>(
    win: &mut Window,
    cx: &mut gpui::Context<T>,
) {
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else { return };
    // A caret-only update also supersedes the previous painted position.
    if WATCH.with_borrow_mut(|map| {
        let Some(Watch::Active { anchor, .. }) = map.get_mut(&hwnd) else { return false };
        *anchor = None;
        true
    }) {
        return;
    }
    // Fallback for an editor hosted in a window not created by the workspace.
    if install(win).is_none() {
        return;
    }
    let (tx, rx) = tokio::sync::oneshot::channel();
    WATCH.with_borrow_mut(|map| map.insert(hwnd, Watch::Active { wake: tx, owner: None, anchor: None }));
    cx.spawn_in(win, async move |view, cx| {
        if rx.await.is_ok() {
            let _ = view.update_in(cx, finish_if_ended);
        }
    })
    .detach();
}

#[cfg(windows)]
pub(crate) fn ended(win: &Window) -> bool {
    crate::app_icon::native::hwnd(win)
        .is_some_and(|hwnd| WATCH.with_borrow(|map| matches!(map.get(&hwnd), Some(Watch::Ended))))
}

#[cfg(windows)]
pub(crate) fn disarm(win: &Window) {
    if let Some(hwnd) = crate::app_icon::native::hwnd(win) {
        // Ordinary WM_CHAR input is independent of a pending native cancel.
        // Only a composition boundary may admit another WM_IME_COMPOSITION.
        if cancelled(hwnd).is_none() {
            WATCH.with_borrow_mut(|map| map.remove(&hwnd));
        }
    }
}

#[cfg(windows)]
pub(crate) fn finish_if_ended<T: gpui::EntityInputHandler + 'static>(
    view: &mut T,
    win: &mut Window,
    cx: &mut gpui::Context<T>,
) {
    if ended(win) {
        disarm(win);
        if view.marked_text_range(win, cx).is_some() {
            view.unmark_text(win, cx);
        }
    }
}

// Cancel the native composition as well when the same window changes
// terminals. A late conversion result must not be sent to the next PTY.
#[cfg(windows)]
pub(crate) fn cancel(win: &Window, cx: &mut App) {
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else { return };
    let token = Uuid::new_v4();
    WATCH.with_borrow_mut(|map| map.insert(hwnd, Watch::Cancelled(token)));
    // ImmNotifyIME can dispatch synchronous messages. Block the old result
    // immediately and defer only the native call, never a new composition.
    win.defer(cx, move |win, _| {
        if cancelled(hwnd) == Some(token) {
            cancel_native(win);
        }
    });
}

#[cfg(windows)]
fn cancel_native(win: &Window) {
    use windows_sys::Win32::UI::Input::Ime::*;
    if !win.is_window_active() {
        return;
    }
    let Some(hwnd) = crate::app_icon::native::hwnd(win) else {
        return;
    };
    unsafe {
        let ctx = ImmGetContext(hwnd as _);
        if ctx.is_null() {
            return;
        }
        if ImmGetCompositionStringW(ctx, GCS_COMPSTR, std::ptr::null_mut(), 0) > 0 {
            ImmNotifyIME(ctx, NI_COMPOSITIONSTR, CPS_CANCEL, 0);
        }
        ImmReleaseContext(hwnd as _, ctx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    #[test]
    fn candidate_anchor_follows_the_last_paint_and_cannot_outlive_the_preedit() {
        let active = || Watch::Active {
            wake: tokio::sync::oneshot::channel().0,
            owner: Some(Owner::Terminal(Uuid::new_v4())),
            anchor: None,
        };
        let first = Bounds::new(point(px(40.), px(20.)), size(px(2.), px(18.)));
        let wrapped = Bounds::new(point(px(8.), px(38.)), size(px(0.), px(18.)));
        let mut watch = active();
        assert!(watch.queue_anchor(first));
        assert!(!watch.queue_anchor(wrapped));
        assert_eq!(watch.take_anchor(), Some(wrapped));
        assert_eq!(watch.take_anchor(), None);
        for next in [Watch::Ended, Watch::Cancelled(Uuid::new_v4()), active()] {
            assert!(watch.queue_anchor(first));
            watch = next;
            assert_eq!(watch.take_anchor(), None);
            if !matches!(watch, Watch::Active { .. }) {
                assert!(!watch.queue_anchor(wrapped));
            }
            watch = active();
        }
    }

    #[cfg(windows)]
    #[test]
    fn caret_only_notifications_refresh_only_the_current_preedit() {
        use windows_sys::Win32::UI::Input::Ime::*;
        assert_eq!(caret_update(GCS_CURSORPOS, true), GCS_COMPSTR | GCS_CURSORPOS);
        assert_eq!(caret_update(GCS_CURSORPOS, false), GCS_CURSORPOS);
        for flags in [0, GCS_COMPSTR, GCS_COMPATTR, GCS_RESULTSTR | GCS_CURSORPOS] {
            assert_eq!(caret_update(flags, true), flags);
        }
    }

    #[cfg(windows)]
    #[test]
    fn combined_ime_update_commits_before_the_next_marked_segment() {
        use windows_sys::Win32::UI::Input::Ime::*;
        let result = GCS_RESULTSTR | GCS_RESULTREADSTR | GCS_RESULTCLAUSE | GCS_RESULTREADCLAUSE;
        let next = GCS_COMPSTR | GCS_COMPATTR | GCS_COMPCLAUSE | GCS_CURSORPOS | GCS_DELTASTART;
        assert_eq!(split_composition(result | next), Some((result, next)));
        assert_eq!(split_composition(GCS_RESULTSTR | GCS_COMPSTR), Some((GCS_RESULTSTR, GCS_COMPSTR)));
        for single in [0, GCS_CURSORPOS, result, next, GCS_RESULTSTR | GCS_CURSORPOS] {
            assert_eq!(split_composition(single), None);
        }
    }

    fn grid(column: usize, row: usize) -> TerminalCanvasMetrics {
        TerminalCanvasMetrics {
            cursor: (column, row),
            origin_x: 240.,
            origin_y: 70.,
            cell_w: 8.,
            line_h: 18.,
            cols: 10,
            rows: 4,
            ..Default::default()
        }
    }
    fn layout(col: usize, row: usize, text: &str) -> Layout {
        Layout::new(grid(col, row), text, 0, 1., |g, _| {
            if g.is_ascii() {
                8.
            } else {
                16.
            }
        })
        .unwrap()
    }
    #[test]
    fn selected_range_and_substring_are_utf16_grapheme_aligned() {
        let text = "a🙂e\u{301}z";
        let mark = Preedit::new(Uuid::nil(), text, Some(2..4)).unwrap();
        assert_eq!(mark.selection, 1..5);
        let mut actual = None;
        assert_eq!(mark.substring(2..4, &mut actual), "🙂e\u{301}");
        assert_eq!(actual, Some(1..5));
        assert_eq!(mark.substring(4..4, &mut actual), "");
        assert_eq!(actual, Some(3..3));
        assert_eq!(mark.substring(3..usize::MAX, &mut actual), "e\u{301}z");
        assert_eq!(actual, Some(3..6));
        assert_eq!(
            Preedit::new(Uuid::nil(), text, None).unwrap().selection,
            6..6
        );
        assert!(Preedit::new(Uuid::nil(), "", None).is_none());
    }
    #[test]
    fn hidden_cursor_uses_pane_origin_and_history_has_no_offscreen_anchor() {
        assert_eq!(
            layout(4, 2, "").first_rect(0..0),
            Bounds::new(point(px(272.), px(106.)), size(px(0.), px(18.)))
        );
        for m in [grid(0, 4), grid(10, 1), TerminalCanvasMetrics::default()] {
            assert!(Layout::new(m, "", 0, 1., |_, _| 8.).is_none());
        }
    }
    #[test]
    fn first_rect_wraps_and_shifts_by_whole_rows_at_bottom() {
        let l = layout(9, 3, "abcdef");
        assert_eq!(l.first_rect(0..6).size.width, px(8.));
        assert_eq!(l.first_rect(0..0).origin, point(px(312.), px(106.)));
        assert_eq!(l.first_rect(1..1).origin, point(px(240.), px(124.)));
        assert_eq!(l.first_rect(6..6).origin, point(px(280.), px(124.)));
        assert_eq!(l.first_rect(1..usize::MAX).size.width, px(40.));
        assert_eq!(
            layout(9, 1, "中文").first_rect(0..0).origin,
            point(px(240.), px(106.))
        );
    }
    #[test]
    fn last_cell_accepts_fractional_advance_but_wraps_whole_wide_clusters() {
        let mut metrics = grid(9, 3);
        metrics.cell_w = 7.;
        let l = Layout::new(metrics, "ab", 0, 1., |_, _| 7.03125).unwrap();
        assert_eq!(l.first_rect(0..1).size.width, px(7.));
        assert_eq!(l.first_rect(0..0).origin, point(px(303.), px(106.)));
        assert_eq!(l.first_rect(1..1).origin, point(px(240.), px(124.)));
        assert_eq!(l.hit(point(px(308.), px(113.))), 0);
        for (text, advance, scale) in [("中", 12., 1.), ("👩‍💻", 14., 2.), ("a", 7.25, 2.)]
        {
            let wide = Layout::new(metrics, text, 0, scale, |_, _| advance).unwrap();
            assert_eq!(wide.first_rect(0..0).origin, point(px(240.), px(124.)));
        }
    }

    #[test]
    fn last_cell_caret_and_hit_are_inside_the_same_physical_edge() {
        for scale in [1., 1.25, 1.5, 2.] {
            let l = Layout::new(grid(9, 3), "a", 1, scale, |_, _| 8.01).unwrap();
            let end = l.first_rect(1..1);
            assert_eq!(end.left(), px(320. - CARET_WIDTH));
            assert_eq!(l.hit(end.origin), 1);
            assert_eq!(l.hit(end.origin - point(px(0.5), px(0.))), 0);
            assert_eq!(l.first_rect(0..1).right(), px(320.));
        }
    }

    #[test]
    fn tall_composition_keeps_selected_row_and_last_empty_line_visible() {
        let text = "中\r\n🙂\n3\n4\n5\n";
        for (start, y) in [(0, 70.), (3, 88.), (8, 124.), (10, 124.), (12, 124.)] {
            let l = Layout::new(grid(0, 3), text, start, 1.5, |g, _| {
                if g.contains('\n') {
                    0.
                } else {
                    12.
                }
            })
            .unwrap();
            let caret = l.first_rect(start..start);
            assert_eq!(caret.top(), px(y));
            assert_eq!(l.hit(caret.origin), start);
        }
    }

    #[test]
    fn caret_and_hit_snap_to_composed_characters() {
        let l = layout(0, 0, "a🙂e\u{301}z");
        assert_eq!(l.first_rect(2..2), l.first_rect(1..1));
        assert_eq!(l.first_rect(4..4), l.first_rect(3..3));
        assert_eq!(l.hit(point(px(256.), px(75.))), 1);
        assert_eq!(l.hit(point(px(270.), px(75.))), 3);
        assert_eq!(l.hit(point(px(310.), px(75.))), 6);
        assert_eq!(l.first_rect(usize::MAX..usize::MAX), l.first_rect(6..6));
    }
}
