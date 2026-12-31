//! Shortcut tips for workspace controls. Footer tips prefer the space above the button.
//! Resolve the owner from the final hit test so reflow, occlusion and
//! WM_MOUSELEAVE invalidate a pending tip even without another mouse move.
use super::*;
use crate::theme::ThemeColors;
use std::{cell::RefCell, rc::Rc, time::Instant};

mod agents;
#[cfg(feature = "agents-ui")]
pub(super) use agents::DeckHelp;

const INITIAL: Duration = Duration::from_millis(720);
const WARM: Duration = Duration::from_millis(50);
const RECENT: Duration = Duration::from_millis(500);
const FADE: Duration = Duration::from_millis(100);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ChromeControl {
    Command(Uuid, AppCommand),
    SessionFold(Uuid),
    ActivityFold(Uuid),
    HostFold(Option<Uuid>),
    HostCreate(Option<Uuid>),
    Reconnect(Uuid),
    PreviewPane(tab_preview::Target, Uuid),
    ActivityRow(Uuid, Uuid, Uuid),
    ActivityClose(Uuid, Uuid, Uuid),
    ActivityOption(usize),
    RestoreFloating(Uuid),
    Find(Uuid, find::Control),
    TerminalLink(Uuid),
    Agent(u64),
    AgentQuota(u64),
    ApplicationLink(Uuid, link_ui::Action),
    FilterHosts,
    ClearFilter,
    NewSession,
    AddHost,
}

impl From<(Uuid, AppCommand)> for ChromeControl {
    fn from((id, command): (Uuid, AppCommand)) -> Self {
        Self::Command(id, command)
    }
}

impl ChromeControl {
    pub(super) fn shows_press(self) -> bool {
        self.above()
            || matches!(
                self,
                Self::Command(_, AppCommand::CloseTab)
                    | Self::Find(..) | Self::HostCreate(_) | Self::Reconnect(_) | Self::ActivityFold(_)
                    | Self::RestoreFloating(_)
                    | Self::ApplicationLink(..)
            )
    }

    fn above(self) -> bool {
        matches!(
            self,
            Self::FilterHosts | Self::ClearFilter | Self::NewSession | Self::AddHost
        )
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Scope {
    Workspace,
    Agents,
    ActivityPanel,
    Blocked,
}

impl Scope {
    fn accepts(self, id: ChromeControl) -> bool {
        let panel = matches!(id, ChromeControl::ActivityClose(..));
        match self {
            Self::Workspace => !panel,
            Self::Agents => matches!(id, ChromeControl::Agent(_) | ChromeControl::AgentQuota(_)),
            Self::ActivityPanel => panel,
            Self::Blocked => false,
        }
    }
}

impl FugueWorkspace {
    pub(super) fn tip_scope(&self) -> Scope {
        if self.imports.alert(false)
            || self.footer.popup.is_some()
            || self.lights.tiles.showing()
            || self.resizing.is_some()
            || self.path_panel.is_some()
            || self.close_prompt.is_some()
            || self.paste_prompt.is_some()
            || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
        {
            Scope::Blocked
        } else if self.panel_open() {
            if self.activity_panel.menu.is_some() {
                Scope::Blocked
            } else {
                Scope::ActivityPanel
            }
        } else {
            Scope::Workspace
        }
    }
}

#[derive(Clone, PartialEq)]
struct Tip {
    id: ChromeControl,
    bounds: gpui::Bounds<Pixels>,
    title: SharedString,
    shortcut: SharedString,
}

impl Tip {
    fn anchor_bounds(&self) -> gpui::Bounds<Pixels> {
        // TabCloseButton tracks all 22 pt of the hit target, but positions
        // the panel against the centred 20 pt hover circle.
        if matches!(self.id, ChromeControl::Command(_, AppCommand::CloseTab)) {
            self.bounds.inset(px(1.))
        } else {
            self.bounds
        }
    }
}

#[derive(Default)]
struct State {
    candidate: Option<Tip>,
    quota_updated: Option<Instant>,
    owner: Option<Tip>,
    pending: Option<Instant>,
    shown: Option<(Tip, Instant)>,
    hidden: Option<Instant>,
    held: Vec<MouseButton>,
    released: Option<Point<Pixels>>,
}
impl State {
    fn end_lost_press(&mut self) -> bool {
        if self.held.is_empty() { return false; }
        self.held.clear();
        self.released = None;
        true
    }

    fn release(&mut self, button: MouseButton, position: Point<Pixels>) -> bool {
        let Some(i) = self.held.iter().position(|&b| b == button) else {
            return false;
        };
        self.held.swap_remove(i);
        if !self.held.is_empty() {
            return false;
        }
        self.released = Some(position);
        true
    }

    fn present(&mut self, now: Instant) -> bool {
        if self.pending.is_some_and(|at| now >= at) {
            self.pending = None;
            self.shown = self.owner.clone().map(|tip| (tip, now));
            self.hidden = None;
            return true;
        }
        false
    }

    fn update(&mut self, next: Option<Tip>, now: Instant) -> bool {
        // A move, down and up may all arrive before the first frame on
        // the new target. That frame belongs to the click, not a fresh hover.
        let released = self.released.take();
        if self.owner == next {
            return false;
        }
        let same = self
            .owner
            .as_ref()
            .zip(next.as_ref())
            .is_some_and(|(a, b)| a.id == b.id);
        self.owner = next;
        if same {
            if let (Some((shown, start)), Some(tip)) = (&mut self.shown, &self.owner) {
                if self.hidden.is_none() {
                    // An in-place text update uses the already visible panel.
                    // Geometry changes alone leave the fade running.
                    if shown.title != tip.title || shown.shortcut != tip.shortcut {
                        *start = now.checked_sub(FADE).unwrap_or(now);
                    }
                    *shown = tip.clone();
                    return true;
                }
            }
            return false;
        }
        let visible = self.shown.is_some() && self.hidden.is_none();
        self.pending = None;
        if let Some(tip) = self.owner.as_ref() {
            if visible {
                // ShortcutToolTipController presents the next control at
                // full opacity when the panel is already on screen.
                self.shown = Some((tip.clone(), now.checked_sub(FADE).unwrap_or(now)));
                return true;
            }
            if self.held.is_empty() && !released.is_some_and(|p| tip.bounds.contains(&p)) {
                let warm = self
                    .hidden
                    .is_some_and(|t| now.saturating_duration_since(t) < RECENT);
                self.pending = Some(now + if warm { WARM } else { INITIAL });
            }
        } else if visible {
            self.hidden = Some(now);
            return true;
        }
        false
    }

    // Retain the owner, so a repaint after a click/key cannot rearm it.
    fn dismiss(&mut self, now: Instant) -> bool {
        self.pending = None;
        if self.shown.take().is_some() {
            // An interruption during fade-out must not extend the warm
            // interval beyond 500 ms from the original pointer exit.
            self.hidden.get_or_insert(now);
            return true;
        }
        false
    }

    fn suspend(&mut self, now: Instant) {
        self.dismiss(now);
        self.candidate = None;
        self.owner = None;
        self.released = None;
    }

    fn restrict(&mut self, scope: Scope, now: Instant) {
        if scope == Scope::Blocked
            || self.owner.as_ref().is_some_and(|t| !scope.accepts(t.id))
            || self.shown.as_ref().is_some_and(|(t, _)| !scope.accepts(t.id))
        {
            self.suspend(now);
        }
    }

    fn frame(&mut self, now: Instant) -> Option<(Tip, f32)> {
        let (tip, start) = self.shown.as_ref()?;
        let progress = |from, to: Instant| {
            (to.saturating_duration_since(from).as_secs_f32() / FADE.as_secs_f32()).min(1.)
        };
        // An interrupted fade-in must exit at its current opacity. Starting
        // at full opacity flashes the tip on quick passes between controls.
        let alpha = match self.hidden {
            Some(exit) => progress(*start, exit) * (1. - progress(exit, now)),
            None => progress(*start, now),
        };
        if alpha == 0. && self.hidden.is_some() {
            self.shown = None;
            return None;
        }
        Some((tip.clone(), alpha))
    }
}

#[cfg(windows)]
pub(super) mod popup;

#[derive(Default)]
pub(super) struct Tips(Rc<RefCell<State>>, #[cfg(windows)] popup::Bridge);
impl Tips {
    pub(super) fn terminal_link(
        &self,
        pane: Uuid,
        hint: &'static str,
    ) -> impl FnOnce(gpui::Bounds<Pixels>, SharedString) + 'static {
        let state = self.0.clone();
        move |bounds, title| {
            state.borrow_mut().candidate = Some(Tip {
                id: ChromeControl::TerminalLink(pane),
                bounds,
                title,
                shortcut: hint.into(),
            });
        }
    }

    pub(super) fn tick(&self, now: Instant) -> bool {
        self.0.borrow_mut().present(now)
    }
    pub(super) fn interrupt(&self, button: Option<MouseButton>) -> bool {
        let mut state = self.0.borrow_mut();
        if let Some(button) = button {
            if !state.held.contains(&button) {
                state.held.push(button);
            }
        }
        state.dismiss(Instant::now())
    }

    // A client press can become a native caption drag. The system consumes
    // the release in its move loop, so reconcile on the first free move.
    pub(super) fn end_lost_press(&self) -> bool {
        self.0.borrow_mut().end_lost_press()
    }

    pub(super) fn button_held(&self) -> bool {
        !self.0.borrow().held.is_empty()
    }

    pub(super) fn anchor(
        &self,
        id: impl Into<ChromeControl>,
        title: impl Into<SharedString>,
        shortcut: String,
    ) -> gpui::AnyElement {
        self.tracked_anchor(id.into(), title, shortcut, |_, _, _| {})
    }

    // Keep hover, tip ownership and click geometry together even while a
    // floating group changes size or slides under a stationary pointer.
    pub(super) fn tracked_anchor(
        &self,
        id: ChromeControl,
        title: impl Into<SharedString>,
        shortcut: String,
        track: impl FnOnce(bool, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::AnyElement {
        let state = self.0.clone();
        let title = title.into();
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |bounds, hit, w, cx| {
                let contains = move |p| {
                    match id {
                        ChromeControl::RestoreFloating(_) => floating_ui::capsule_contains(bounds, p),
                        ChromeControl::Command(_, AppCommand::CloseTab) => tab_drag::inside_strip(bounds, p),
                        _ => true,
                    }
                };
                let over = hit.is_hovered(w) && contains(w.mouse_position());
                let eligible = w.is_window_active()
                    && (!cfg!(windows) || w.is_window_hovered())
                    && over
                    && !cx.has_active_drag();
                track(eligible, w, cx);
                if eligible {
                    state.borrow_mut().candidate = Some(Tip {
                        id,
                        bounds,
                        title,
                        shortcut: shortcut.into(),
                    });
                }
                // Entering a smaller region within a hovered row does not
                // necessarily change the row's own style or trigger a redraw.
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, _| {
                    if phase.capture() && (hit.is_hovered(w) && contains(e.position)) != over {
                        w.refresh();
                    }
                });
            },
        )
        .absolute()
        .inset_0()
        .into_any_element()
    }

    #[cfg(windows)]
    pub(super) fn has_frame(&self) -> bool {
        self.0.borrow().shown.is_some()
    }

    #[cfg(windows)]
    pub(super) fn close_popup(&self, cx: &mut gpui::App) {
        self.1.close(cx);
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn popup_probe(
        &self,
        window: &Window,
        theme: ThemeColors,
        cx: &gpui::App,
    ) -> Option<(isize, [i32; 4])> {
        let state = self.0.borrow();
        let tip = &state.shown.as_ref().expect("tip is visible").0;
        let screen = popup::Screen::read(window, cx).expect("workspace monitor");
        let placed = Placement::new(tip, measure_tip(tip, window, theme), screen.work);
        let size = window.viewport_size();
        let outside = placed.outside([0., 0., size.width.into(), size.height.into()]);
        let hwnd = self.1.hwnd();
        assert_eq!(hwnd.is_some(), outside, "unexpected tip window at {placed:?}");
        hwnd.map(|handle| (handle, screen.physical_bounds(placed)))
    }

    // Paint last, after all the visible controls have registered their bounds.
    pub(super) fn layer<V: 'static>(
        &self,
        w: &Window,
        theme: ThemeColors,
        scope: Scope,
        _cx: &mut Context<V>,
    ) -> impl IntoElement {
        let state = self.0.clone();
        let scope = if w.is_window_active() { scope } else { Scope::Blocked };
        let now = Instant::now();
        state.borrow_mut().restrict(scope, now);
        let frame = state.borrow_mut().frame(now);
        let mut inline = None;
        #[cfg(windows)]
        let mut popup = None;
        if let Some((tip, alpha)) = frame {
            if alpha < 1. {
                w.request_animation_frame();
            }
            let natural = measure_tip(&tip, w, theme);
            let viewport = [0., 0., w.viewport_size().width.into(), w.viewport_size().height.into()];
            let mut placement = Placement::new(&tip, natural, viewport);
            #[cfg(windows)]
            if let Some(screen) = popup::Screen::read(w, _cx).filter(|_| !self.1.failed()) {
                let projected = Placement::new(&tip, natural, screen.work);
                if projected.outside(viewport) {
                    popup = Some(screen.frame(tip.clone(), theme, projected, alpha));
                }
                placement = projected;
            }
            inline = Some((tip, alpha, placement));
        }
        #[cfg(windows)]
        {
            if inline.is_none() {
                self.1.end_hover();
            }
            if popup.is_some() {
                inline = None;
            }
            self.1.request(popup, _cx);
        }
        let owner = _cx.weak_entity();
        let press = state.clone();
        let pointer = state.clone();
        let release = state.clone();
        let scroll = state.clone();
        div()
            .absolute()
            .inset_0()
            .when_some(inline, |d, (tip, alpha, placement)| {
                d.child(draw(tip, alpha, placement, theme))
            })
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |_, _, w, cx| {
                        let mut tips = state.borrow_mut();
                        let candidate = tips.candidate.take().filter(|t| scope.accepts(t.id));
                        let now = Instant::now();
                        if !w.is_window_active() {
                            tips.held.clear();
                        }
                        let before = tips.pending;
                        if scope != Scope::Blocked && tips.update(candidate, now) {
                            w.request_animation_frame();
                        }
                        // Agents has no terminal frame timer. Wake its owner once at
                        // the exact hover deadline, even if the pointer stays still.
                        if scope == Scope::Agents && before != tips.pending {
                            if let Some(deadline) = tips.pending {
                                let weak = Rc::downgrade(&state);
                                cx.spawn(async move |cx| {
                                    cx.background_executor().timer(deadline.saturating_duration_since(Instant::now())).await;
                                    let Some(state) = weak.upgrade() else { return };
                                    if state.borrow().pending != Some(deadline) { return; }
                                    if state.borrow_mut().present(Instant::now().max(deadline)) {
                                        let _ = owner.update(cx, |_, cx| cx.notify());
                                    }
                                }).detach();
                            }
                        }
                        if scope == Scope::Agents {
                            // Inputs and floating panels can consume the bubbling
                            // move after native capture ends. Reconcile before
                            // children handle the event, as in Terminal.
                            w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, _| {
                                if phase.capture() && e.pressed_button.is_none() {
                                    if pointer.borrow_mut().end_lost_press() { w.refresh(); }
                                }
                            });
                            w.on_mouse_event(move |e: &gpui::MouseDownEvent, phase, w, _| {
                                if phase.capture() {
                                    let mut state = press.borrow_mut();
                                    if !state.held.contains(&e.button) {
                                        state.held.push(e.button);
                                    }
                                    if state.dismiss(Instant::now()) { w.refresh(); }
                                }
                            });
                        }
                        w.on_mouse_event(move |e: &MouseUpEvent, phase, w, _| {
                            if phase.capture() && release.borrow_mut().release(e.button, e.position)
                            {
                                // Re-evaluate hover under a stationary pointer after a drag.
                                w.refresh();
                            }
                        });
                        w.on_mouse_event(move |_: &gpui::ScrollWheelEvent, phase, w, _| {
                            if phase.capture() && scroll.borrow_mut().dismiss(Instant::now()) {
                                w.refresh();
                            }
                        });
                    },
                )
                .absolute()
                .inset_0(),
            )
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn visible(&self) -> Option<AppCommand> {
        match self.visible_control()? {
            ChromeControl::Command(_, command) => Some(command),
            ChromeControl::ActivityClose(..) => Some(AppCommand::ClosePane),
            _ => None,
        }
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn visible_key(&self) -> Option<String> {
        self.0.borrow().shown.as_ref().map(|(tip, _)| tip.shortcut.to_string())
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn visible_title(&self) -> Option<String> {
        self.0.borrow().shown.as_ref().map(|(tip, _)| tip.title.to_string())
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn visible_control(&self) -> Option<ChromeControl> {
        self.0.borrow().shown.as_ref().map(|(tip, _)| tip.id)
    }
}

fn vertical_origin(top: f32, bottom: f32, height: f32, prefer_above: bool, tip_height: f32) -> f32 {
    let above = top - 5. - tip_height;
    let below = bottom + 5.;
    if (prefer_above && above >= 0.) || below + tip_height > height {
        above.max(0.)
    } else {
        below
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Placement {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    truncated: bool,
}

impl Placement {
    // All coordinates are in points relative to the workspace's client origin.
    // The monitor work area can extend in any direction past that origin.
    fn new(tip: &Tip, natural: f32, [left, top, right, bottom]: [f32; 4]) -> Self {
        let link = matches!(tip.id, ChromeControl::TerminalLink(_));
        let height = if tip.is_quota() {
            agents::card_height(&tip.title)
        } else if link { 38. } else { 28. };
        let mut available = (right - left - 8.).max(0.);
        if link {
            available = available.min(480.);
        }
        let width = ((natural / 2.).ceil() * 2.).min(available);
        let anchor = tip.anchor_bounds();
        let x = (f32::from(anchor.center().x) - width / 2.)
            .round()
            .min(right - width - 4.)
            .max(left + 4.);
        let y = top + vertical_origin(
            f32::from(anchor.top()) - top,
            f32::from(anchor.bottom()) - top,
            bottom - top,
            tip.id.above(),
            height,
        );
        Self { x, y: y.round(), width, height, truncated: natural > available }
    }

    #[cfg(any(windows, test))]
    fn outside(self, [left, top, right, bottom]: [f32; 4]) -> bool {
        self.x < left || self.y < top || self.x + self.width > right || self.y + self.height > bottom
    }
}

fn measure_tip(tip: &Tip, w: &Window, theme: ThemeColors) -> f32 {
    let measure = |s: &SharedString, size: f32, weight| {
        let mut font = w.text_style().font();
        font.weight = weight;
        let run = gpui::TextRun {
            len: s.len(),
            font,
            color: theme.secondary,
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        f32::from(
            w.text_system()
                .shape_line(s.clone(), px(size), &[run], None)
                .width,
        )
    };
    if tip.is_quota() {
        return 20. + agents::lines(&tip.title).map(|(text, size, weight, _)| {
            measure(&text.to_owned().into(), size, weight)
        }).fold(0., f32::max);
    }
    let title = measure(&tip.title, 11., FontWeight::NORMAL);
    if matches!(tip.id, ChromeControl::TerminalLink(_)) {
        return 20. + title.max(measure(&tip.shortcut, 11., FontWeight::NORMAL));
    }
    let key = !tip.shortcut.is_empty();
    title + if key {
        10. + 7. + measure(&tip.shortcut, 10., FontWeight::MEDIUM) + 10. + 6.5
    } else {
        20.
    }
}

fn draw(tip: Tip, alpha: f32, placement: Placement, theme: ThemeColors) -> gpui::Div {
    let Placement { x, y, width, height, truncated } = placement;
    let key = !tip.shortcut.is_empty();
    let mut theme = theme;
    if matches!(tip.id, ChromeControl::Agent(_) | ChromeControl::AgentQuota(_)) {
        theme.raised_surface = gpui::rgb(if theme.dark { 0x2c2c2e } else { 0xfbfbfb }).into();
        theme.secondary = gpui::rgb(if theme.dark { 0xa3a3a5 } else { 0x6e6e70 }).into();
    }
    let panel = div()
        .absolute()
        .left(px(x))
        .top(px(y.round()))
        .w(px(width))
        .h(px(height))
        .rounded(px(6.))
        .bg(theme.raised_surface)
        .border(px(0.5))
        .border_color(hsla(0., 0., 0., 0.1))
        .shadow_sm()
        .opacity(alpha)
        .flex()
        .justify_center()
        .text_color(theme.secondary)
        .text_size(px(11.))
        .line_height(px(14.))
        .whitespace_nowrap();
    if tip.is_quota() {
        return agents::card(panel, &tip.title, theme);
    }
    if matches!(tip.id, ChromeControl::TerminalLink(_)) {
        return panel.flex_col().px(px(8.))
            .child(div().truncate().text_color(theme.foreground).child(tip.title))
            .child(div().truncate().child(tip.shortcut));
    }
    panel.items_center()
        .gap(px(7.))
        .when(key, |d| d.pl(px(3.5)))
        .map(|row| {
            if truncated {
                // A long working directory must leave room for the key label.
                row.px(px(8.))
                    .child(div().min_w_0().truncate().child(tip.title))
            } else {
                row.child(tip.title)
            }
        })
        .when(key, |d| {
            d.child(
                div()
                    .flex()
                    .items_center()
                    .flex_shrink_0()
                    .h(px(17.))
                    .px(px(4.))
                    .rounded(px(4.5))
                    .border_1()
                    .border_color(theme.secondary.opacity(0.22))
                    .text_size(px(10.))
                    .font_weight(FontWeight::MEDIUM)
                    .child(tip.shortcut),
            )
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screen_margin_applies_only_at_the_monitor_edge() {
        let mut tip = sample(AppCommand::ClosePane);
        tip.bounds = gpui::Bounds::new(gpui::point(px(1237.), px(93.)), gpui::size(px(22.), px(22.)));
        let viewport = [0., 0., 1280., 800.];
        let right = Placement::new(&tip, 77., [-200., -50., 1400., 850.]);
        assert_eq!((right.x, right.y, right.width), (1209., 120., 78.));
        assert!(right.outside(viewport));
        let maximized = Placement::new(&tip, 77., viewport);
        assert_eq!(maximized.x + maximized.width, 1276.);
        assert!(!maximized.outside(viewport));
        tip.id = ChromeControl::FilterHosts;
        tip.bounds.origin = gpui::point(px(14.), px(764.));
        let left = Placement::new(&tip, 120., [-100., -20., 1700., 830.]);
        assert_eq!((left.x, left.y), (-35., 731.));
        assert!(left.outside(viewport));
        let narrow = Placement::new(&tip, 1400., viewport);
        assert!(narrow.truncated && !narrow.outside(viewport));
        assert_eq!((narrow.x, narrow.width), (4., 1272.));
    }

    #[test]
    fn link_tip_keeps_two_lines_inside_the_work_area() {
        let mut tip = sample(AppCommand::ClosePane);
        tip.id = ChromeControl::TerminalLink(Uuid::nil());
        tip.bounds = gpui::Bounds::new(gpui::point(px(975.), px(744.)), gpui::size(px(1.), px(16.)));
        let screen = [0., 0., 1000., 800.];
        let p = Placement::new(&tip, 920., screen);
        assert_eq!((p.x, p.y, p.width, p.height), (516., 701., 480., 38.));
        assert!(p.truncated && !p.outside(screen));
    }

    #[test]
    fn tips_flip_at_the_taskbar_instead_of_the_workspace_edge() {
        let mut tip = sample(AppCommand::ClosePane);
        tip.bounds = gpui::Bounds::new(gpui::point(px(60.), px(765.)), gpui::size(px(22.), px(22.)));
        let work = [-300., -80., 1500., 900.];
        let below = Placement::new(&tip, 96., work);
        assert_eq!(below.y, 792.);
        assert!(below.outside([0., 0., 1280., 800.]));
        assert_eq!(Placement::new(&tip, 96., [-300., -80., 1500., 818.]).y, 732.);
    }

    #[test]
    fn footer_tips_prefer_above_and_flip_at_the_edge() {
        use ChromeControl::*;
        for item in [FilterHosts, ClearFilter, NewSession, AddHost] {
            assert_eq!(vertical_origin(180., 210., 800., item.above(), 28.), 147.);
            assert_eq!(vertical_origin(20., 50., 800., item.above(), 28.), 55.);
        }
        let close = Command(Uuid::nil(), AppCommand::CloseTab);
        assert!(close.shows_press(), "cancelled close presses must restore the working dots");
        assert_eq!(vertical_origin(82., 102., 800., close.above(), 28.), 107.);
        assert_eq!(vertical_origin(760., 780., 800., close.above(), 28.), 727.);
    }

    fn sample(command: AppCommand) -> Tip {
        Tip {
            id: (Uuid::nil(), command).into(),
            bounds: Default::default(),
            title: "Example".into(),
            shortcut: "Ctrl+T".into(),
        }
    }

    #[test]
    fn cold_and_warm_delays_follow_visibility_and_fade() {
        let mut s = State::default();
        let start = Instant::now();
        let tip = sample(AppCommand::NewTab);
        s.update(Some(tip.clone()), start);
        assert!(!s.present(start + INITIAL - Duration::from_millis(1)));
        let show = start + INITIAL;
        assert!(s.present(show));
        assert!((s.frame(show + FADE / 2).unwrap().1 - 0.5).abs() < 0.001);
        let out = show + FADE;
        assert!(s.update(None, out));
        assert!((s.frame(out + FADE / 2).unwrap().1 - 0.5).abs() < 0.001);
        assert!(s.frame(out + FADE).is_none());
        s.update(Some(tip.clone()), out + FADE);
        assert!(s.present(out + FADE + WARM));
        s.dismiss(out + FADE + WARM);
        s.update(None, out + FADE + WARM);
        let late = out + FADE + WARM + RECENT;
        s.update(Some(tip), late);
        assert!(!s.present(late + WARM));
    }

    #[test]
    fn a_visible_tip_switches_immediately_but_repositioning_preserves_its_fade() {
        let mut s = State::default();
        let start = Instant::now();
        let mut first = sample(AppCommand::NewTab);
        s.update(Some(first.clone()), start);
        let show = start + INITIAL;
        assert!(s.present(show));
        let now = show + FADE / 4;
        first.bounds.origin.x = px(6.);
        assert!(s.update(Some(first), now));
        assert!((s.frame(now).unwrap().1 - 0.25).abs() < 0.001);
        let second = sample(AppCommand::SplitRows);
        assert!(s.update(Some(second.clone()), now));
        let (shown, alpha) = s.frame(now).unwrap();
        assert_eq!(shown.id, second.id);
        assert_eq!(alpha, 1.);
        assert!(s.pending.is_none());
    }

    #[test]
    fn interruption_does_not_restart_the_warm_interval() {
        let mut s = State::default();
        let start = Instant::now();
        s.update(Some(sample(AppCommand::NewTab)), start);
        assert!(s.present(start + INITIAL));
        let exit = start + INITIAL + FADE;
        s.update(None, exit);
        s.dismiss(exit + FADE / 2);
        s.update(Some(sample(AppCommand::SplitRows)), exit + RECENT);
        assert!(!s.present(exit + RECENT + WARM));
        assert!(s.present(exit + RECENT + INITIAL));
    }

    #[test]
    fn exiting_during_fade_in_never_brightens_the_tip() {
        let mut s = State::default();
        let start = Instant::now();
        s.update(Some(sample(AppCommand::CloseTab)), start);
        let show = start + INITIAL;
        assert!(s.present(show));
        let exit = show + FADE / 4;
        assert!(s.update(None, exit));
        for (dt, alpha) in [(Duration::ZERO, 0.25), (FADE / 2, 0.125)] {
            assert!((s.frame(exit + dt).unwrap().1 - alpha).abs() < 0.001);
        }
        assert!(s.frame(exit + FADE).is_none());
    }

    #[test]
    fn a_blocking_overlay_cancels_both_pending_and_visible_tips() {
        for visible in [false, true] {
            let mut s = State::default();
            let start = Instant::now();
            let tip = sample(AppCommand::CloseTab);
            s.update(Some(tip.clone()), start);
            if visible {
                assert!(s.present(start + INITIAL));
            }
            s.candidate = Some(tip);
            s.held.push(MouseButton::Left);
            s.restrict(Scope::Blocked, start + INITIAL + FADE);
            assert!(s.owner.is_none() && s.candidate.is_none());
            assert!(!s.present(start + INITIAL * 2));
            assert!(s.frame(start + INITIAL * 2).is_none());
            assert_eq!(s.held, [MouseButton::Left]);
        }
    }

    #[test]
    fn panel_close_and_underlying_pane_close_have_distinct_owners() {
        let mut s = State::default();
        let start = Instant::now();
        let mut tip = sample(AppCommand::ClosePane);
        assert!(!Scope::ActivityPanel.accepts(tip.id));
        s.update(Some(tip.clone()), start);
        assert!(s.present(start + INITIAL));
        s.restrict(Scope::ActivityPanel, start + INITIAL);
        assert!(s.shown.is_none());
        tip.id = ChromeControl::ActivityClose(Uuid::nil(), Uuid::nil(), Uuid::nil());
        assert!(Scope::ActivityPanel.accepts(tip.id));
        s.update(Some(tip), start + INITIAL);
        assert!(s.present(start + INITIAL + WARM));
        s.restrict(Scope::ActivityPanel, start + INITIAL + WARM);
        assert!(s.shown.is_some());
        s.restrict(Scope::Workspace, start + INITIAL + WARM);
        assert!(s.shown.is_none());
    }

    #[test]
    fn tab_close_uses_the_full_hit_area_but_anchors_to_the_circle() {
        let mut tip = sample(AppCommand::CloseTab);
        tip.bounds.size = gpui::size(px(22.), px(22.));
        let anchor = tip.anchor_bounds();
        assert_eq!(anchor.size, gpui::size(px(20.), px(20.)));
        assert_eq!(anchor.center(), tip.bounds.center());
        let edge = gpui::point(px(0.5), px(11.));
        assert!(tip.bounds.contains(&edge) && !anchor.contains(&edge));
        let mut s = State::default();
        let start = Instant::now();
        s.released = Some(edge);
        s.update(Some(tip), start);
        assert!(!s.present(start + INITIAL));
    }

    #[test]
    fn first_frame_after_release_cannot_rearm_the_clicked_control() {
        let mut s = State::default();
        let start = Instant::now();
        let mut tip = sample(AppCommand::SplitRows);
        tip.bounds.size = gpui::size(px(22.), px(22.));
        s.released = Some(gpui::point(px(10.), px(10.)));
        s.update(Some(tip.clone()), start);
        assert!(!s.present(start + INITIAL));
        s.update(None, start + INITIAL);
        s.update(Some(tip), start + INITIAL);
        assert!(s.present(start + INITIAL * 2));
    }

    #[test]
    fn uncaptured_move_recovers_after_native_caption_tracking() {
        let tips = Tips::default();
        tips.interrupt(Some(MouseButton::Left));
        assert!(tips.button_held());
        assert!(tips.end_lost_press());
        assert!(!tips.button_held());
        assert!(!tips.end_lost_press());
        assert!(tips.0.borrow().released.is_none());
    }

    #[test]
    fn hover_waits_for_the_last_button_even_after_a_key_interruption() {
        let tips = Tips::default();
        tips.interrupt(Some(MouseButton::Left));
        tips.interrupt(Some(MouseButton::Middle));
        tips.interrupt(Some(MouseButton::Middle));
        tips.interrupt(None);
        let at = gpui::point(px(25.), px(775.));
        assert!(!tips.0.borrow_mut().release(MouseButton::Left, at));
        assert!(tips.button_held());
        assert!(!tips.0.borrow_mut().release(MouseButton::Right, at));
        assert!(tips.0.borrow_mut().release(MouseButton::Middle, at));
        assert!(!tips.button_held());
    }

    #[test]
    fn pending_tip_follows_layout_but_dismissal_requires_a_fresh_entry() {
        let mut s = State::default();
        let start = Instant::now();
        let mut tip = sample(AppCommand::SplitRows);
        s.update(Some(tip.clone()), start);
        tip.bounds.origin.x = px(24.);
        s.update(Some(tip.clone()), start + INITIAL / 2);
        assert!(s.present(start + INITIAL));
        assert_eq!(s.frame(start + INITIAL).unwrap().0.bounds.origin.x, px(24.));
        s.dismiss(start + INITIAL);
        s.update(Some(tip), start + INITIAL);
        assert!(!s.present(start + INITIAL * 2));
        s.held.push(MouseButton::Left);
        s.update(Some(sample(AppCommand::NewTab)), start + INITIAL * 2);
        assert!(!s.present(start + INITIAL * 3));
    }
}
