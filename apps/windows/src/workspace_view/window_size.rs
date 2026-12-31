//! WorkspaceModel.minimumContentSize, in client points. The visible
//! sidebar occupies one of the horizontal pane insets, even on the right.
use super::*;
use crate::model::TabModel;

pub(super) const BASE: (f32, f32) = (760., 440.);

pub(super) fn content(
    tabs: &[TabModel],
    prefs: &FuguePreferences,
    scale: f32,
    sidebar: Option<f32>,
) -> (f32, f32) {
    let compact = prefs.pane_style == PaneStyle::Compact;
    let outer: f32 = if compact { -1. } else { 8. };
    let horizontal = outer
        + if sidebar.is_some() {
            outer.min(0.)
        } else {
            outer
        };
    let top = if prefs.tab_style.is_sidebar() {
        outer
    } else if compact {
        39.
    } else {
        46.
    };
    let space =
        pane_actions::Space::tiled(Rect::default(), prefs.pane_style.gap_px(), scale, prefs);
    let (width, height) = space.required_size(tabs, 2. * (4. - outer).max(0.));
    (
        width + horizontal + sidebar.unwrap_or(0.),
        height + top + outer,
    )
}

impl FugueWorkspace {
    pub(super) fn workspace_minimum(&self, scale: f32, visible: bool) -> (f32, f32) {
        let sidebar =
            (self.prefs.tab_style.is_sidebar() && visible).then_some(self.prefs.sidebar_width);
        let tabs = self.active_session().map_or(&[][..], |s| s.tabs.as_slice());
        let (w, h) = content(tabs, &self.prefs, scale, sidebar);
        (w.max(BASE.0), h.max(BASE.1))
    }
}

// Apply the requested sidebar width and the pane minimum in one operation.
// Width, minimum and screen coordinates all include the non-client border.
#[cfg(any(windows, test))]
fn sidebar_frame(
    left: bool,
    x: i32,
    width: i32,
    delta: i32,
    min: i32,
    area: (i32, i32),
) -> (i32, i32) {
    let w = (width + delta).max(min).min(area.1 - area.0);
    let x = if left { x + width - w } else { x };
    (x.clamp(area.0, area.1 - w), w)
}

#[cfg(any(windows, test))]
#[derive(Clone, Copy)]
struct SidebarChange {
    side: TabStyle,
    before: bool,
}

#[cfg(any(windows, test))]
impl SidebarChange {
    fn delta(self, prefs: &FuguePreferences, scale: f32) -> Option<(bool, i32)> {
        if self.side != prefs.tab_style
            || !self.side.is_sidebar()
            || prefs.preserve_sidebar_width
            || self.before == prefs.sidebar_visible
        {
            return None;
        }
        let width = (prefs.sidebar_width * scale).round() as i32;
        Some((
            self.side == TabStyle::Left,
            if self.before { -width } else { width },
        ))
    }
}

#[cfg(windows)]
pub(super) mod native {
    use super::*;
    use windows_sys::Win32::{
        Foundation::{HWND, RECT},
        Graphics::Gdi::{
            GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
        },
        UI::{Shell::*, WindowsAndMessaging::*},
    };

    // Only store integers in the HWND. The window procedure cannot borrow
    // a workspace while GPUI is handling synchronous native messages.
    fn packed(size: (f32, f32), scale: f32) -> usize {
        let physical = |n: f32| (n * scale).ceil() as u16 as usize;
        physical(size.0) | physical(size.1) << 16
    }

    struct Limits {
        frame: RECT,
        work: RECT,
        w: i32,
        h: i32,
    }
    unsafe fn limits(hwnd: HWND, data: usize) -> Option<Limits> {
        let mut frame: RECT = std::mem::zeroed();
        let mut client: RECT = std::mem::zeroed();
        let mut monitor: MONITORINFO = std::mem::zeroed();
        monitor.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        if GetWindowRect(hwnd, &mut frame) == 0
            || GetClientRect(hwnd, &mut client) == 0
            || GetMonitorInfoW(
                MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST),
                &mut monitor,
            ) == 0
        {
            return None;
        }
        let work = monitor.rcWork;
        let border_w = (frame.right - frame.left - client.right).max(0);
        let border_h = (frame.bottom - frame.top - client.bottom).max(0);
        let w = ((data & 0xffff) as i32 + border_w).min(work.right - work.left);
        let h = ((data >> 16) as i32 + border_h).min(work.bottom - work.top);
        Some(Limits { frame, work, w, h })
    }

    unsafe extern "system" fn sizing(
        hwnd: HWND,
        msg: u32,
        w: usize,
        l: isize,
        id: usize,
        data: usize,
    ) -> isize {
        if msg == WM_NCDESTROY {
            RemoveWindowSubclass(hwnd, Some(sizing), id);
        }
        // GPUI applies the suggested bounds synchronously. A nested
        // WM_GETMINMAXINFO would otherwise clamp the new client to the
        // old monitor's physical minimum. Use the base limit at the new
        // DPI until sync() measures the pane grid and sidebar again.
        thread_local! {
            static RESCALING: std::cell::Cell<Option<(HWND, usize)>> = const { std::cell::Cell::new(None) };
        }
        if msg == WM_DPICHANGED && w as u16 != 0 {
            let minimum = packed(BASE, (w as u16) as f32 / 96.);
            let previous = RESCALING.replace(Some((hwnd, minimum)));
            let result = DefSubclassProc(hwnd, msg, w, l);
            RESCALING.set(previous);
            return result;
        }
        let result = DefSubclassProc(hwnd, msg, w, l);
        if msg == WM_GETMINMAXINFO && l != 0 && IsIconic(hwnd) == 0 {
            let minimum = RESCALING.get()
                .filter(|(window, _)| *window == hwnd)
                .map_or(data, |(_, minimum)| minimum);
            if let Some(limit) = limits(hwnd, minimum) {
                let info = &mut *(l as *mut MINMAXINFO);
                info.ptMinTrackSize.x = limit.w;
                info.ptMinTrackSize.y = limit.h;
            }
        }
        result
    }

    #[derive(Default)]
    pub(crate) struct State {
        applied: Option<usize>,
        undersized: bool,
        sidebar: Option<SidebarChange>,
        pub(crate) queued: bool,
    }
    impl State {
        pub(crate) fn toggle_sidebar(&mut self, prefs: &FuguePreferences, win: &Window) {
            if !prefs.preserve_sidebar_width && !win.is_maximized() && !win.is_fullscreen() {
                // A second toggle before the native update cancels the first.
                self.sidebar.get_or_insert(SidebarChange {
                    side: prefs.tab_style,
                    before: prefs.sidebar_visible,
                });
            }
        }

        pub(crate) fn sync(
            &mut self,
            min: (f32, f32),
            win: &Window,
            cx: &mut Context<FugueWorkspace>,
        ) {
            let Some(hwnd) = crate::app_icon::native::hwnd(win) else {
                return;
            };
            let data = packed(min, win.scale_factor());
            let changed = self.applied != Some(data);
            if changed && unsafe { SetWindowSubclass(hwnd as _, Some(sizing), 1, data) } != 0 {
                self.applied = Some(data);
            }
            let size = win.viewport_size();
            let short = (size.width < px(min.0) || size.height < px(min.1))
                && !win.is_fullscreen()
                && !win.is_maximized()
                && unsafe { IsIconic(hwnd as _) == 0 };
            let grow = short && (changed || !self.undersized);
            self.undersized = short;
            if self.queued || (!grow && self.sidebar.is_none()) {
                return;
            }
            self.queued = true;
            // The backend dispatches WM_MOVE and WM_SIZE synchronously.
            // Resolve the latest intent in GPUI, then release all borrows
            // before positioning the HWND. This also avoids a second resize
            // when revealing the sidebar raises the workspace minimum.
            cx.spawn_in(win, async move |view, cx| {
                let Ok(Some((data, sidebar))) = view.update_in(cx, |v, w, cx| {
                    let state = &mut v.size_limit;
                    state.queued = false;
                    let change = state.sidebar.take();
                    cx.notify(); // Release the held PTY grid even on a no-op.
                    if w.is_fullscreen()
                        || w.is_maximized()
                        || crate::app_icon::native::hwnd(w) != Some(hwnd)
                    {
                        return None;
                    }
                    let sidebar =
                        change.and_then(|change| change.delta(&v.prefs, w.scale_factor()));
                    Some((state.applied?, sidebar))
                }) else {
                    return;
                };
                unsafe {
                    let hwnd = hwnd as HWND;
                    let mut latest = 0;
                    if IsIconic(hwnd) != 0
                        || GetWindowSubclass(hwnd, Some(sizing), 1, &mut latest) == 0
                        || latest != data
                    {
                        return;
                    }
                    let Some(Limits { frame, work, w, h }) = limits(hwnd, data) else {
                        return;
                    };
                    let width = frame.right - frame.left;
                    let height = frame.bottom - frame.top;
                    let (x, target_width) = if let Some((left, delta)) = sidebar {
                        sidebar_frame(left, frame.left, width, delta, w, (work.left, work.right))
                    } else if width < w {
                        (frame.left.clamp(work.left, work.right - w), w)
                    } else {
                        (frame.left, width)
                    };
                    if width == target_width && frame.left == x && height >= h {
                        return;
                    }
                    let y = if height < h {
                        frame.top.clamp(work.top, work.bottom - h)
                    } else {
                        frame.top
                    };
                    SetWindowPos(
                        hwnd,
                        std::ptr::null_mut(),
                        x,
                        y,
                        target_width,
                        height.max(h),
                        SWP_NOZORDER | SWP_NOACTIVATE,
                    );
                }
            })
            .detach();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::floating::Layer;

    #[test]
    fn sidebar_toggles_anchor_the_opposite_edge_and_include_native_borders() {
        assert_eq!(
            sidebar_frame(true, 300, 800, 220, 776, (0, 1920)),
            (80, 1020)
        );
        assert_eq!(
            sidebar_frame(false, -900, 800, -300, 776, (-1920, 0)),
            (-900, 776)
        );
        assert_eq!(sidebar_frame(true, 50, 800, 220, 776, (0, 1000)), (0, 1000));
        assert_eq!(
            sidebar_frame(true, 120, 816, -264, 776, (0, 1920)),
            (160, 776)
        );
        assert_eq!(
            sidebar_frame(false, 1150, 760, 240, 776, (0, 1920)),
            (920, 1000)
        );
        assert_eq!(
            sidebar_frame(true, -1920, 760, 240, 776, (-1920, 0)),
            (-1920, 1000)
        );
    }

    #[test]
    fn pending_sidebar_resize_uses_latest_scale_and_cancels_reversed_toggles() {
        for side in [TabStyle::Left, TabStyle::Right] {
            let mut p = FuguePreferences {
                tab_style: side,
                sidebar_width: 245.,
                preserve_sidebar_width: false,
                sidebar_visible: true,
                ..Default::default()
            };
            let change = SidebarChange { side, before: true };
            assert_eq!(change.delta(&p, 1.), None);
            p.sidebar_visible = false;
            assert_eq!(change.delta(&p, 1.5), Some((side == TabStyle::Left, -368)));
            p.preserve_sidebar_width = true;
            assert_eq!(change.delta(&p, 1.), None);
            p.preserve_sidebar_width = false;
            p.tab_style = TabStyle::Above;
            assert_eq!(change.delta(&p, 1.), None);
        }
    }

    #[test]
    fn background_layout_includes_headers_sidebar_and_toolbar() {
        let prefs = FuguePreferences {
            tab_style: TabStyle::Left,
            pane_style: PaneStyle::Comfortable,
            show_pane_headers: true,
            ..Default::default()
        };
        let id = Uuid::new_v4();
        let mut tabs = vec![TabModel::single(Uuid::new_v4()), TabModel::single(id)];
        for _ in 0..2 {
            tabs[1].layout = tabs[1]
                .layout
                .split_leaf(id, SplitAxis::Columns, Uuid::new_v4());
        }
        for _ in 0..4 {
            tabs[1].layout = tabs[1]
                .layout
                .split_leaf(id, SplitAxis::Rows, Uuid::new_v4());
        }
        let cell = prefs.terminal_cell(1.).pane_minimum(true);
        let height = 5. * cell.1 + 4. * 8.;
        assert_eq!(
            content(&tabs, &prefs, 1., Some(240.)),
            (1044., height + 16.)
        );
        assert_eq!(content(&tabs, &prefs, 1., None), (812., height + 16.));
        let above = FuguePreferences {
            tab_style: TabStyle::Above,
            show_pane_headers: false,
            ..prefs
        };
        assert_eq!(
            content(&tabs, &above, 1., None),
            (812., height - 5. * 36. + 54.)
        );
    }

    #[test]
    fn minimized_floating_group_keeps_a_header_and_resize_margin() {
        let prefs = FuguePreferences {
            tab_style: TabStyle::Right,
            pane_style: PaneStyle::Compact,
            show_pane_headers: false,
            ..Default::default()
        };
        let mut tab = TabModel::single(Uuid::new_v4());
        let id = Uuid::new_v4();
        tab.floating.push(Layer {
            id: "floating".into(),
            unit: Rect::default(),
            layout: PaneLayout::Leaf(id).split_leaf(id, SplitAxis::Columns, Uuid::new_v4()),
            minimized: true,
            anchors: vec![],
        });
        for scale in [1., 1.25, 1.5, 2.] {
            let (w, h) = prefs.terminal_cell(scale).pane_minimum(true);
            assert_eq!(
                content(std::slice::from_ref(&tab), &prefs, scale, Some(240.)),
                (2. * w + 248., h + 8.)
            );
        }
    }
}
