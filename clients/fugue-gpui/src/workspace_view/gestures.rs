//! Per-pane trackpad handling, matching TrackpadGestures.swift.
use super::*;
use crate::chrome::{wheel_input, WheelGesture};
use crate::config::SidebarSwipe;
use gpui::TouchPhase;
use std::time::Instant;

#[derive(Default)]
pub(super) struct Gesture {
    owner: Option<(Uuid, TabStyle, bool, bool)>,
    last: Option<Instant>,
    horizontal: Option<bool>,
    x: f32,
    y: f32,
    committed: bool,
}
#[derive(Debug, PartialEq)]
enum Action {
    Pass,
    Consume,
    Sidebar(bool),
    Zoom(bool),
}

pub(super) fn terminal_lines(ev: &ScrollWheelEvent, line_h: f32, horizontal: bool) -> f32 {
    match ev.delta {
        // Recover the vertical wheel that GPUI projected onto X for
        // Shift. A real horizontal wheel should never scroll history.
        ScrollDelta::Lines(p) if ev.modifiers.shift && !horizontal && p.y == 0. => p.x,
        ScrollDelta::Lines(p) => p.y,
        ScrollDelta::Pixels(p) => f32::from(p.y) / line_h.max(1.),
    }
}

impl Gesture {
    fn update(
        &mut self,
        id: Uuid,
        ev: &ScrollWheelEvent,
        p: &FuguePreferences,
        now: Instant,
    ) -> Action {
        let m = ev.modifiers;
        let input = wheel_input(ev);
        let zoom = input.gesture == WheelGesture::Pinch;
        let swipe = input.gesture == WheelGesture::Scroll && p.tab_style.is_sidebar()
            && match p.sidebar_swipe {
                SidebarSwipe::Swipe => !m.alt,
                SidebarSwipe::OptionSwipe => m.alt,
                SidebarSwipe::Off => false,
            }
            && !m.control;
        let delta = ev.delta.pixel_delta(px(20.));
        let (x, y) = (f32::from(delta.x), f32::from(delta.y));
        if !p.trackpad_gestures
            || m.platform
            || m.shift
            || (!zoom && !swipe)
            || !x.is_finite()
            || !y.is_finite()
        {
            *self = Self::default();
            // A native magnification has no vertical scroll component,
            // even when the user has disabled pane gestures.
            return if zoom { Action::Consume } else { Action::Pass };
        }
        let owner = Some((id, p.tab_style, zoom, m.alt));
        // The Windows backend supplies only Moved for precision wheel streams.
        if matches!(ev.touch_phase, TouchPhase::Started)
            || self.owner != owner
            || self
                .last
                .is_none_or(|t| now.saturating_duration_since(t) > Duration::from_millis(180))
        {
            *self = Self {
                owner,
                ..Self::default()
            };
        }
        self.last = Some(now);
        self.x += x;
        self.y += y;
        let result = if zoom {
            // Only the touchpad's magnification stream reaches this branch.
            if !self.committed && self.y.abs() >= 45. {
                self.committed = true;
                Action::Zoom(self.y > 0.)
            } else {
                Action::Consume
            }
        } else {
            if self.horizontal.is_none() && self.x.abs().max(self.y.abs()) >= 4. {
                self.horizontal = Some(self.x.abs() > self.y.abs());
            }
            if self.horizontal != Some(true) {
                Action::Pass
            } else if !self.committed && self.x.abs() >= 48. {
                self.committed = true;
                Action::Sidebar((self.x > 0.) == (p.tab_style == TabStyle::Left))
            } else {
                Action::Consume
            }
        };
        if matches!(ev.touch_phase, TouchPhase::Ended) {
            *self = Self::default();
        }
        result
    }
}
impl FugueWorkspace {
    pub(super) fn trackpad(
        &mut self,
        id: Uuid,
        ev: &ScrollWheelEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !window.is_window_active()
            || !self.accepts_pane_header()
            || self.footer.popup.is_some()
            || self.tab_drag.pressed()
            || self.pane_drag.pressed()
            || self.session_headers.moving()
            || self.resizing.is_some()
            || self.selection_drag.is_some()
        {
            self.gesture = Gesture::default();
            if wheel_input(ev).gesture == WheelGesture::Pinch {
                cx.stop_propagation();
                return true;
            }
            return false;
        }
        match self.gesture.update(id, ev, &self.prefs, Instant::now()) {
            Action::Pass => return false,
            Action::Consume => {}
            Action::Sidebar(show) => {
                if self.prefs.sidebar_visible != show {
                    self.execute_command(AppCommand::ToggleSidebar, window, cx);
                }
            }
            Action::Zoom(expand) => {
                if let Some(session) = self.active_session_mut() {
                    if session.active_tab().is_some_and(|tab| tab.presents_pane(id)
                        && expand != (tab.zoomed_pane == Some(id))) {
                        session.set_zoom(id, expand);
                        cx.notify();
                    }
                }
            }
        }
        cx.stop_propagation();
        true
    }
}

#[test]
fn gesture_ownership() {
    let mut p = FuguePreferences {
        tab_style: TabStyle::Left,
        ..Default::default()
    };
    let mut g = Gesture::default();
    let a = Uuid::new_v4();
    let b = Uuid::new_v4();
    let now = Instant::now();
    let mut ev = ScrollWheelEvent {
        delta: ScrollDelta::Pixels(gpui::point(px(28.), px(2.))),
        ..Default::default()
    };
    assert_eq!(g.update(a, &ev, &p, now), Action::Consume);
    assert_eq!(g.update(b, &ev, &p, now), Action::Consume);
    assert_eq!(g.update(b, &ev, &p, now), Action::Sidebar(true));
    assert_eq!(g.update(b, &ev, &p, now), Action::Consume);
    p.tab_style = TabStyle::Right;
    ev.delta = ScrollDelta::Pixels(gpui::point(px(60.), px(0.)));
    assert_eq!(
        g.update(b, &ev, &p, now + Duration::from_secs(1)),
        Action::Sidebar(false)
    );
    p.sidebar_swipe = SidebarSwipe::OptionSwipe;
    assert_eq!(g.update(a, &ev, &p, now), Action::Pass);
    ev.modifiers.alt = true;
    assert_eq!(g.update(a, &ev, &p, now), Action::Sidebar(false));
    ev.modifiers.alt = false;
    ev.modifiers.control = true;
    ev.delta = ScrollDelta::Pixels(gpui::point(px(0.), px(-60.)));
    assert_eq!(g.update(a, &ev, &p, now), Action::Zoom(false));
    assert_eq!(g.update(a, &ev, &p, now), Action::Consume);
    ev.modifiers.control = false;
    ev.modifiers.alt = true;
    assert_eq!(g.update(a, &ev, &p, now), Action::Pass);
    ev.delta = ScrollDelta::Lines(gpui::point(5., 0.));
    assert_eq!(g.update(a, &ev, &p, now), Action::Pass);
    p.trackpad_gestures = false;
    ev.delta = ScrollDelta::Pixels(gpui::point(px(60.), px(0.)));
    assert_eq!(g.update(b, &ev, &p, now), Action::Pass);
}

#[test]
fn mouse_wheel_and_shift_bypass_never_start_a_gesture() {
    let prefs = FuguePreferences { tab_style: TabStyle::Left, ..Default::default() };
    let pane = Uuid::new_v4();
    let mut gesture = Gesture::default();
    let now = Instant::now();
    let mut event = ScrollWheelEvent {
        delta: ScrollDelta::Lines(gpui::point(0., -3.)),
        modifiers: gpui::Modifiers { control: true, ..Default::default() },
        ..Default::default()
    };
    assert_eq!(gesture.update(pane, &event, &prefs, now), Action::Pass);
    assert_eq!(terminal_lines(&event, 16., false), -3.);
    event.modifiers = Default::default();
    event.delta = ScrollDelta::Lines(gpui::point(3., 0.));
    assert_eq!(gesture.update(pane, &event, &prefs, now), Action::Pass);
    event.modifiers.shift = true;
    assert_eq!(gesture.update(pane, &event, &prefs, now), Action::Pass);
    assert_eq!(terminal_lines(&event, 16., false), 3.);
    assert_eq!(terminal_lines(&event, 16., true), 0.);
}

#[test]
fn direction_locks_until_end_and_sidebar_changes_discard_accumulated_travel() {
    let mut prefs = FuguePreferences { tab_style: TabStyle::Left, ..Default::default() };
    let pane = Uuid::new_v4();
    let mut gesture = Gesture::default();
    let now = Instant::now();
    let mut motion = |p: &FuguePreferences, x, y, touch_phase| {
        gesture.update(pane, &ScrollWheelEvent {
            delta: ScrollDelta::Pixels(gpui::point(px(x), px(y))),
            touch_phase,
            ..Default::default()
        }, p, now)
    };
    assert_eq!(motion(&prefs, 4., 4., TouchPhase::Started), Action::Pass);
    assert_eq!(motion(&prefs, 60., 0., TouchPhase::Ended), Action::Pass);
    assert_eq!(motion(&prefs, 30., 1., TouchPhase::Moved), Action::Consume);
    prefs.tab_style = TabStyle::Right;
    assert_eq!(motion(&prefs, 18., 1., TouchPhase::Moved), Action::Consume);
    assert_eq!(motion(&prefs, 30., 1., TouchPhase::Moved), Action::Sidebar(false));
    assert_eq!(motion(&prefs, -99., 1., TouchPhase::Ended), Action::Consume);
    assert_eq!(motion(&prefs, -48., 0., TouchPhase::Started), Action::Sidebar(true));
}
