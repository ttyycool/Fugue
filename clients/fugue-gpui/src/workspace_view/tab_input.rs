//! Window-local Ctrl hold and middle click support for both tab strips.
use super::*;
use super::tab_drag::inside_strip as inside;
use std::time::{Duration, Instant};

const HOLD: Duration = Duration::from_millis(160);

// TabReorderController uses the Euclidean distance from the original
// down, not the accumulated movement or GPUI's two-point drag threshold.
pub(super) fn reached_threshold(delta: gpui::Point<Pixels>) -> bool {
    f32::from(delta.x).hypot(f32::from(delta.y)) >= 5.
}

// Keep the row's original position in the sidebar hierarchy through lift.
// A destination can expand during a drag without changing session order.
#[derive(Default)]
pub(super) struct Order {
    pub(super) tabs: Vec<Uuid>,
    pub(super) sidebar: Option<Vec<Uuid>>,
}

impl Order {
    pub(super) fn matches_sessions(&self, sessions: impl Iterator<Item = Uuid>) -> bool {
        self.sidebar.as_ref().is_none_or(|ids| sessions.eq(ids.iter().copied()))
    }
}

#[derive(Default)]
enum Press {
    #[default]
    Idle,
    Pending { tab: Uuid, session: Uuid, order: Order },
    SelectionOnly,
}

// Unlike a primary drag, a tab middle press ends on WM_MBUTTONUP.
// Check the token synchronously: a queued release may beat an async
// cancellation after a menu or a different HWND takes capture.
struct MiddlePress {
    tab: Uuid,
    #[cfg(windows)]
    live: Option<std::rc::Rc<std::cell::Cell<bool>>>,
}

impl MiddlePress {
    fn begin(tab: Uuid, _window: &Window) -> Self {
        #[cfg(windows)]
        let live = crate::app_icon::native::hwnd(_window).and_then(|hwnd| {
            let mut live = None;
            drop(crate::chrome::capture_buttons(hwnd, MouseButton::Middle, &mut live));
            live
        });
        Self {
            tab,
            #[cfg(windows)]
            live,
        }
    }

    fn valid(&self) -> bool {
        #[cfg(windows)]
        if self.live.as_ref().is_some_and(|token| !token.get()) {
            return false;
        }
        true
    }
}

#[derive(Default)]
pub(super) struct State {
    pressed: Option<Instant>,
    shown: bool,
    middle: Option<MiddlePress>,
    // GPUI can start a drag several frames after mouse-down. Retain the
    // eligibility of the original press across modifier and layout changes.
    press: Press,
    #[cfg(windows)]
    capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
}

// Adjacent tabs overlap by one point at rest. During an insertion
// or removal, measure the actual overlap so a gap remains draggable.
pub(super) fn leading_trim(index: usize, follows_selected: bool, slots: Option<&[tab_motion::Slot]>) -> f32 {
    if index == 0 || !follows_selected {
        return 0.;
    }
    let Some(slots) = slots else { return 1. };
    let previous = slots[index - 1];
    if previous.width <= 1. {
        return 0.;
    }
    (previous.x + previous.width - slots[index].x).clamp(0., slots[index].width)
}

fn tab_at(
    point: gpui::Point<Pixels>,
    selected: Option<Uuid>,
    order: impl DoubleEndedIterator<Item = Uuid>,
    frame: impl Fn(Uuid) -> Option<gpui::Bounds<Pixels>>,
) -> Option<Uuid> {
    let hit = |id: &Uuid| frame(*id).is_some_and(|r| inside(r, point));
    selected.filter(hit).or_else(|| order.rev().find(hit))
}

// TabReorderInput reserves three points horizontally and four vertically
// around Close. The margin neither clicks the button nor starts a tab drag.
fn close_margin(r: gpui::Bounds<Pixels>, p: gpui::Point<Pixels>) -> bool {
    p.x >= r.left() - px(3.) && p.x < r.right() + px(3.)
        && p.y >= r.top() - px(4.) && p.y < r.bottom() + px(4.)
}

fn primary_only(mods: gpui::Modifiers) -> bool {
    let primary = if cfg!(target_os = "macos") {
        mods.platform && !mods.control
    } else {
        mods.control && !mods.platform
    };
    primary && !mods.shift && !mods.alt
}

impl State {
    pub(super) fn reset_hints(&mut self) -> bool {
        self.pressed = None;
        std::mem::take(&mut self.shown)
    }
    pub(super) fn modifiers(&mut self, mods: gpui::Modifiers, now: Instant) -> bool {
        if !primary_only(mods) {
            return self.reset_hints();
        }
        if !self.shown {
            self.pressed.get_or_insert(now);
        }
        false
    }
    pub(super) fn key(&mut self, key: &gpui::Keystroke) -> bool {
        if primary_only(key.modifiers) && matches!(key.key.as_bytes(), [b'1'..=b'9']) {
            return false;
        }
        self.reset_hints()
    }
    pub(super) fn tick(&mut self, now: Instant) -> bool {
        if self
            .pressed
            .is_some_and(|start| now.saturating_duration_since(start) >= HOLD)
        {
            self.pressed = None;
            self.shown = true;
            return true;
        }
        false
    }
    pub(super) fn tab_down(
        &mut self,
        tab: Uuid,
        mods: gpui::Modifiers,
        source: Option<(Uuid, Vec<Uuid>)>,
        sidebar: Option<Vec<Uuid>>,
    ) -> bool {
        let select = !(mods.control || mods.platform || mods.shift || mods.alt);
        self.press = match source {
            Some((session, tabs)) if select && tabs.contains(&tab) => {
                Press::Pending { tab, session, order: Order { tabs, sidebar } }
            }
            _ => Press::SelectionOnly,
        };
        select
    }
    pub(super) fn pending(&self) -> bool {
        matches!(self.press, Press::Pending { .. })
    }
    pub(super) fn matches_source(
        &self, owner: Uuid, tabs: impl Iterator<Item = Uuid>, sessions: impl Iterator<Item = Uuid>,
    ) -> bool {
        matches!(&self.press, Press::Pending { session, order, .. }
            if *session == owner && tabs.eq(order.tabs.iter().copied()) && order.matches_sessions(sessions))
    }
    pub(super) fn hold_move(&self, delta: gpui::Point<Pixels>) -> bool {
        match self.press {
            Press::Idle => false,
            Press::SelectionOnly => true,
            Press::Pending { .. } => !reached_threshold(delta),
        }
    }
    pub(super) fn take_drag(&mut self, id: Uuid, owner: Uuid) -> Option<Order> {
        if self.capture_lost() || !matches!(&self.press, Press::Pending { tab, session, .. }
            if *tab == id && *session == owner)
        {
            return None;
        }
        match std::mem::take(&mut self.press) {
            Press::Pending { order, .. } => Some(order),
            _ => None,
        }
    }
    #[cfg(feature = "visual-tests")]
    pub(super) fn middle_tab(&self) -> Option<Uuid> {
        self.middle.as_ref().filter(|press| press.valid()).map(|press| press.tab)
    }
    pub(super) fn cancel_middle(&mut self) {
        self.middle = None;
    }
    pub(super) fn cancel_press(&mut self) {
        if self.pending() {
            // GPUI still remembers the down until mouse-up. Keep later
            // moves from starting a new drag after Escape or a resize.
            self.press = Press::SelectionOnly;
        }
        #[cfg(windows)]
        { self.capture = None; }
    }
    pub(super) fn capture_lost(&self) -> bool {
        #[cfg(windows)]
        { self.capture.as_ref().is_some_and(|live| !live.get()) }
        #[cfg(not(windows))]
        { false }
    }
    pub(super) fn release(&mut self) {
        self.cancel_press();
        self.press = Press::Idle;
    }
    pub(super) fn mouse(&mut self, button: MouseButton) -> bool {
        if button == MouseButton::Left {
            self.release();
        }
        self.cancel_middle();
        matches!(button, MouseButton::Left | MouseButton::Right) && self.reset_hints()
    }
}

impl FugueWorkspace {
    pub(super) fn near_tab_close(&self, id: Uuid, point: gpui::Point<Pixels>) -> bool {
        self.close_controls.frame(id).is_some_and(|r| close_margin(r, point))
    }

    pub(super) fn press_tab(
        &mut self,
        owner: Uuid,
        tab: Uuid,
        event: &MouseDownEvent,
        selection_only: bool,
    ) -> bool {
        if self.near_tab_close(tab, event.position) {
            self.tab_input.press = Press::SelectionOnly;
            return false;
        }
        // TabReorderInput anchors the order at mouse-down. GPUI calls the
        // drag constructor only after movement, potentially after a sync.
        let source = self.sessions.iter()
            .find(|s| !selection_only && s.id == owner)
            .map(|s| (owner, s.tabs.iter().map(|t| t.id).collect()));
        let sidebar = (source.is_some() && self.prefs.tab_style.is_sidebar())
            .then(|| self.sessions.iter().map(|s| s.id).collect());
        self.tab_input.tab_down(tab, event.modifiers, source, sidebar)
    }

    pub(super) fn select_pressed_tab(&mut self, owner: Uuid, tab: Uuid, w: &mut Window) {
        // Re-pressing the selected title preserves the first responder.
        // In particular, a Find cursor must not become a select-all, and a
        // terminal click can leave Find visible without giving it the keys.
        let keep_input = self.active_session == owner
            && self.active_session().is_some_and(|s| s.selected_tab == tab)
            && (self.terminal_is_target(w) || matches!(self.overlay, ActiveOverlay::Find { .. }));
        self.activate_sidebar_tab(owner, tab);
        self.filter_focused = false;
        if !keep_input {
            self.focus_navigation_target(w);
        }
        self.focus_handle.focus(w);
    }

    pub(super) fn abort_tab_gesture(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        self.tab_input.cancel_press();
        self.tab_input.cancel_middle();
        self.tab_preview.clear();
        self.hovered_tab = None;
        if self.tab_drag.pressed() {
            cx.stop_active_drag(w);
        }
        self.tab_drag.clear();
        cx.notify();
    }

    #[cfg(windows)]
    pub(super) fn watch_tab_press(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        if !self.tab_input.pending() {
            return;
        }
        let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
        let live = std::rc::Rc::new(std::cell::Cell::new(true));
        let cancelled = crate::chrome::capture_drag(hwnd, &live);
        self.tab_input.capture = Some(live);
        cx.spawn_in(w, async move |owner, cx| {
            if cancelled.await.is_ok() {
                let _ = owner.update_in(cx, |v, w, cx| {
                    // An intervening release or new down owns its own guard.
                    if v.tab_input.capture_lost() {
                        v.abort_tab_gesture(w, cx);
                    }
                });
            }
        }).detach();
    }

    pub(super) fn tab_hint(&self, session: Uuid, id: Uuid) -> Option<usize> {
        if !self.tab_input.shown
            || !self.window_active
            || self.active_session != session
            || self.tab_close_visible(id)
            || self.filter_focused
            || self.paste_prompt.is_some()
            || self.close_prompt.is_some()
            || !matches!(self.overlay, ActiveOverlay::None)
        {
            return None;
        }
        let s = self.active_session()?;
        // Only the first eight and last tab can have a shortcut. A held
        // modifier must not cause a full tab scan for every rendered row.
        let index = if s.tabs.last()?.id == id {
            s.tabs.len() - 1
        } else {
            s.tabs.iter().take(8).position(|t| t.id == id)?
        };
        palette_results::available_number(&self.prefs, index, s.tabs.len())
    }
    pub(super) fn tab_badge(&self, n: usize, height: f32) -> gpui::Div {
        let theme = self.theme();
        div()
            .absolute()
            .right(px(6.))
            .top(px((height - 15.) / 2.))
            .h(px(15.))
            .px(px(4.5))
            .flex()
            .items_center()
            .rounded_full()
            .bg(gpui::Hsla {
                a: 0.94,
                ..theme.chrome
            })
            .border(px(0.5))
            .border_color(theme.border_alpha(0.85))
            .text_size(px(10.))
            .line_height(px(12.))
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .text_color(theme.secondary)
            .child(format!("Ctrl+{n}"))
    }
    pub(super) fn in_top_strip(&self, p: gpui::Point<Pixels>) -> bool {
        !self.prefs.tab_style.is_sidebar() && inside(self.above_strip_bounds(), p)
    }

    pub(super) fn tab_at_pointer(&self, p: gpui::Point<Pixels>) -> Option<Uuid> {
        let sidebar = self.prefs.tab_style.is_sidebar();
        let viewport = if sidebar {
            if !self.prefs.sidebar_visible {
                return None;
            }
            self.session_headers.scroll.bounds()
        } else {
            self.above_strip_bounds()
        };
        if !inside(viewport, p) {
            return None;
        }
        let active = self.active_session()?;
        let tabs = self.sessions.iter()
            .filter(|s| sidebar || s.id == active.id)
            .flat_map(|s| s.tabs.iter().map(|t| t.id));
        tab_at(p, Some(active.selected_tab), tabs, |id| self.close_anchors.frame(id))
    }

    fn middle_allowed(&self) -> bool {
        self.path_panel.is_none()
            && !self.panel_open()
            && !self.settings_sheet_visible()
            && self.footer.popup.is_none()
            && !self.imports.alert(false)
            && self.close_prompt.is_none()
            && self.paste_prompt.is_none()
            && matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. }
            )
            && !self.tab_drag.pressed()
            && !self.pane_drag.pressed()
            && !self.session_headers.moving()
    }
    pub(super) fn reconcile_tab_middle(&mut self) {
        if self.tab_input.middle.as_ref().is_some_and(|press| !press.valid() || !self.middle_allowed()) {
            self.tab_input.cancel_middle();
        }
    }
    pub(super) fn tab_middle_down(
        &mut self,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.middle_allowed() {
            return;
        }
        // A GPUI row can receive the press on its inclusive trailing edge.
        // Resolve both ends of the click against the same clipped strip.
        let Some(id) = self.tab_at_pointer(e.position) else { return };
        self.tab_input.middle = Some(MiddlePress::begin(id, w));
        self.tab_preview.clear();
        cx.stop_propagation();
        cx.notify();
    }
    pub(super) fn tab_middle_up(
        &mut self,
        e: &MouseUpEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(press) = self.tab_input.middle.take() else {
            self.aux_up(e, w, cx);
            return;
        };
        if !press.valid() || !self.middle_allowed() {
            return;
        }
        if self.tab_at_pointer(e.position) == Some(press.tab) {
            self.request_close(CloseScope::Tab(press.tab), w, cx);
            cx.stop_propagation();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn key(s: &str) -> gpui::Keystroke {
        gpui::Keystroke::parse(s).unwrap()
    }
    #[cfg(windows)]
    #[test]
    fn middle_release_belongs_to_the_live_press_only() {
        let tab = Uuid::new_v4();
        let mut state = State::default();
        let mut live = None;
        drop(crate::chrome::capture_buttons(1, MouseButton::Middle, &mut live));
        state.middle = Some(MiddlePress { tab, live });
        assert!(state.middle.as_ref().unwrap().valid());
        // A new owner revokes the previous token before its queued up runs.
        let mut next = None;
        drop(crate::chrome::capture_buttons(2, MouseButton::Middle, &mut next));
        assert!(!state.middle.take().unwrap().valid());
        state.middle = Some(MiddlePress { tab, live: next });
        assert!(state.middle.as_ref().unwrap().valid());
        state.mouse(MouseButton::Left);
        assert!(state.middle.is_none());
    }

    #[test]
    fn tab_press_layout_tracks_visible_geometry_and_button_sets() {
        use crate::config::{PaneButton, TabButton};
        use sidebar_activity::Mode;
        let mut prefs = FuguePreferences::default();
        prefs.tab_style = TabStyle::Above;
        prefs.hidden_tab_buttons = vec![TabButton::Activity, TabButton::NewTab];
        prefs.hidden_pane_buttons.clear();
        let top = HeaderLayout::new(&prefs, Mode::All);
        prefs.hidden_tab_buttons.reverse();
        prefs.sidebar_width = 320.;
        assert!(top == HeaderLayout::new(&prefs, Mode::Priority));
        prefs.hidden_tab_buttons[0] = TabButton::CommandPalette;
        assert!(top != HeaderLayout::new(&prefs, Mode::All));
        prefs.tab_style = TabStyle::Left;
        prefs.sidebar_visible = true;
        let left = HeaderLayout::new(&prefs, Mode::All);
        assert!(left != HeaderLayout::new(&prefs, Mode::Session));
        prefs.sidebar_width = 240.;
        assert!(left != HeaderLayout::new(&prefs, Mode::All));
        prefs.sidebar_width = 320.;
        prefs.hidden_pane_buttons.push(PaneButton::ZoomPane);
        assert!(left != HeaderLayout::new(&prefs, Mode::All));
    }

    #[test]
    fn close_margin_excludes_reordering_without_enlarging_the_button() {
        let button = gpui::Bounds::new(
            gpui::point(px(100.25), px(12.)),
            gpui::size(px(22.), px(22.)),
        );
        // The margin blocks reordering but only the inner 22 pt can
        // dismiss the preview, show a tooltip or actually close the tab.
        for (x, y, hit) in [
            (100.25, 12., true), (122.24, 33.99, true),
            (122.25, 23., false), (111., 34., false), (100., 12., false),
        ] {
            let p = gpui::point(px(x), px(y));
            assert_eq!(inside(button, p), hit);
            assert!(close_margin(button, p));
        }
        let inside = |x, y| close_margin(button, gpui::point(px(x), px(y)));
        assert!(inside(97.25, 8.));
        assert!(inside(125.24, 37.99));
        assert!(!inside(97.24, 23.));
        assert!(!inside(125.25, 23.));
        assert!(!inside(111., 7.99));
        assert!(!inside(111., 38.));
    }

    #[test]
    fn clipped_strip_excludes_the_first_pixel_outside_each_trailing_edge() {
        let viewport = gpui::Bounds::new(
            gpui::point(px(10.5), px(20.)),
            gpui::size(px(120.), px(32.)),
        );
        let at = |x, y| inside(viewport, gpui::point(px(x), px(y)));
        assert!(at(10.5, 20.));
        assert!(at(130.49, 51.99));
        assert!(!at(130.5, 20.));
        assert!(!at(10.5, 52.));
    }

    #[test]
    fn shared_point_prefers_selected_then_frontmost_and_excludes_outer_edges() {
        let [a, b, c] = [Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4()];
        let tabs = [a, b, c];
        let at = |x, y, selected| {
            tab_at(gpui::point(px(x), px(y)), selected, tabs.into_iter(), |id| {
                let i = tabs.iter().position(|tab| *tab == id)?;
                Some(gpui::Bounds::new(
                    gpui::point(px(i as f32 * 89.), px(7.)),
                    gpui::size(px(90.), px(32.)),
                ))
            })
        };
        for x in [89., 89.25, 89.99] {
            assert_eq!(at(x, 23., Some(a)), Some(a));
            assert_eq!(at(x, 23., Some(b)), Some(b));
            assert_eq!(at(x, 23., Some(c)), Some(b));
        }
        assert_eq!(at(90., 23., Some(a)), Some(b));
        assert_eq!(at(178., 23., Some(b)), Some(b));
        assert_eq!(at(178., 23., None), Some(c));
        assert_eq!(at(268., 23., Some(c)), None);
        assert_eq!(at(12., 39., Some(a)), None);
    }

    #[test]
    fn selected_neighbour_only_reserves_the_actual_visible_overlap() {
        use tab_motion::Slot;
        let trim = |width, x| {
            leading_trim(1, true, Some(&[
                Slot { x: 0., width, opacity: 1. },
                Slot { x, width: 90., opacity: 1. },
            ]))
        };
        assert_eq!(leading_trim(0, true, None), 0.);
        assert_eq!(leading_trim(1, false, None), 0.);
        assert_eq!(leading_trim(1, true, None), 1.);
        assert_eq!(trim(90., 89.), 1.);
        assert_eq!(trim(24.5, 24.), 0.5);
        assert_eq!(trim(1., 0.), 0.);
        assert_eq!(trim(90., 112.), 0.);
    }

    #[test]
    fn pending_tab_press_uses_original_grip_and_escape_blocks_late_motion() {
        let mut s = State::default();
        let id = Uuid::new_v4();
        let delta = |x, y| gpui::point(px(x), px(y));
        s.tab_down(id, Default::default(), Some((id, vec![id])), None);
        assert!(s.hold_move(delta(3., 3.)));
        assert!(s.hold_move(delta(-4.99, 0.)));
        assert!(!s.hold_move(delta(-3., 4.)));
        assert!(!s.hold_move(delta(0., -5.)));
        s.cancel_press();
        assert!(s.hold_move(delta(0., 100.)));
        assert!(!s.take_drag(id, id).is_some());
        s.release();
        assert!(!s.hold_move(delta(1., 1.)));
        s.tab_down(id, Default::default(), Some((id, vec![id])), None);
        assert!(s.take_drag(id, id).is_some());
        assert!(!s.hold_move(delta(1., 1.)));
    }

    #[test]
    fn pending_press_is_bound_to_the_original_session_and_tab_order() {
        let mut input = State::default();
        let owner = Uuid::new_v4();
        let first = Uuid::new_v4();
        let second = Uuid::new_v4();
        let order = [first, second];
        let peer = Uuid::new_v4();
        let sessions = [owner, peer];
        assert!(input.tab_down(first, Default::default(), Some((owner, order.to_vec())), Some(sessions.to_vec())));
        assert!(input.matches_source(owner, order.into_iter(), sessions.into_iter()));
        assert!(!input.matches_source(owner, [second, first].into_iter(), sessions.into_iter()));
        assert!(!input.matches_source(owner, [first].into_iter(), sessions.into_iter()));
        assert!(!input.matches_source(second, order.into_iter(), sessions.into_iter()));
        assert!(!input.matches_source(owner, order.into_iter(), [peer, owner].into_iter()));
        assert!(input.take_drag(first, second).is_none());
        assert!(input.take_drag(second, owner).is_none());
        let captured = input.take_drag(first, owner).unwrap();
        assert_eq!(captured.tabs, order);
        assert!(captured.matches_sessions(sessions.into_iter()));
        assert!(!captured.matches_sessions([owner].into_iter()));
        assert!(!captured.matches_sessions([peer, owner].into_iter()));
        assert!(!input.pending());
    }

    #[test]
    fn only_an_unmodified_tab_press_can_start_a_drag() {
        let mut state = State::default();
        let id = Uuid::new_v4();
        for mods in [
            gpui::Modifiers { control: true, ..Default::default() },
            gpui::Modifiers { platform: true, ..Default::default() },
            gpui::Modifiers { alt: true, ..Default::default() },
            gpui::Modifiers { shift: true, ..Default::default() },
        ] {
            assert!(!state.tab_down(id, mods, Some((id, vec![id])), None));
            state.modifiers(Default::default(), Instant::now());
            assert!(!state.take_drag(id, id).is_some());
        }
        assert!(state.tab_down(id, Default::default(), None, None));
        assert!(!state.take_drag(id, id).is_some());
        assert!(state.tab_down(id, Default::default(), Some((id, vec![id])), None));
        state.release();
        assert!(!state.take_drag(id, id).is_some());
        assert!(state.tab_down(id, Default::default(), Some((id, vec![id])), None));
        let captured = state.take_drag(id, id).unwrap();
        assert!(captured.matches_sessions([Uuid::new_v4(), id].into_iter()));
        assert!(!state.take_drag(id, id).is_some());
    }

    #[test]
    fn ctrl_delay_does_not_restart_and_number_keys_preserve_hints() {
        let mut state = State::default();
        let start = Instant::now();
        let ctrl = key("ctrl-1").modifiers;
        assert!(!state.modifiers(ctrl, start));
        assert!(!state.tick(start + Duration::from_millis(159)));
        state.modifiers(ctrl, start + Duration::from_millis(159));
        assert!(!state.key(&key("ctrl-1")));
        assert!(state.tick(start + HOLD));
        assert!(!state.key(&key("ctrl-9")));
        assert!(state.shown);
        assert!(state.key(&key("ctrl-0")));
        assert!(!state.tick(start + HOLD * 2));
    }
    #[test]
    fn release_chord_click_and_unrelated_key_clear_pending_and_visible() {
        let start = Instant::now();
        for input in ["ctrl-shift-1", "alt-1", "ctrl-alt-2", "shift-a", "a"] {
            let mut state = State::default();
            state.modifiers(key("ctrl-1").modifiers, start);
            state.modifiers(key(input).modifiers, start);
            assert!(!state.tick(start + HOLD));
            state.modifiers(key("ctrl-1").modifiers, start);
            assert!(state.tick(start + HOLD));
            assert!(state.key(&key(input)));
        }
        for button in [MouseButton::Left, MouseButton::Right] {
            let mut state = State::default();
            state.modifiers(key("ctrl-1").modifiers, start);
            state.mouse(button);
            assert!(!state.tick(start + HOLD));
            state.modifiers(key("ctrl-1").modifiers, start);
            assert!(state.tick(start + HOLD));
            assert!(state.mouse(button));
        }
    }
}
