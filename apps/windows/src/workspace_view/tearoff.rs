//! TabPresentationPlacement uses the lifted card's centre and top edge.
//! Native screen coordinates stay signed and physical across DPI boundaries.
use super::*;

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
thread_local! {
    pub(super) static REVEAL_SAMPLE: std::cell::Cell<Option<f32>> = const {std::cell::Cell::new(None)};
}

// TabTearoffCard observes the focused pane. Another split can drive the
// strip's status while the lifted pane itself is idle.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Caption {
    pub title: String,
    pub detail: String,
    pub working: bool,
    pub reveal_detail: bool,
}

fn working(pane: &TerminalPane, prefs: &crate::notifications::Notifications) -> bool {
    if pane.exit.finished() || !prefs.shows(Phase::Working, Channel::Tabs) {
        return false;
    }
    let raw = pane.reports.lock().unwrap();
    if let Some(activity) = pane.activity.lock().unwrap().as_ref() {
        if pane.local_status.is_none() || raw.is_none() {
            return activity.phase == Phase::Working;
        }
    }
    raw.as_ref().is_some_and(|reports| reports.values().any(|r| r.state == 1))
}

// Keep the existing preview surface under the opening document. The source
// may have already transferred its last reference to the moved terminal.
pub(super) struct Retiring {
    pub preview: gpui::Entity<TabDrag>,
    pub origin: gpui::Point<Pixels>,
    pub alpha: f32,
    pub caption: Caption,
    pub icons: Vec<tab_icons::Icon>,
    pub slot: interface_ui::BadgeSlot,
    pub started: std::time::Instant,
}

fn preview_opacity(elapsed: f32) -> f32 {
    (1. - (elapsed / 0.2).clamp(0., 1.)).powi(3)
}

impl Retiring {
    pub fn overlay(&self) -> gpui::Div {
        div()
            .absolute()
            .top_0()
            .left_0()
            .opacity(self.alpha)
            .child(self.preview.clone())
    }
}

impl FugueWorkspace {
    pub(super) fn lift_caption(&self, session: &SessionModel, tab: &crate::model::TabModel) -> Caption {
        let (title, detail) = self.tab_caption(session, tab, false, true);
        let working = session.panes.get(&tab.focused_pane)
            .is_some_and(|pane| working(pane, &self.prefs.notifications));
        let reveal_detail = if self.prefs.tab_style.is_sidebar() {
            tab.label.is_some()
        } else {
            tab.pane_ids().len() > 1
        };
        Caption { title, detail, working, reveal_detail }
    }

    #[cfg(windows)]
    pub(super) fn retire_preview(
        &mut self,
        placement: &mut Placement,
        w: &Window,
        origin: gpui::Point<Pixels>,
        correction: gpui::Point<Pixels>,
        cx: &Context<Self>,
    ) {
        if !placement.animated {
            return;
        }
        let Some(preview) = self.tab_drag.preview.clone() else {
            return;
        };
        let Some(source) = w.window_handle().downcast::<Self>() else {
            return;
        };
        let drag = preview.read(cx);
        let Some(s) = self.sessions.iter().find(|s| s.id == drag.session) else {
            return;
        };
        let Some(tab) = s.tabs.iter().find(|t| t.id == drag.tab) else {
            return;
        };
        let sidebar = self.prefs.tab_style.is_sidebar();
        let slot = self.badge_slot(Some(tab), sidebar);
        let icons = tab_icons::tab_icons(tab, s, slot.count);
        let caption = self.lift_caption(s, tab);
        let origin = origin + correction * (1. - drag.progress());
        placement.source = Some((source, preview.entity_id()));
        self.retiring_tab = Some(Retiring {
            preview,
            origin,
            alpha: 1.,
            caption,
            icons,
            slot,
            started: std::time::Instant::now(),
        });
    }
}

// Only a tab presentation gets WorkspaceWindow.revealTabPresentation.
// A normal New Window or an unplaced mirror keeps its native opening.
#[derive(Clone, Copy, Debug)]
pub(super) enum Opening {
    Standard,
    Fade,
    Lift(Placement),
}

impl Opening {
    pub(super) fn for_tab(placement: Option<Placement>, motion: Motion, reduced: bool) -> Self {
        match placement {
            Some(p) => Self::Lift(p),
            None if motion != Motion::Off && !reduced => Self::Fade,
            None => Self::Standard,
        }
    }

    pub(super) fn placement(self) -> Option<Placement> {
        match self {
            Self::Lift(p) => Some(p),
            _ => None,
        }
    }

    pub(super) fn cancel(self, view: &mut FugueWorkspace) {
        let Some((_, token)) = self.placement().and_then(|p| p.source) else { return };
        if view.retiring_tab.as_ref().is_some_and(|c| c.preview.entity_id() == token) {
            view.retiring_tab = None;
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Placement {
    center: (i32, i32),
    scale: f32,
    width: f32,
    height: f32,
    card_height: f32,
    animated: bool,
    source: Option<(gpui::WindowHandle<FugueWorkspace>, gpui::EntityId)>,
}

impl Placement {
    pub fn at(
        view: &FugueWorkspace,
        w: &Window,
        center: gpui::Point<Pixels>,
        card_height: f32,
    ) -> Option<Self> {
        let scale = w.scale_factor();
        let size = w.viewport_size();
        let (x, y) = (f32::from(center.x), f32::from(center.y));
        #[cfg(windows)]
        let (center, scale) = native::screen_point(crate::app_icon::native::hwnd(w)?, x, y, scale)?;
        #[cfg(not(windows))]
        let center = (
            ((x + f32::from(w.bounds().origin.x)) * scale).round() as i32,
            ((y + f32::from(w.bounds().origin.y)) * scale).round() as i32,
        );
        let (min_w, min_h) = view.workspace_minimum(scale, view.prefs.sidebar_visible);
        Some(Self {
            center,
            scale,
            width: f32::from(size.width).max(min_w),
            height: f32::from(size.height).max(min_h),
            card_height,
            source: None,
            animated: view.prefs.motion != Motion::Off && !crate::config::reduce_motion(),
        })
    }

    fn frame(self) -> (i32, i32, i32, i32) {
        let width = (self.width * self.scale).round() as i32;
        let height = (self.height * self.scale).round() as i32;
        (
            self.center.0 - width / 2,
            self.center.1 - (self.card_height * self.scale * 0.5).round() as i32,
            width,
            height,
        )
    }

    pub fn bounds(self) -> gpui::Bounds<Pixels> {
        let (x, y, _, _) = self.frame();
        gpui::Bounds::new(
            gpui::point(px(x as f32 / self.scale), px(y as f32 / self.scale)),
            gpui::size(px(self.width), px(self.height)),
        )
    }
}

pub(super) const REVEAL_DURATION: f32 = 0.28;

pub(super) fn reveal_progress(seconds: f32) -> f32 {
    let remaining = 1. - (seconds / REVEAL_DURATION).clamp(0., 1.);
    1. - 0.999 * remaining.powi(3)
}

#[cfg(any(windows, test))]
fn opacity(seconds: f32) -> u8 {
    // WindowServer starts at 0.001. Windows needs at least one alpha step.
    ((255. * reveal_progress(seconds)).round() as u8).max(1)
}

#[cfg(windows)]
pub(super) mod native {
    use super::*;
    use gpui::{App, WindowHandle};
    use std::time::{Duration, Instant};
    use windows_sys::Win32::{
        Foundation::{POINT, RECT},
        Graphics::Gdi::{ClientToScreen, MonitorFromPoint, MONITOR_DEFAULTTONEAREST},
        UI::{
            HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI},
            WindowsAndMessaging::*,
        },
    };

    pub(in crate::workspace_view) fn screen_point(
        hwnd: isize,
        x: f32,
        y: f32,
        scale: f32,
    ) -> Option<((i32, i32), f32)> {
        let mut p = POINT {
            x: (x * scale).round() as i32,
            y: (y * scale).round() as i32,
        };
        unsafe {
            if ClientToScreen(hwnd as _, &mut p) == 0 {
                return None;
            }
            let monitor = MonitorFromPoint(p, MONITOR_DEFAULTTONEAREST);
            let (mut dx, mut dy) = (0, 0);
            let dest =
                if GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &mut dx, &mut dy) == 0 && dx != 0 {
                    dx as f32 / 96.
                } else {
                    scale
                };
            Some(((p.x, p.y), dest))
        }
    }

    // GPUI's first placement may have been clamped to the primary display.
    // Apply the requested client bounds once, including the invisible resize
    // border. Windows remains free to move and snap the window afterwards.
    unsafe fn position(handle: isize, placement: Placement) {
        let hwnd = handle as _;
        let mut frame: RECT = std::mem::zeroed();
        let mut client: RECT = std::mem::zeroed();
        let mut start = POINT { x: 0, y: 0 };
        if GetWindowRect(hwnd, &mut frame) == 0
            || GetClientRect(hwnd, &mut client) == 0
            || ClientToScreen(hwnd, &mut start) == 0
        {
            return;
        }
        let (x, y, w, h) = placement.frame();
        if x == start.x && y == start.y && w == client.right && h == client.bottom {
            return;
        }
        SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            x + frame.left - start.x,
            y + frame.top - start.y,
            w + frame.right - frame.left - client.right,
            h + frame.bottom - frame.top - client.bottom,
            SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
        );
    }

    unsafe fn restore(handle: isize) {
        let hwnd = handle as _;
        SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
        let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style & !(WS_EX_LAYERED as isize));
    }

    unsafe fn begin(handle: isize) -> bool {
        let hwnd = handle as _;
        let style = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        // Do not take ownership of an existing opacity or colour key.
        if style & WS_EX_LAYERED as isize != 0 {
            return false;
        }
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, style | WS_EX_LAYERED as isize);
        if SetLayeredWindowAttributes(hwnd, 0, opacity(0.), LWA_ALPHA) == 0 {
            restore(handle);
            return false;
        }
        true
    }

    // Only the matching release may dismiss an overlay. A second drag can
    // reuse the same window and tab before the first animation completes.
    fn retire(placement: &mut Option<Placement>, elapsed: f32, cx: &mut gpui::AsyncApp) {
        let Some(placement) = placement.as_mut() else { return };
        let Some((source, token)) = placement.source else {
            return;
        };
        let active = unsafe {
            let mut pid = 0;
            GetWindowThreadProcessId(GetForegroundWindow(), &mut pid);
            pid == std::process::id()
        };
        let alpha = if active { preview_opacity(elapsed) } else { 0. };
        let keep = source
            .update(cx, |v, _, cx| {
                let Some(card) = v
                    .retiring_tab
                    .as_mut()
                    .filter(|c| c.preview.entity_id() == token)
                else {
                    return false;
                };
                if alpha <= 0. {
                    v.retiring_tab = None;
                } else {
                    card.alpha = alpha;
                }
                cx.notify();
                alpha > 0.
            })
            .unwrap_or(false);
        if !keep {
            placement.source = None;
        }
    }

    // Handle validity is checked on the foreground thread after every await.
    // Positioning and style changes can send synchronous native messages, so
    // perform both outside of GPUI's workspace and window borrows.
    pub(in crate::workspace_view) fn reveal(
        window: WindowHandle<FugueWorkspace>,
        mut placement: Option<Placement>,
        cx: &mut App,
    ) {
        cx.spawn(async move |cx| {
            let Ok(Some(hwnd)) = window.update(cx, |_, w, _| crate::app_icon::native::hwnd(w))
            else {
                retire(&mut placement, 0.2, cx);
                let _ = window.update(cx, |_, w, _| w.activate_window());
                return;
            };
            // With motion disabled the first visible frame must already
            // occupy the released card's location, even across monitors.
            if let Some(p) = placement {
                unsafe { position(hwnd, p) };
            }
            let animated = placement.is_none_or(|p| p.animated);
            let fade = animated && unsafe { begin(hwnd) };
            if window.update(cx, |v, w, cx| {
                if animated && !fade {
                    // Leave existing native transparency untouched. Only
                    // this fallback animates the content instead of the HWND.
                    v.content_reveal_started = Some(Instant::now());
                    cx.notify();
                }
                w.activate_window();
            }).is_err() {
                retire(&mut placement, 0.2, cx);
                return;
            }
            let mut last = None;
            let mut elapsed = 0.;
            let started = Instant::now();
            loop {
                cx.background_executor()
                    .timer(Duration::from_millis(if last.is_none() { 1 } else { 16 }))
                    .await;
                if window
                    .update(cx, |_, w, _| crate::app_icon::native::hwnd(w))
                    .ok()
                    .flatten()
                    != Some(hwnd)
                {
                    retire(&mut placement, 0.2, cx);
                    return;
                }
                if unsafe { IsWindowVisible(hwnd as _) == 0 } {
                    if last.is_none() && started.elapsed() < Duration::from_secs(1) {
                        continue;
                    }
                    break;
                }
                let now = Instant::now();
                if let Some(tick) = last {
                    elapsed += now.duration_since(tick).as_secs_f32().min(0.05);
                } else {
                    // Activation and WM_DPICHANGED can adjust the invisible
                    // resize border. Reconcile once after first ordering.
                    if let Some(p) = placement {
                        unsafe { position(hwnd, p) };
                    }
                    if !fade {
                        retire(&mut placement, 0.2, cx);
                        return;
                    }
                }
                last = Some(now);
                #[cfg(all(debug_assertions, feature = "visual-tests"))]
                if let Some(sample) = REVEAL_SAMPLE.get() {
                    elapsed = sample;
                }
                retire(&mut placement, elapsed, cx);
                if unsafe { SetLayeredWindowAttributes(hwnd as _, 0, opacity(elapsed), LWA_ALPHA) }
                    == 0
                    || elapsed >= REVEAL_DURATION
                {
                    break;
                }
            }
            retire(&mut placement, 0.2, cx);
            if fade {
                unsafe {
                    restore(hwnd);
                }
                let _ = window.update(cx, |_, _, cx| cx.notify());
            }
        })
        .detach();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn lift_dots_respect_tab_visibility_and_authoritative_idle_reports() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut prefs = crate::notifications::Notifications::default();
        let mut busy = BlockActivity::idle(0);
        busy.phase = Phase::Working;
        *pane.activity.lock().unwrap() = Some(busy);
        assert!(working(&pane, &prefs));
        prefs.toggle(None, Some(Channel::Tabs));
        assert!(!working(&pane, &prefs));
        prefs.toggle(None, Some(Channel::Tabs));
        *pane.activity.lock().unwrap() = Some(BlockActivity::idle(1));
        assert!(!working(&pane, &prefs));
    }

    #[test]
    fn menu_moves_use_the_document_fade_only_when_motion_is_enabled() {
        for motion in [Motion::Snappy, Motion::Natural, Motion::Off] {
            for reduced in [false, true] {
                let opening = Opening::for_tab(None, motion, reduced);
                assert_eq!(matches!(opening, Opening::Fade), motion != Motion::Off && !reduced);
                assert!(opening.placement().is_none());
            }
        }
    }

    #[test]
    fn retiring_card_fades_below_the_destination_for_two_hundred_ms() {
        assert_eq!(preview_opacity(0.), 1.);
        assert_eq!(preview_opacity(0.05), 0.421875);
        assert_eq!(preview_opacity(0.10), 0.125);
        assert_eq!(preview_opacity(0.20), 0.);
        assert_eq!(preview_opacity(1.), 0.);
        assert!(opacity(0.20) < 255);
    }

    #[test]
    fn preserve_top_edge_and_center_without_work_area_clamping() {
        let p = Placement {
            center: (-84, 90),
            scale: 1.,
            width: 1280.,
            height: 800.,
            card_height: 228.,
            animated: true,
            source: None,
        };
        assert_eq!(p.frame(), (-724, -24, 1280, 800));
        let still = Placement { animated: false, ..p };
        let opening = Opening::for_tab(Some(still), Motion::Off, true);
        assert_eq!(opening.placement().unwrap().frame(), p.frame());
        assert!(!opening.placement().unwrap().animated);
        let p = Placement {
            scale: 1.5,
            card_height: 238.,
            ..p
        };
        assert_eq!(p.frame(), (-1044, -89, 1920, 1200));
        let p = Placement {
            scale: 1.25,
            width: 1068.,
            height: 440.,
            ..p
        };
        assert_eq!(p.frame(), (-751, -59, 1335, 550));
    }

    #[test]
    fn reveal_uses_280_ms_cubic_ease_out_and_never_becomes_click_through() {
        assert_eq!(opacity(0.), 1);
        assert_eq!(opacity(0.07), 148);
        assert_eq!(opacity(0.14), 223);
        assert_eq!(opacity(0.28), 255);
        assert_eq!(opacity(1.), 255);
        for step in 0..280 {
            let time = step as f32 / 1000.;
            assert!(opacity(time) <= opacity(time + 0.001));
        }
    }
}
