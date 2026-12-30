//! Window management from the green titlebar button. Coordinates passed to
//! User32 are physical pixels. The menu itself uses logical points.
use super::*;
use crate::{config::Motion, language::Language};
use gpui::{App, KeyDownEvent, Pixels};
use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    time::{Duration, Instant},
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Placement {
    Left,
    Right,
    Top,
    Bottom,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
    Fill,
    Center,
    Previous,
    Fullscreen,
}
use Placement::*;
const GRID: [Placement; 8] = [
    Left,
    Right,
    Top,
    Bottom,
    TopLeft,
    TopRight,
    BottomLeft,
    BottomRight,
];
const ROWS: [Placement; 4] = [Fill, Center, Previous, Fullscreen];

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct Frame {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
}

impl Placement {
    fn label(self) -> &'static str {
        match self {
            Left => "Left",
            Right => "Right",
            Top => "Top",
            Bottom => "Bottom",
            TopLeft => "Top Left",
            TopRight => "Top Right",
            BottomLeft => "Bottom Left",
            BottomRight => "Bottom Right",
            Fill => "Fill",
            Center => "Center",
            Previous => "Return to Previous Size",
            Fullscreen => "Enter Full Screen",
        }
    }
    fn diagram(self, screen: Frame) -> Frame {
        // Centering and edge alignment happen in fit, just as they do
        // when placing the actual window in its monitor's work area.
        let current = Frame { w: 12, h: 10, ..screen };
        self.target(screen, current).fit(self, screen, (0., 0.), 1.)
    }

    fn target(self, work: Frame, current: Frame) -> Frame {
        let mut r = work;
        match self {
            Center => {
                r.w = current.w.min(work.w);
                r.h = current.h.min(work.h);
            }
            Left | TopLeft | BottomLeft => r.w = work.w / 2,
            Right | TopRight | BottomRight => {
                r.x += work.w / 2;
                r.w -= work.w / 2;
            }
            _ => {}
        }
        match self {
            Top | TopLeft | TopRight => r.h = work.h / 2,
            Bottom | BottomLeft | BottomRight => {
                r.y += work.h / 2;
                r.h -= work.h / 2;
            }
            _ => {}
        }
        r
    }
}

#[derive(Clone, Copy)]
struct Saved {
    // Geometry of the visible client, excluding invisible resize borders.
    original: Frame,
    work: Frame,
    scale: f32,
    maximized: bool,
    placed: Frame,
}

#[derive(Default)]
struct State {
    serial: usize,
    open: Option<Instant>,
    opening_from: f32,
    closing: Option<(Instant, f32, Option<Placement>)>,
    #[cfg(all(windows, feature = "visual-tests"))]
    fixture_close_at: Option<Duration>,
    pressed: Option<Placement>,
    capture: Option<Rc<Cell<bool>>>,
    selected: Option<Placement>,
    keyboard_at: Option<gpui::Point<Pixels>>,
    grid_column: usize,
    over_menu: bool,
    dwell_interrupted: bool,
    #[cfg(windows)]
    dwell_live: Option<Rc<Cell<bool>>>,
    held: bool,
    // None outside the button, Some(true) over the Option/Alt zoom action.
    green_alt: Option<bool>,
    saved: Option<Saved>,
    minimum: (f32, f32),
    lights: (f32, f32),
}
impl State {
    // Native cancel messages invalidate these tokens synchronously, before
    // the next key, pointer event or repaint can reach the menu.
    fn cancelled(&self) -> bool {
        #[cfg(windows)]
        if self.dwell_live.as_ref().is_some_and(|live| !live.get()) {
            return true;
        }
        self.capture.as_ref().is_some_and(|live| !live.get())
    }

    fn showing(&self) -> bool {
        self.open.is_some() && !self.cancelled()
    }

    fn progress(&self, now: Instant) -> f32 {
        if let Some(start) = self.open {
            let t = (now.saturating_duration_since(start).as_secs_f32() / 0.14).min(1.);
            return 1. - (1. - self.opening_from) * (1. - t).powi(3);
        }
        let Some((start, from, _)) = self.closing else {
            return 0.;
        };
        let elapsed = now.saturating_duration_since(start);
        #[cfg(all(windows, feature = "visual-tests"))]
        let elapsed = self.fixture_close_at.unwrap_or(elapsed);
        from * (1. - (elapsed.as_secs_f32() / 0.10).min(1.)).powi(2)
    }

    fn reveal(&mut self, now: Instant) {
        self.serial = self.serial.wrapping_add(1);
        if self.open.is_none() {
            self.opening_from = self.progress(now);
            self.closing = None;
            self.open = Some(now);
        }
    }

    fn fade(&mut self, now: Instant) {
        // Mouse leave, a key and an outside press can arrive in one frame.
        // Drop input immediately, but let the first exit finish its animation.
        let last = self.open.map(|_| (now, self.progress(now), self.selected)).or(self.closing);
        self.dismiss();
        self.closing = last;
    }

    fn take_item(&mut self, item: Placement) -> bool {
        let down = self.pressed.take();
        if self.cancelled() {
            self.held = false;
            return false;
        }
        let held = std::mem::take(&mut self.held);
        self.open.is_some() && (held || down == Some(item))
    }

    fn interrupt_dwell(&mut self) {
        // Keep the current hit until the pointer exits. A synthetic move on
        // repaint or the Alt key-up from a shortcut must not start a new timer.
        if self.green_alt.is_some() && !self.dwell_interrupted {
            self.serial = self.serial.wrapping_add(1);
            self.dwell_interrupted = true;
        }
    }

    fn interrupt_pending_hover(&mut self) {
        // A new press ends passive hovering. A tracked primary hold and an
        // open menu already have their own press and dismissal handlers.
        if !self.held && self.open.is_none() {
            self.interrupt_dwell();
        }
    }

    fn interrupt_for_input(&mut self) -> bool {
        self.interrupt_dwell();
        if self.open.is_some() {
            self.fade(Instant::now());
            return true;
        }
        // A long press can be interrupted before the menu is visible.
        // Do not restart a fade when successive IME updates arrive.
        if self.held || self.pressed.is_some() || self.capture.is_some() {
            self.dismiss();
            return true;
        }
        false
    }

    fn point_at(&mut self, item: Option<Placement>, position: gpui::Point<Pixels>) -> bool {
        if !self.showing() || self.keyboard_at == Some(position) {
            return false;
        }
        self.keyboard_at = None;
        // A direct press can only finish on its source. A press dragged
        // from green can finish on any enabled item in the menu.
        let item = item.filter(|p| self.pressed.is_none_or(|source| source == *p));
        let changed = self.selected != item;
        self.selected = item;
        changed
    }

    // The eight layout icons form two rows of four. Preserve the column
    // across the full-width actions so reversing direction retraces the path.
    fn navigate(&mut self, key: &gpui::Keystroke, items: &[Placement]) {
        let at = items.iter().position(|p| Some(*p) == self.selected);
        let n = items.len();
        let columns = GRID.len() / 2;
        if let Some(index) = at.filter(|&i| i < GRID.len()) {
            self.grid_column = index % columns;
        }
        let previous = || at.unwrap_or(0).checked_sub(1).unwrap_or(n - 1);
        let next = match (key.key.as_str(), at) {
            ("home", _) => 0,
            ("end", _) => n - 1,
            ("up", Some(i)) if i < columns => n - 1,
            ("up", Some(i)) if i < GRID.len() => i - columns,
            ("up", Some(i)) if i == GRID.len() => columns + self.grid_column,
            ("down", Some(i)) if i < columns => i + columns,
            ("down", Some(i)) if i < GRID.len() => GRID.len(),
            ("down", Some(i)) if i == n - 1 => self.grid_column,
            ("up" | "left", _) => previous(),
            ("tab", _) if key.modifiers.shift => previous(),
            _ => at.map_or(0, |i| (i + 1) % n),
        };
        self.selected = Some(items[next]);
    }

    fn track_green(&mut self, next: Option<bool>) -> Option<bool> {
        if next.is_none() {
            self.dwell_interrupted = false;
        }
        if self.green_alt == next {
            return None;
        }
        self.green_alt = next;
        // Keep an open menu during a drag from the button to a menu item.
        if self.held && self.open.is_some() && next.is_none() {
            return None;
        }
        if self.dwell_interrupted && next == Some(false) {
            return None;
        }
        Some(next == Some(false))
    }
    // A move from the menu straight back to green reaches the button in
    // capture and the menu in bubble. Don't override the button's timer.
    fn menu_hover(&mut self, over: bool) -> bool {
        if self.over_menu == over {
            return false;
        }
        self.over_menu = over;
        self.green_alt.is_none() && !self.held && self.pressed.is_none()
    }

    // A captured up can arrive at a new position without a preceding move.
    // Cancel a direct item press only. A drag from green has its own release
    // path, and a keyboard selection may already have taken over.
    fn release_item_outside(&mut self) -> bool {
        if self.pressed.take().is_none() {
            return false;
        }
        self.over_menu = false;
        self.selected = None;
        true
    }

    fn release_outside(&mut self) -> bool {
        if !self.held {
            return false;
        }
        self.held = false;
        // There may be no preceding move, e.g. after a captured release.
        self.green_alt = None;
        self.dwell_interrupted = false;
        true
    }

    fn pointer_left_window(&mut self) {
        self.over_menu = false;
        self.dwell_interrupted = false;
        let over_green = self.green_alt.take().is_some();
        if self.held {
            // A captured drag may return to the button or a menu item.
            if over_green {
                self.serial = self.serial.wrapping_add(1);
            }
        } else if over_green || self.open.is_some() {
            self.fade(Instant::now());
        }
    }
    fn dismiss(&mut self) {
        #[cfg(windows)]
        { self.dwell_live = None; }
        self.serial = self.serial.wrapping_add(1);
        self.open = None;
        self.closing = None;
        self.pressed = None;
        self.capture = None;
        self.selected = None;
        self.keyboard_at = None;
        self.grid_column = 0;
        self.held = false;
        self.over_menu = false;
    }
}

// A hover menu has no shortcut namespace of its own. Ctrl+Tab switches
// terminal tabs, Ctrl+Enter splits a pane, and Alt+Left goes back in Settings.
fn menu_key(key: &gpui::Keystroke) -> bool {
    let m = key.modifiers;
    if m.control || m.platform || m.function || m.alt {
        return false;
    }
    key.key == "tab" || (!m.shift && matches!(key.key.as_str(),
        "escape" | "enter" | "space" | "left" | "right" | "up" | "down" | "home" | "end"))
}

#[derive(Default, Clone)]
pub(crate) struct Menu(Rc<RefCell<State>>);

impl Menu {
    #[cfg(any(windows, test))]
    pub(super) fn begin_capture(&self) -> Rc<Cell<bool>> {
        let live = Rc::new(Cell::new(true));
        self.0.borrow_mut().capture = Some(live.clone());
        live
    }

    pub(crate) fn dismiss(&self) {
        self.0.borrow_mut().dismiss();
    }
    fn fade(&self, w: &mut Window) {
        self.0.borrow_mut().fade(Instant::now());
        w.refresh();
    }
    pub(super) fn pointer_left_window(&self) {
        self.0.borrow_mut().pointer_left_window();
    }
    pub(crate) fn reset(&self) {
        self.dismiss();
        let mut state = self.0.borrow_mut();
        state.green_alt = None;
        state.dwell_interrupted = false;
    }
    pub(super) fn interrupt_for_input(&self) -> bool {
        self.0.borrow_mut().interrupt_for_input()
    }
    fn track_green(&self, next: Option<bool>, w: &mut Window, cx: &mut App) {
        let change = self.0.borrow_mut().track_green(next);
        if let Some(open) = change {
            if next == Some(true) {
                // The plus glyph must perform Zoom even if a hover timer was pending.
                self.fade(w);
            } else {
                self.later(open, w, cx);
            }
        }
    }
    pub(crate) fn modifiers(&self, alt: bool, w: &mut Window, cx: &mut App) {
        if self.0.borrow().green_alt.is_some() {
            self.track_green(Some(alt), w, cx);
        }
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(crate) fn fixture_split_controls(&self) -> Box<dyn FnOnce()> {
        // Put the work area's left edge between the red and green buttons
        // in the saved geometry. No real monitor settings are changed.
        let saved = self.0.borrow().saved.unwrap();
        let mut clipped = saved;
        clipped.original.x = saved.work.x - (40. * saved.scale).round() as i32;
        clipped.original.y = saved.work.y;
        self.0.borrow_mut().saved = Some(clipped);
        let menu = self.clone();
        Box::new(move || assert!(menu.0.borrow_mut().saved.replace(saved).is_none()))
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(crate) fn fixture_close_at(&self, time: Option<Duration>) {
        self.0.borrow_mut().fixture_close_at = time;
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(crate) fn highlighted(&self) -> bool {
        self.0.borrow().selected.is_some()
    }

    pub(crate) fn showing(&self) -> bool {
        self.0.borrow().showing()
    }
    fn reveal(&self, w: &mut Window) {
        if !w.is_window_active() || w.is_fullscreen() {
            return;
        }
        self.0.borrow_mut().reveal(Instant::now());
        w.refresh();
    }
    #[cfg(windows)]
    fn watch_green(&self, w: &Window, cx: &mut App) {
        // GREEN is shared by the UI thread. Inactive windows may still
        // receive pointer traffic, but must not replace the active watcher.
        if !w.is_window_active() || w.is_fullscreen() {
            return;
        }
        if self.0.borrow().dwell_live.as_ref().is_some_and(|live| live.get()) {
            return;
        }
        let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
        let live = Rc::new(Cell::new(true));
        let cancelled = super::light_capture::watch_green(hwnd, &live);
        self.0.borrow_mut().dwell_live = Some(live);
        let handle = w.window_handle();
        let weak = Rc::downgrade(&self.0);
        cx.spawn(async move |cx| {
            if cancelled.await.is_ok() {
                let _ = handle.update(cx, |_, w, _| {
                    if let Some(state) = weak.upgrade() {
                        let menu = Menu(state);
                        if menu.dwell_cancelled() {
                            menu.reset();
                            w.refresh();
                        }
                    }
                });
            }
        }).detach();
    }

    #[cfg(windows)]
    fn dwell_cancelled(&self) -> bool {
        self.0.borrow().dwell_live.as_ref().is_some_and(|live| !live.get())
    }

    // A short grace period bridges the gap between the button and popover.
    // A new hover, press or deactivation invalidates the old timer.
    fn later(&self, open: bool, w: &mut Window, cx: &mut App) {
        let serial = {
            let mut s = self.0.borrow_mut();
            s.serial = s.serial.wrapping_add(1);
            if open == s.open.is_some() || (!open && (s.over_menu || s.held || s.pressed.is_some())) {
                return;
            }
            s.serial
        };
        #[cfg(windows)]
        if open {
            self.watch_green(w, cx);
        }
        let menu = self.clone();
        let handle = w.window_handle();
        cx.spawn(async move |cx| {
            cx.background_executor()
                .timer(Duration::from_millis(if open { 480 } else { 240 }))
                .await;
            if menu.0.borrow().cancelled() {
                return;
            }
            if menu.0.borrow().serial != serial {
                return;
            }
            let _ = handle.update(cx, |_, w, _| {
                if open {
                    if (!cfg!(windows) || w.is_window_hovered())
                        && menu.0.borrow().green_alt == Some(false)
                        && !w.modifiers().alt
                    {
                        menu.reveal(w);
                    }
                } else {
                    menu.fade(w);
                }
            });
        })
        .detach();
    }
    pub(super) fn green(&self, button: gpui::Stateful<gpui::Div>) -> gpui::Stateful<gpui::Div> {
        let hover = self.clone();
        let context = self.clone();
        let hold = self.clone();
        let cancel = self.clone();
        button
            // Div's on_hover reports false during every mouse-down. Track the
            // actual hitbox so moving within the button preserves a long press.
            .child(
                gpui::canvas(
                    |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
                    move |_, hit, w, cx| {
                        let over = move |w: &Window, cx: &App| {
                            w.is_window_active()
                                && !w.is_fullscreen()
                                && (!cfg!(windows) || w.is_window_hovered())
                                && hit.is_hovered(w)
                                && !cx.has_active_drag()
                        };
                        // Switching pane style or presenting an overlay can
                        // remove the hit under a stationary pointer. Invalidate
                        // a pending dwell, but only re-arm on an actual move.
                        if !over(w, cx) {
                            hover.track_green(None, w, cx);
                        }
                        // A middle or side click can arrive without any move.
                        // Cancel before bubble, where a click on green can
                        // explicitly start a long press or open the menu.
                        let press = hover.clone();
                        w.on_mouse_event(move |_: &gpui::MouseDownEvent, phase, _, _| {
                            if phase.capture() {
                                press.0.borrow_mut().interrupt_pending_hover();
                            }
                        });
                        w.on_mouse_event(move |e: &gpui::MouseMoveEvent, phase, w, cx| {
                            if phase == gpui::DispatchPhase::Capture {
                                let inside = over(w, cx)
                                    && (e.pressed_button.is_none() || hover.0.borrow().held);
                                hover.track_green(inside.then_some(e.modifiers.alt), w, cx);
                            }
                        });
                    },
                )
                .absolute()
                .top_0()
                .left_0()
                .size_full(),
            )
            .on_mouse_down(MouseButton::Right, move |_, w, cx| {
                #[cfg(windows)]
                context.watch_green(w, cx);
                context.reveal(w);
                cx.stop_propagation();
            })
            .on_mouse_down(MouseButton::Left, move |e, w, cx| {
                if w.is_window_active() && !w.is_fullscreen() {
                    hold.track_green(Some(e.modifiers.alt), w, cx);
                    {
                        let mut state = hold.0.borrow_mut();
                        state.pressed = None;
                        state.dwell_interrupted = false;
                        state.held = true;
                    }
                    hold.later(!e.modifiers.alt, w, cx);
                }
            })
            .on_mouse_up_out(MouseButton::Left, move |_, w, cx| {
                if cancel.0.borrow().held {
                    // This runs in capture. Let the item receive a drag-release
                    // before clearing the green button's tracking state.
                    let menu = cancel.clone();
                    w.defer(cx, move |w, cx| {
                        let released = menu.0.borrow_mut().release_outside();
                        if released {
                            menu.later(false, w, cx);
                        }
                    });
                }
            })
    }
    pub(super) fn release_green(&self, event: &gpui::MouseUpEvent, w: &mut Window) {
        if self.0.borrow().cancelled() {
            self.reset();
            return;
        }
        if self.showing() {
            self.0.borrow_mut().held = false;
            return;
        }
        self.dismiss();
        match Light::green(w.is_fullscreen(), event.modifiers.alt) {
            Light::Zoom => super::toggle_zoom(w),
            _ => w.toggle_fullscreen(),
        }
    }
    fn enabled(&self, p: Placement, w: &Window) -> bool {
        match p {
            Previous => self.0.borrow().saved.is_some(),
            Center => !w.is_maximized(),
            _ => true,
        }
    }
    fn activate(&self, p: Placement, w: &mut Window, cx: &mut App) {
        if !self.showing() || !self.enabled(p, w) {
            return;
        }
        if p == Fullscreen {
            self.dismiss();
            w.refresh();
            w.toggle_fullscreen();
            return;
        }
        self.fade(w);
        #[cfg(windows)]
        {
            let menu = self.clone();
            let handle = w.window_handle();
            // ShowWindow and SetWindowPos send synchronous messages to GPUI.
            // Revalidate the HWND and release the window borrow first.
            cx.spawn(async move |cx| {
                if let Ok(Some((hwnd, scale))) = handle.update(cx, |_, win, _| {
                    if win.is_fullscreen() {
                        return None;
                    }
                    Some((crate::app_icon::native::hwnd(win)?, win.scale_factor()))
                }) {
                    let (mut saved, min, lights) = {
                        let state = menu.0.borrow();
                        (state.saved, state.minimum, state.lights)
                    };
                    if native::place(hwnd, p, &mut saved, min, lights, scale) {
                        menu.0.borrow_mut().saved = saved;
                    }
                }
            })
            .detach();
        }
    }
    pub(crate) fn key(&self, event: &KeyDownEvent, w: &mut Window, cx: &mut App) -> bool {
        if !self.showing() {
            return false;
        }
        let k = &event.keystroke;
        if !menu_key(k) {
            self.interrupt_for_input();
            w.refresh();
            return false;
        }
        let current = {
            let mut s = self.0.borrow_mut();
            // Keyboard navigation takes ownership, including during the
            // short delay between leaving the button and hiding the menu.
            s.serial = s.serial.wrapping_add(1);
            s.held = false;
            s.pressed = None;
            s.capture = None;
            s.keyboard_at = Some(w.mouse_position());
            s.selected
        };
        match k.key.as_str() {
            "escape" => self.0.borrow_mut().fade(Instant::now()),
            "enter" | "space" => {
                if let Some(p) = current {
                    self.activate(p, w, cx)
                }
            }
            _ => {
                let items: Vec<_> = GRID
                    .into_iter()
                    .chain(ROWS)
                    .filter(|&p| self.enabled(p, w))
                    .collect();
                self.0.borrow_mut().navigate(k, &items);
            }
        }
        w.refresh();
        w.prevent_default();
        cx.stop_propagation();
        true
    }

    pub(crate) fn popup(
        &self,
        w: &Window,
        origin: (f32, f32),
        minimum: (f32, f32),
        language: Language,
        motion: Motion,
        t: ThemeColors,
    ) -> Option<gpui::AnyElement> {
        if self.0.borrow().cancelled() {
            self.reset();
            return None;
        }
        let (live, selected, pressed, progress) = {
            let mut s = self.0.borrow_mut();
            let live = s.open.is_some();
            if !live && s.closing.is_none() {
                return None;
            }
            if w.is_fullscreen() || !w.is_window_active() {
                s.dismiss();
                return None;
            }
            s.minimum = minimum;
            s.lights = origin;
            let progress = if motion == Motion::Off || crate::config::reduce_motion() {
                if live {
                    1.
                } else {
                    0.
                }
            } else {
                s.progress(Instant::now())
            };
            if !live && progress <= 0. {
                s.closing = None;
                return None;
            }
            if !live || progress < 1. {
                w.request_animation_frame();
            }
            (
                live,
                s.selected.or_else(|| s.closing.and_then(|(_, _, p)| p)),
                s.pressed,
                progress,
            )
        };
        let colors = WindowPalette::new(t.dark);
        let zh = language.is_chinese();
        let title = |p: Placement| {
            if zh {
                match p {
                    Left => "左侧",
                    Right => "右侧",
                    Top => "顶部",
                    Bottom => "底部",
                    TopLeft => "左上角",
                    TopRight => "右上角",
                    BottomLeft => "左下角",
                    BottomRight => "右下角",
                    Center => "居中",
                    Fill => "填充",
                    Previous => "恢复到之前的大小",
                    Fullscreen => "进入全屏幕",
                }
            } else {
                p.label()
            }
        };
        // Each move bubbles from the item to the menu. Resolve it once there,
        // including gaps, disabled actions and the title. Per-item exit events
        // cannot clear a different item selected with the keyboard.
        let hit = Rc::new(Cell::new(None));
        let item = |p: Placement, grid: bool| {
            let enabled = self.enabled(p, w);
            let hot = enabled && selected == Some(p);
            let ink = if hot { Hsla::from(rgb(0xffffff)) } else { colors.ink };
            let highlight = if pressed == Some(p) { colors.pressed } else { colors.accent };
            let item_hit = hit.clone();
            let press = self.clone();
            let cancel = self.clone();
            let release = self.clone();
            div()
                .id(("tile-action", p as usize))
                .rounded(px(6.))
                .flex()
                .items_center()
                .gap(px(9.))
                .text_color(ink)
                .when(hot, |d| d.bg(highlight))
                .when(!enabled, |d| d.opacity(0.38))
                .when(grid, |d| d.flex_1().h(px(34.)).justify_center())
                .when(!grid, |d| d.h(px(27.)).px(px(8.)))
                .child(layout_icon(
                    p,
                    ink,
                    if hot { ink } else { colors.accent },
                    grid,
                ))
                .when(!grid, |d| d.child(title(p)))
                .when(live && enabled, |d| {
                    d.on_mouse_move(move |_, _, _| item_hit.set(Some(p)))
                    .on_mouse_down(MouseButton::Left, move |_, w, cx| {
                        let mut s = press.0.borrow_mut();
                        if s.showing() {
                            s.held = false;
                            s.keyboard_at = None;
                            s.pressed = Some(p);
                            s.selected = Some(p);
                            s.serial = s.serial.wrapping_add(1);
                            drop(s);
                            #[cfg(windows)]
                            super::light_capture::track(None, &press, w, cx);
                            w.refresh();
                            cx.stop_propagation();
                        }
                    })
                    .on_mouse_up_out(MouseButton::Left, move |e, w, _| {
                        let mut s = cancel.0.borrow_mut();
                        if s.pressed == Some(p) {
                            s.pressed = None;
                            if s.selected == Some(p) && s.point_at(None, e.position) {
                                w.refresh();
                            }
                        }
                    })
                    .on_mouse_up(MouseButton::Left, move |e, w, cx| {
                        let commit = release.0.borrow_mut().take_item(p);
                        if commit {
                            release.activate(p, w, cx);
                            cx.stop_propagation();
                        } else if release.0.borrow_mut().point_at(Some(p), e.position) {
                            // A cancelled drag leaves a normal hover even if
                            // Windows sends no further movement after release.
                            w.refresh();
                        }
                    })
                })
        };
        let track = self.clone();
        let movement = self.clone();
        let menu_hit = hit.clone();
        let outside = self.clone();
        let release_outside = self.clone();
        let heading = selected
            .filter(|p| GRID.contains(p))
            .map(title)
            .unwrap_or(if zh {
                "移动与调整大小"
            } else {
                "Move & Resize"
            });
        Some(
            div()
                .absolute()
                .id("green-window-menu")
                .when(live, |d| d.occlude())
                .left(px(origin.0 - 5.))
                .top(px(origin.1 + 19. - 4. * (1. - progress)))
                .w(px(226.))
                .border_1()
                .border_color(colors.border)
                .shadow_lg()
                .rounded(px(13.))
                .bg(colors.surface)
                .p(px(6.))
                .opacity(progress)
                .flex()
                .flex_col()
                .text_size(px(13.))
                .line_height(px(17.))
                .when(live, |d| {
                    d.on_mouse_move(move |e, w, cx| {
                        // An outside release can change over_menu without a
                        // matching GPUI hover transition. Reentry must still
                        // invalidate the pending dismissal.
                        if movement.0.borrow_mut().menu_hover(true) {
                            movement.later(false, w, cx);
                        }
                        if movement.0.borrow_mut().point_at(menu_hit.take(), e.position) {
                            w.refresh();
                        }
                    })
                    .on_mouse_up_out(MouseButton::Left, move |_, w, cx| {
                        if release_outside.0.borrow_mut().release_item_outside() {
                            release_outside.later(false, w, cx);
                            w.refresh();
                        }
                    })
                    .on_hover(move |over, w, cx| {
                        let update_timer = track.0.borrow_mut().menu_hover(*over);
                        if !*over && track.0.borrow_mut().point_at(None, w.mouse_position()) {
                            w.refresh();
                        }
                        if update_timer {
                            track.later(false, w, cx);
                        }
                    })
                    .on_mouse_down_out(move |e, w, _| {
                        if e.button == MouseButton::Left || !outside.0.borrow().held {
                            outside.fade(w);
                        }
                    })
                })
                .child(
                    div()
                        .h(px(23.))
                        .px(px(8.))
                        .flex()
                        .items_center()
                        .text_size(px(11.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(colors.secondary)
                        .child(heading),
                )
                .children(GRID.chunks(4).map(|row| {
                    div()
                        .flex()
                        .gap(px(2.))
                        .children(row.iter().map(|p| item(*p, true)))
                }))
                .child(div().h(px(1.)).mx(px(6.)).my(px(5.)).bg(colors.border))
                .children(ROWS.map(|p| item(p, false)))
                .into_any_element(),
        )
    }
}

fn layout_icon(p: Placement, ink: Hsla, accent: Hsla, large: bool) -> impl IntoElement {
    let (width, height) = if large { (28., 20.) } else { (16., 12.) };
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let frame = |x, y, a, c| {
                gpui::Bounds::new(
                    b.origin + gpui::point(px(x), px(y)),
                    gpui::size(px(a), px(c)),
                )
            };
            w.paint_quad(
                gpui::outline(b, ink.opacity(0.72), gpui::BorderStyle::Solid).corner_radii(px(3.)),
            );
            if p == Previous || p == Fullscreen {
                let mut path = gpui::PathBuilder::stroke(px(1.3));
                for sign in [-1., 1.] {
                    let pos = |x: f32, y: f32| {
                        b.origin
                            + gpui::point(px(width / 2. + x * sign), px(height / 2. + y * sign))
                    };
                    let (x, y, d) = if p == Fullscreen {
                        (5., 3., -3.)
                    } else {
                        (1., 0.5, 3.)
                    };
                    path.move_to(pos(x + d, y));
                    path.line_to(pos(x, y));
                    path.line_to(pos(x, y + d));
                }
                if let Ok(path) = path.build() {
                    w.paint_path(path, ink);
                }
            } else {
                let full = Frame {
                    x: 0,
                    y: 0,
                    w: width as i32,
                    h: height as i32,
                };
                let pick = p.diagram(full);
                let pad = if large { 2.5 } else { 2. };
                w.paint_quad(
                    gpui::fill(
                        frame(
                            pick.x as f32 + pad,
                            pick.y as f32 + pad,
                            pick.w as f32 - 2. * pad,
                            pick.h as f32 - 2. * pad,
                        ),
                        accent,
                    )
                    .corner_radii(px(1.5)),
                );
            }
        },
    )
    .w(px(width))
    .h(px(height))
}

#[cfg(windows)]
mod native {
    use super::*;
    use windows_sys::Win32::{
        Foundation::{HWND, RECT},
        Graphics::{
            Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS},
            Gdi::{GetMonitorInfoW, MonitorFromRect, MonitorFromWindow, MONITORINFO,
                MONITOR_DEFAULTTONEAREST, MONITOR_DEFAULTTONULL},
        },
        UI::WindowsAndMessaging::*,
    };
    impl From<RECT> for Frame {
        fn from(r: RECT) -> Self {
            Self {
                x: r.left,
                y: r.top,
                w: r.right - r.left,
                h: r.bottom - r.top,
            }
        }
    }
    // The Windows resize border is part of GetWindowRect but is invisible.
    // Position the DWM frame against the usable desktop, excluding the taskbar.
    pub(super) fn bounds(hwnd: HWND) -> Option<(Frame, Frame, Frame)> {
        unsafe {
            let mut info: MONITORINFO = std::mem::zeroed();
            info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
            let mut outer: RECT = std::mem::zeroed();
            if GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut info) == 0
                || GetWindowRect(hwnd, &mut outer) == 0
            {
                return None;
            }
            let mut visible = outer;
            if DwmGetWindowAttribute(
                hwnd,
                DWMWA_EXTENDED_FRAME_BOUNDS as u32,
                std::ptr::from_mut(&mut visible).cast(),
                std::mem::size_of::<RECT>() as u32,
            ) != 0
                || visible.right <= visible.left
                || visible.bottom <= visible.top
            {
                visible = outer;
            }
            let visible = crate::chrome::corners::visible_frame(hwnd, outer).unwrap_or(visible);
            Some((info.rcWork.into(), outer.into(), visible.into()))
        }
    }

    fn reachable(buttons: Frame) -> bool {
        // The title bar of a spanning window may be on a different display
        // from the one containing most of the terminal.
        let rect = RECT {
            left: buttons.x,
            top: buttons.y,
            right: buttons.x + buttons.w,
            bottom: buttons.y + buttons.h,
        };
        unsafe {
            let monitor = MonitorFromRect(&rect, MONITOR_DEFAULTTONULL);
            let mut info: MONITORINFO = std::mem::zeroed();
            info.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
            !monitor.is_null() && GetMonitorInfoW(monitor, &mut info) != 0
                && Frame::from(info.rcWork).contains(buttons)
        }
    }

    pub(super) fn place(
        handle: isize,
        p: Placement,
        saved: &mut Option<Saved>,
        minimum: (f32, f32),
        lights: (f32, f32),
        scale: f32,
    ) -> bool {
        let hwnd = handle as HWND;
        unsafe {
            if IsIconic(hwnd) != 0 || (p == Previous && saved.is_none()) {
                return false;
            }
            let maximized = IsZoomed(hwnd) != 0;
            if maximized {
                ShowWindow(hwnd, SW_RESTORE);
            }
            let Some((work, outer, visible)) = bounds(hwnd) else {
                if maximized {
                    ShowWindow(hwnd, SW_MAXIMIZE);
                }
                return false;
            };
            // SW_RESTORE may have moved the window to another DPI.
            let dpi = windows_sys::Win32::UI::HiDpi::GetDpiForWindow(hwnd);
            let scale = if dpi == 0 { scale } else { dpi as f32 / 96. };
            let mut first = saved
                .filter(|s| s.placed == outer && !maximized)
                .unwrap_or(Saved {
                    original: visible,
                    work,
                    scale,
                    maximized,
                    placed: outer,
                });
            let mut restore_zoom = false;
            let tile = if p == Previous {
                let original = saved.unwrap();
                restore_zoom = original.maximized;
                original.restore(work, scale, minimum, lights, reachable)
            } else {
                p.target(work, visible).fit(p, work, minimum, scale)
            };
            let target = tile.with_border(outer, visible);
            if SetWindowPos(
                hwnd,
                std::ptr::null_mut(),
                target.x,
                target.y,
                target.w,
                target.h,
                SWP_NOZORDER | SWP_NOACTIVATE,
            ) == 0
            {
                if maximized {
                    ShowWindow(hwnd, SW_MAXIMIZE);
                }
                return false;
            }
            if p == Previous {
                if restore_zoom {
                    ShowWindow(hwnd, SW_MAXIMIZE);
                }
                *saved = None;
            } else {
                first.placed = bounds(hwnd).map(|(_, outer, _)| outer).unwrap_or(target);
                *saved = Some(first);
            }
            true
        }
    }
}

impl Frame {
    fn fit(mut self, p: Placement, work: Frame, minimum: (f32, f32), scale: f32) -> Self {
        self.w = self.w.max((minimum.0 * scale).ceil() as i32).min(work.w);
        self.h = self.h.max((minimum.1 * scale).ceil() as i32).min(work.h);
        if p == Center {
            self.x = work.x + (work.w - self.w) / 2;
            self.y = work.y + (work.h - self.h) / 2;
        }
        if matches!(p, Right | TopRight | BottomRight) {
            self.x = work.x + work.w - self.w;
        }
        if matches!(p, Bottom | BottomLeft | BottomRight) {
            self.y = work.y + work.h - self.h;
        }
        self
    }
    fn with_border(self, outer: Frame, visible: Frame) -> Self {
        Self {
            x: self.x + outer.x - visible.x,
            y: self.y + outer.y - visible.y,
            w: self.w + outer.w - visible.w,
            h: self.h + outer.h - visible.h,
        }
    }

    fn contains(self, rect: Frame) -> bool {
        rect.x >= self.x && rect.y >= self.y
            && rect.x + rect.w <= self.x + self.w
            && rect.y + rect.h <= self.y + self.h
    }

    fn controls(self, origin: (f32, f32), scale: f32) -> Frame {
        let width = 3. * LIGHT_DIAMETER + 2. * LIGHT_GAP;
        let left = (origin.0 * scale).floor() as i32;
        let top = (origin.1 * scale).floor() as i32;
        Frame {
            x: self.x + left,
            y: self.y + top,
            w: ((origin.0 + width) * scale).ceil() as i32 - left,
            h: ((origin.1 + LIGHT_DIAMETER) * scale).ceil() as i32 - top,
        }
    }
}

impl Saved {
    fn restore(
        self,
        work: Frame,
        scale: f32,
        minimum: (f32, f32),
        lights: (f32, f32),
        reachable: impl FnOnce(Frame) -> bool,
    ) -> Frame {
        let old = self.original;
        if work == self.work && self.scale == scale {
            let buttons = old.controls(lights, scale);
            if work.contains(buttons) || reachable(buttons) {
                return old;
            }
        }
        // Keep the logical size and offset on the destination display.
        // Clip only the axes which no longer fit its usable desktop.
        let convert = |px: i32| (px as f64 * scale as f64 / self.scale as f64).round() as i32;
        let mut frame = Frame {
            x: work.x + convert(old.x - self.work.x),
            y: work.y + convert(old.y - self.work.y),
            w: convert(old.w),
            h: convert(old.h),
        }.fit(Previous, work, minimum, scale);
        frame.x = frame.x.clamp(work.x, work.x + work.w - frame.w);
        frame.y = frame.y.clamp(work.y, work.y + work.h - frame.h);
        frame
    }
}

#[test]
fn tile_edges_cover_an_odd_negative_origin_monitor() {
    let work = Frame {
        x: -1729,
        y: -20,
        w: 1729,
        h: 997,
    };
    let target = |p: Placement| p.target(work, work);
    let left = target(Left);
    let right = target(Right);
    assert_eq!(left.x + left.w, right.x);
    assert_eq!(right.x + right.w, 0);
    assert_eq!(target(Top).y + target(Top).h, target(Bottom).y);
    assert_eq!(
        target(BottomRight),
        Frame {
            x: -865,
            y: 478,
            w: 865,
            h: 499
        }
    );
    let total: i32 = [TopLeft, TopRight, BottomLeft, BottomRight]
        .map(|p| {
            let r = target(p);
            r.w * r.h
        })
        .iter()
        .sum();
    assert_eq!(total, work.w * work.h);
}

#[test]
fn minimum_size_and_monitor_changes_preserve_titlebar() {
    let work = Frame {
        x: 20,
        y: 40,
        w: 1600,
        h: 960,
    };
    let r = BottomRight
        .target(work, work)
        .fit(BottomRight, work, (740., 480.), 1.5);
    assert_eq!(
        r,
        Frame {
            x: 510,
            y: 280,
            w: 1110,
            h: 720
        }
    );
    assert_eq!(
        Center.target(work, r).fit(Center, work, (740., 480.), 1.5),
        Frame {
            x: 265,
            y: 160,
            ..r
        }
    );
    let saved = Saved { original: r, work, scale: 1.5, maximized: false, placed: work };
    let restore = |saved: Saved| saved.restore(work, 1.5, (740., 480.), (18., 18.), |_| false);
    assert_eq!(restore(saved), r);
    let lost = Saved { original: Frame { x: -2000, ..r }, ..saved };
    assert_eq!(restore(lost), Frame { x: work.x, ..r });
}

#[test]
fn restore_checks_the_entire_light_cluster_at_fractional_scale() {
    let work = Frame { x: -1920, y: -40, w: 1920, h: 1080 };
    for scale in [1., 1.25, 1.5, 1.75, 2.] {
        for lights in [(12., 12.), (16., 16.), (18., 18.), (19., 19.)] {
            let original = Frame { x: work.x, y: work.y, w: 970, h: 605 };
            let buttons = original.controls(lights, scale);
            let right = work.x + work.w - (buttons.x - work.x) - buttons.w;
            let bottom = work.y + work.h - (buttons.y - work.y) - buttons.h;
            for (x, y) in [
                (work.x - (buttons.x - work.x) - 1, work.y + 16),
                (work.x + 70, work.y - (buttons.y - work.y) - 1),
                (right + 1, work.y),
                (work.x, bottom + 1),
            ] {
                let old = Frame { x, y, ..original };
                let saved = Saved { original: old, work, scale, placed: work, maximized: false };
                assert!(!work.contains(old.controls(lights, scale)));
                let next = saved.restore(work, scale, (0., 0.), lights, |_| false);
                assert!(work.contains(next.controls(lights, scale)));
                assert_eq!((next.w, next.h), (old.w, old.h));
            }
        }
    }
}

#[test]
fn restore_preserves_reachable_spanning_windows_and_excludes_hidden_borders() {
    let work = Frame { x: 0, y: 0, w: 1920, h: 1080 };
    let neighbor = Frame { x: -1920, ..work };
    let original = Frame { x: -300, y: 20, w: 1350, h: 905 };
    let saved = Saved { original, work, scale: 1.25, placed: work, maximized: false };
    let restore = |available| saved.restore(work, 1.25, (400., 240.), (16., 16.),
        |controls| available && neighbor.contains(controls));
    assert_eq!(restore(true), original);
    let recovered = restore(false);
    assert_eq!(recovered, Frame { x: 0, ..original });
    let outer = Frame { x: -10, y: -2, w: 1940, h: 1092 };
    assert_eq!(recovered.with_border(outer, work), Frame { x: -10, y: 18, w: 1370, h: 917 });
}

#[test]
fn previous_size_scales_offsets_and_fits_the_new_work_area() {
    let work = Frame { x: -1920, y: -40, w: 1920, h: 1080 };
    let original = Frame { x: -1820, y: 10, w: 1200, h: 900 };
    let saved = Saved { original, work, scale: 1.25, placed: work, maximized: false };
    let dest = Frame { x: 20, y: 35, w: 1720, h: 1000 };
    assert_eq!(
        saved.restore(dest, 1.5, (700., 480.), (16., 16.), |_| true),
        Frame { x: 140, y: 35, w: 1440, h: 1000 }
    );
    let small = Frame { w: 450, h: 300, ..dest };
    assert_eq!(
        Center.target(dest, small).fit(Center, dest, (700., 480.), 1.5),
        Frame { x: 355, y: 175, w: 1050, h: 720 }
    );
}

#[test]
fn leaving_window_disarms_hover_and_allows_reentry_on_the_same_light() {
    let mut state = State::default();
    assert_eq!(state.track_green(Some(false)), Some(true));
    let pending = state.serial;
    state.pointer_left_window();
    assert_ne!(state.serial, pending);
    let idle = state.serial;
    state.pointer_left_window();
    assert_eq!(state.serial, idle);
    assert_eq!(state.track_green(Some(false)), Some(true));
    state.open = Some(Instant::now());
    state.over_menu = true;
    state.selected = Some(Left);
    state.pointer_left_window();
    assert!(state.open.is_none() && !state.over_menu && state.selected.is_none());
}

#[test]
fn pointer_exit_keeps_only_the_fading_image_and_does_not_restart_it() {
    let now = Instant::now();
    let mut state = State::default();
    state.reveal(now - Duration::from_millis(200));
    state.pressed = Some(TopRight);
    state.selected = Some(TopRight);
    state.over_menu = true;
    state.pointer_left_window();
    let (start, opacity, highlight) = state.closing.unwrap();
    assert_eq!((opacity, highlight), (1., Some(TopRight)));
    assert!(state.open.is_none() && !state.over_menu && state.selected.is_none());
    assert!(!state.take_item(TopRight));
    state.pointer_left_window();
    assert_eq!(state.progress(start + Duration::from_millis(50)), 0.25);
    assert_eq!(state.progress(start + Duration::from_millis(100)), 0.);
}

#[test]
fn leaving_window_while_holding_green_preserves_the_drag() {
    let mut state = State::default();
    state.held = true;
    state.open = Some(Instant::now());
    state.track_green(Some(false));
    state.pointer_left_window();
    assert!(state.held && state.open.is_some());
    assert_eq!(state.track_green(Some(false)), Some(true));
}

#[test]
fn crossing_a_layout_item_during_a_green_drag_does_not_schedule_dismissal() {
    let mut s = State::default();
    s.held = true;
    s.reveal(Instant::now());
    assert!(!s.menu_hover(true));
    assert!(!s.menu_hover(false));
    assert!(s.take_item(TopRight));
    assert!(!s.take_item(TopRight));
}

#[test]
fn center_diagram_has_equal_insets_on_opposite_edges() {
    let area = Frame { x: 0, y: 0, w: 16, h: 12 };
    let centered = Center.diagram(area);
    assert_eq!(centered, Frame { x: 2, y: 1, w: 12, h: 10 });
    assert_eq!(Fill.diagram(area), area);
    for placement in GRID {
        assert_eq!(placement.diagram(area), placement.target(area, area));
    }
}

#[test]
fn direct_press_only_highlights_a_committable_layout() {
    let mut s = State::default();
    s.reveal(Instant::now());
    s.pressed = Some(Left);
    let pos = gpui::point(px(45.), px(82.));
    assert!(s.point_at(Some(Left), pos));
    assert!(s.point_at(Some(Right), pos));
    assert_eq!(s.selected, None);
    assert!(!s.take_item(Right));
    assert!(s.point_at(Some(Right), pos));
    assert_eq!(s.selected, Some(Right));
    s.held = true;
    assert!(s.point_at(Some(BottomLeft), pos));
    assert_eq!(s.selected, Some(BottomLeft));
    assert!(s.take_item(BottomLeft));
}

#[test]
fn direct_layout_press_survives_a_detour_but_only_commits_on_its_source() {
    let mut s = State::default();
    s.reveal(Instant::now());
    assert!(s.menu_hover(true));
    s.pressed = Some(Left);
    assert!(!s.menu_hover(false));
    assert!(!s.menu_hover(true));
    assert!(s.take_item(Left));
    assert!(!s.take_item(Left));
    s.pressed = Some(Top);
    assert!(!s.menu_hover(false));
    assert!(!s.menu_hover(true));
    assert!(!s.take_item(Right));
}

#[test]
fn direct_release_without_move_clears_highlight_and_rearms_menu_entry() {
    let mut s = State::default();
    s.reveal(Instant::now());
    assert!(s.menu_hover(true));
    s.pressed = Some(Bottom);
    s.selected = s.pressed;
    assert!(s.release_item_outside());
    assert!(!s.over_menu && s.selected.is_none() && s.showing());
    assert!(!s.take_item(Bottom));
    assert!(s.menu_hover(true));
    assert!(!s.menu_hover(true));
    s.selected = Some(Right);
    assert!(!s.release_item_outside());
    assert_eq!(s.selected, Some(Right));
    s.held = true;
    assert!(!s.release_item_outside());
    assert!(s.take_item(Left));
}

#[test]
fn returning_directly_from_menu_to_green_preserves_the_open_menu() {
    let mut s = State::default();
    s.reveal(Instant::now());
    assert!(s.menu_hover(true));
    assert_eq!(s.track_green(Some(false)), Some(true));
    assert!(!s.menu_hover(false));
    assert!(!s.over_menu);
    assert_eq!(s.track_green(None), Some(false));
}

#[test]
fn outside_release_without_move_requires_fresh_green_dwell() {
    let mut s = State::default();
    s.track_green(Some(false));
    s.held = true;
    assert!(s.release_outside());
    assert!(!s.held && s.green_alt.is_none());
    assert_eq!(s.track_green(Some(false)), Some(true));
    assert!(!s.release_outside());
    assert_eq!(s.green_alt, Some(false));
}

#[test]
fn layout_arrows_retrace_columns_through_enabled_actions() {
    let key = |k| gpui::Keystroke::parse(k).unwrap();
    for center in [true, false] {
        for previous in [true, false] {
            let items: Vec<_> = GRID.into_iter().chain(ROWS)
                .filter(|&p| (p != Center || center) && (p != Previous || previous))
                .collect();
            for col in 0..4 {
                let mut s = State::default();
                s.selected = Some(GRID[col]);
                for &p in std::iter::once(&GRID[4 + col]).chain(&items[8..]).chain([&GRID[col]]) {
                    s.navigate(&key("down"), &items);
                    assert_eq!(s.selected, Some(p));
                }
                for &p in items[8..].iter().rev().chain([&GRID[4 + col], &GRID[col]]) {
                    s.navigate(&key("up"), &items);
                    assert_eq!(s.selected, Some(p));
                }
            }
        }
    }
}

#[test]
fn keyboard_tab_stays_linear_and_reopened_layout_resets_the_column() {
    let items: Vec<_> = GRID.into_iter().chain(ROWS).collect();
    let mut s = State::default();
    for &item in &items {
        s.navigate(&gpui::Keystroke::parse("tab").unwrap(), &items);
        assert_eq!(s.selected, Some(item));
    }
    s.navigate(&gpui::Keystroke::parse("shift-tab").unwrap(), &items);
    assert_eq!(s.selected, Some(Previous));
    s.dismiss();
    s.navigate(&gpui::Keystroke::parse("end").unwrap(), &items);
    s.navigate(&gpui::Keystroke::parse("down").unwrap(), &items);
    assert_eq!(s.selected, Some(Left));
}

#[test]
fn window_menu_leaves_terminal_and_settings_shortcuts_to_the_owner() {
    for key in ["ctrl-tab", "ctrl-shift-tab", "ctrl-enter", "shift-enter",
                "alt-left", "alt-right", "ctrl-space", "shift-up", "a"] {
        assert!(!menu_key(&gpui::Keystroke::parse(key).unwrap()), "{key}");
    }
    for key in ["tab", "shift-tab", "enter", "space", "escape", "home", "end", "up", "left"] {
        assert!(menu_key(&gpui::Keystroke::parse(key).unwrap()), "{key}");
    }
}

#[test]
fn stationary_press_cancels_only_passive_green_dwell() {
    let mut s = State::default();
    assert_eq!(s.track_green(Some(false)), Some(true));
    let pending = s.serial;
    s.interrupt_pending_hover();
    assert_ne!(s.serial, pending);
    assert_eq!(s.track_green(Some(false)), None);
    assert_eq!(s.track_green(None), Some(false));
    assert_eq!(s.track_green(Some(false)), Some(true));

    s.held = true;
    let hold = s.serial;
    s.interrupt_pending_hover();
    assert_eq!(s.serial, hold);
    assert!(!s.dwell_interrupted);
    s.held = false;
    s.reveal(Instant::now());
    let open = s.serial;
    s.interrupt_pending_hover();
    assert_eq!(s.serial, open);
    assert!(s.showing() && !s.dwell_interrupted);
}

#[test]
fn typing_disarms_green_until_exit_even_across_modifier_changes() {
    let mut s = State::default();
    assert_eq!(s.track_green(Some(false)), Some(true));
    let timer = s.serial;
    s.interrupt_dwell();
    assert_ne!(s.serial, timer);
    assert_eq!(s.track_green(Some(false)), None);
    assert_eq!(s.track_green(Some(true)), Some(false));
    assert_eq!(s.track_green(Some(false)), None);
    assert_eq!(s.track_green(None), Some(false));
    assert_eq!(s.track_green(Some(false)), Some(true));
}

#[test]
fn text_input_disarms_pending_dwell_and_held_window_actions() {
    let mut s = State::default();
    assert_eq!(s.track_green(Some(false)), Some(true));
    let pending = s.serial;
    assert!(!s.interrupt_for_input());
    assert_ne!(s.serial, pending);
    assert_eq!(s.track_green(Some(false)), None);
    assert_eq!(s.track_green(None), Some(false));
    assert_eq!(s.track_green(Some(false)), Some(true));

    s.held = true;
    s.capture = Some(Rc::new(Cell::new(true)));
    assert!(s.interrupt_for_input());
    assert!(!s.held && s.capture.is_none());
    assert!(!s.take_item(Left));
}

#[test]
fn consecutive_ime_updates_leave_only_the_first_menu_fade() {
    let mut s = State::default();
    s.reveal(Instant::now() - Duration::from_millis(200));
    s.pressed = Some(Right);
    s.selected = Some(Right);
    assert!(s.interrupt_for_input());
    let fade = s.closing.unwrap();
    assert_eq!((fade.1, fade.2), (1., Some(Right)));
    assert!(s.open.is_none() && s.selected.is_none() && s.pressed.is_none());
    assert!(!s.take_item(Right));
    assert!(!s.interrupt_for_input());
    assert_eq!(s.closing, Some(fade));
}

#[test]
fn real_movement_on_same_layout_can_take_back_keyboard_selection() {
    let mut s = State::default();
    let pos = gpui::point(px(45.), px(82.));
    s.reveal(Instant::now());
    s.keyboard_at = Some(pos);
    s.selected = Some(Right);
    assert!(!s.point_at(Some(Left), pos));
    assert_eq!(s.selected, Some(Right));
    assert!(s.point_at(Some(Left), gpui::point(px(46.), px(82.))));
    assert_eq!(s.selected, Some(Left));
    assert!(s.point_at(None, pos));
    assert!(s.selected.is_none());
    s.fade(Instant::now());
    assert!(!s.point_at(Some(Left), pos));
}

#[test]
fn green_hover_switches_zoom_without_moving() {
    let mut s = State::default();
    assert_eq!(s.track_green(Some(false)), Some(true));
    assert_eq!(s.track_green(Some(false)), None);
    assert_eq!(s.track_green(Some(true)), Some(false));
    assert_eq!(s.track_green(Some(true)), None);
    assert_eq!(s.track_green(Some(false)), Some(true));
    s.held = true;
    assert_eq!(s.track_green(None), Some(false));
    assert_eq!(s.track_green(Some(false)), Some(true));
    s.open = Some(Instant::now());
    assert_eq!(s.track_green(None), None);
}

#[cfg(windows)]
#[test]
fn cancelled_green_dwell_blocks_keyboard_and_mouse_before_repaint() {
    let menu = Menu::default();
    let token = Rc::new(Cell::new(true));
    {
        let mut s = menu.0.borrow_mut();
        s.dwell_live = Some(token.clone());
        s.reveal(Instant::now());
        s.selected = Some(Left);
        s.pressed = Some(Left);
    }
    assert!(menu.showing());
    token.set(false);
    assert!(!menu.showing());
    assert!(!menu.0.borrow_mut().take_item(Left));
    menu.reset();
    menu.0.borrow_mut().reveal(Instant::now());
    assert!(menu.showing());
}

#[test]
fn interrupted_layout_press_cannot_commit_or_cancel_its_replacement() {
    let menu = Menu::default();
    for from_green in [false, true] {
        menu.0.borrow_mut().reveal(Instant::now());
        let original = menu.begin_capture();
        {
            let mut s = menu.0.borrow_mut();
            s.held = from_green;
            s.pressed = (!from_green).then_some(Left);
            original.set(false);
            assert!(!s.showing());
            assert!(!s.take_item(Left));
            assert!(!s.held && s.pressed.is_none());
        }
        let weak = Rc::downgrade(&original);
        drop(original);
        let _next = menu.begin_capture();
        assert!(weak.upgrade().is_none());
        menu.0.borrow_mut().pressed = Some(Right);
        assert!(menu.0.borrow_mut().take_item(Right));
        assert!(!menu.0.borrow_mut().take_item(Right));
        menu.dismiss();
    }
}

#[test]
fn only_a_green_drag_can_finish_on_another_item() {
    let mut s = State::default();
    s.reveal(Instant::now());
    assert!(!s.take_item(Left));
    s.pressed = Some(Left);
    assert!(!s.take_item(Right));
    assert!(!s.take_item(Left));
    s.pressed = Some(Right);
    assert!(s.take_item(Right));
    assert!(!s.take_item(Right));
    s.held = true;
    assert!(s.take_item(BottomRight));
    assert!(!s.take_item(BottomRight));
    s.dismiss();
    assert!(!s.take_item(BottomRight));
}

#[test]
fn fade_stops_input_and_reverses_from_visible_opacity() {
    let mut s = State::default();
    let start = Instant::now();
    let time = |ms| start + Duration::from_millis(ms);
    s.reveal(start);
    assert_eq!(s.progress(start), 0.);
    s.held = true;
    s.selected = Some(Left);
    let part = s.progress(time(50));
    assert!(part > 0. && part < 1.);
    s.fade(time(50));
    assert!(s.open.is_none() && !s.held && s.selected.is_none());
    assert!(!s.take_item(Left));
    assert_eq!(s.progress(time(50)), part);
    let mid = s.progress(time(100));
    assert!((mid - part * 0.25).abs() < 0.001);
    s.fade(time(100));
    assert_eq!(s.progress(time(100)), mid);
    assert_eq!(s.progress(time(150)), 0.);
    s.reveal(time(100));
    assert!((s.progress(time(100)) - mid).abs() < 0.001);
    assert_eq!(s.progress(time(240)), 1.);
    s.fade(time(250));
    assert_eq!(s.progress(time(350)), 0.);
}
