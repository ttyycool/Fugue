//! Full screen moves the native title bar into a separate sliding overlay
//! (see WindowControls in WorkspaceView.swift). Never resize the terminal
//! or move the tabs when the pointer reveals the controls.
use super::*;
use crate::config::Motion;
use std::time::Instant;

const HEIGHT: f32 = 28.;

#[derive(Clone, Copy, Default)]
pub(super) struct Bar {
    fullscreen: bool,
    showing: bool,
    start: f32,
    // Hit-test the part of the overlay present in the last painted frame.
    visible: f32,
    since: Option<Instant>,
}

impl Bar {
    fn fraction(&self, now: Instant, motion: Motion) -> f32 {
        let end = if self.showing { 1. } else { 0. };
        let Some(since) = self.since else { return end };
        let elapsed = now.saturating_duration_since(since).as_secs_f32();
        if elapsed >= 0.42 {
            return end;
        }
        self.start + (end - self.start) * motion.progress(elapsed, true).clamp(0., 1.)
    }
    // Multiple native events can precede a paint. Reversing from an
    // extrapolated position would briefly show even an unpainted reveal.
    fn slide_to(&mut self, show: bool, now: Instant) -> bool {
        if self.showing == show {
            return false;
        }
        self.start = self.visible;
        self.since = Some(now);
        self.showing = show;
        true
    }

    fn track(&mut self, y: f32, now: Instant) -> bool {
        let show = if self.showing {
            (0.0..HEIGHT + 5.).contains(&y)
        } else {
            (0.0..=2.).contains(&y)
        };
        self.slide_to(show, now)
    }

    fn pointer(&mut self, y: f32, dragging: bool, now: Instant) -> bool {
        self.fullscreen && !dragging
            && (self.catch_visible(y, now) || self.track(y, now))
    }

    // A press or move can catch a retreating bar anywhere still visible.
    fn catch_visible(&mut self, y: f32, now: Instant) -> bool {
        (0.0..self.visible * HEIGHT).contains(&y) && self.slide_to(true, now)
    }

    // A repaint may follow a drag move without an intervening mouse-up.
    // Reconcile exits and releases here, but only a fresh move can reveal the bar.
    fn reconcile(&mut self, y: f32, captured: bool, now: Instant) {
        if self.showing && !captured {
            self.track(y, now);
        }
    }
}

impl TrafficLights {
    // Listen in capture, even when the bar is completely offscreen. An
    // occluding tab or sidebar button must not mask entry into the top edge.
    // No hitbox here: the hidden bar leaves all clicks to the content.
    fn edge_listener(&self) -> gpui::AnyElement {
        let state = self.bar.clone();
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                // A native press can arrive without an intervening move.
                // Never reveal on a click through the hidden bar.
                if state.get().visible > 0. {
                    let press = state.clone();
                    w.on_mouse_event(move |e: &gpui::MouseDownEvent, phase, w, cx| {
                        if phase.capture() && w.is_fullscreen() && w.is_window_active()
                            && e.button == MouseButton::Left && !cx.has_active_drag()
                        {
                            let mut bar = press.get();
                            if bar.catch_visible(e.position.y.into(), Instant::now()) {
                                press.set(bar);
                                w.refresh();
                            }
                        }
                    });
                }
                w.on_mouse_event(move |e: &gpui::MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() || !w.is_fullscreen() || !w.is_window_active() {
                        return;
                    }
                    let mut bar = state.get();
                    let dragging = e.pressed_button.is_some() || cx.has_active_drag();
                    if bar.pointer(e.position.y.into(), dragging, Instant::now()) {
                        state.set(bar);
                        w.refresh();
                    }
                });
            },
        )
        .absolute()
        .inset_0()
        .into_any_element()
    }

    pub(crate) fn mount(
        &mut self,
        window: &Window,
        origin: (f32, f32),
        controls: WindowControls,
        motion: Motion,
        theme: &ThemeColors,
        on_close: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> Option<gpui::AnyElement> {
        if cfg!(target_os = "macos") {
            return None;
        }
        // A hidden fullscreen bar must still update the native frame.
        self.frame
            .sync_controls(window, theme.dark, controls);
        let fullscreen = window.is_fullscreen();
        if !fullscreen {
            self.align(origin);
        }
        if self.bar.get().fullscreen != fullscreen || controls.blocked() {
            self.reset();
            self.bar.set(Bar { fullscreen, ..Default::default() });
        }
        if fullscreen && controls.blocked() {
            return None;
        }
        let left = cfg!(windows) && !window.is_window_hovered();
        if left {
            self.tiles.pointer_left_window();
            self.foreign_drag.set(None);
        }
        let host = if fullscreen {
            let colors = WindowPalette::new(theme.dark);
            let motion = if crate::config::reduce_motion() {
                Motion::Off
            } else {
                motion
            };
            let listener = self.edge_listener();
            let mut bar = self.bar.get();
            let now = Instant::now();
            // During a captured press, keep the controls available for
            // reentry. A release outside may be the last event we receive.
            let captured = self.pressed.get().is_some() || self.foreign_drag.get().is_some();
            let y = if left { HEIGHT + 5. } else { window.mouse_position().y.into() };
            bar.reconcile(y, captured, now);
            let fraction = bar.fraction(now, motion);
            if fraction != if bar.showing { 1. } else { 0. } {
                window.request_animation_frame();
            } else {
                bar.since = None;
            }
            bar.visible = fraction;
            self.bar.set(bar);
            if fraction <= 0. {
                self.foreign_drag.set(None);
                self.hovered.set(false);
                return Some(listener);
            }
            div()
                .child(listener)
                .absolute()
                .left_0()
                .top(px((fraction - 1.) * HEIGHT))
                .w_full()
                .h(px(HEIGHT))
                .flex()
                .items_start()
                .occlude()
                .bg(colors.surface)
                .border_b_1()
                .border_color(colors.border)
                .pl(px(7.))
                .pt(px(7.))
        } else {
            div().absolute().left(px(origin.0)).top(px(origin.1))
        };
        Some(
            host.child(render_traffic_lights(
                window, self, controls, theme, on_close,
            ))
            .into_any_element(),
        )
    }
}

#[test]
fn top_edge_ignores_drags_and_requires_a_fresh_move_after_reset() {
    let mut bar = Bar::default();
    let now = Instant::now();
    assert!(!bar.pointer(0., false, now));
    bar.fullscreen = true;
    assert!(!bar.pointer(0., true, now));
    assert!(!bar.pointer(3., false, now));
    assert!(bar.pointer(2., false, now));
    assert!(!bar.pointer(HEIGHT + 5., true, now));
    bar.reconcile(HEIGHT + 5., true, now);
    assert!(bar.showing);
    bar.reconcile(HEIGHT + 5., false, now);
    assert_eq!(bar.fraction(now, Motion::Off), 0.);
    bar.reconcile(0., false, now);
    assert!(!bar.showing);
}

#[test]
fn retreating_bar_accepts_reentry_only_inside_the_painted_strip() {
    let now = Instant::now();
    for motion in [Motion::Snappy, Motion::Natural] {
        let mut bar = Bar { fullscreen: true, showing: true, visible: 1., ..Bar::default() };
        assert!(bar.pointer(40., false, now));
        let paint = now + std::time::Duration::from_millis(45);
        bar.visible = bar.fraction(paint, motion);
        assert!(bar.visible > 0.5 && bar.visible < 1.);
        let event = paint + std::time::Duration::from_millis(20);
        assert!(!bar.pointer(bar.visible * HEIGHT, false, event));
        assert!(!bar.pointer(14., true, event));
        assert!(bar.pointer(14., false, event));
        assert_eq!(bar.fraction(event, motion), bar.visible);
        assert_eq!(bar.fraction(event + std::time::Duration::from_secs(1), motion), 1.);
        assert!(!bar.catch_visible(14., event));
    }
}

#[test]
fn press_can_catch_a_visible_bar_but_never_reveal_a_hidden_one() {
    let now = Instant::now();
    let mut bar = Bar { fullscreen: true, ..Bar::default() };
    assert!(!bar.catch_visible(1., now));
    assert!(!bar.pointer(-1., false, now));
    assert!(!bar.pointer(14., false, now));
    bar.visible = 0.75;
    assert!(!bar.catch_visible(22., now));
    assert!(bar.catch_visible(14., now));
    assert_eq!(bar.fraction(now, Motion::Off), 1.);
}

#[test]
fn top_edge_slide_reverses_continuously_and_respects_reduced_motion() {
    use std::time::Duration;
    let mut bar = Bar::default();
    let start = Instant::now();
    let mid = start + Duration::from_millis(63);
    let end = mid + Duration::from_millis(500);
    for style in [Motion::Snappy, Motion::Natural] {
        assert!(!bar.track(7., start));
        assert!(bar.track(1., start));
        assert!(!bar.track(26., mid));
        let f = bar.fraction(mid, style);
        bar.visible = f;
        assert!(f > 0. && f < 1.);
        let exit = mid + Duration::from_millis(50);
        assert!(bar.track(50., exit));
        assert_eq!(bar.fraction(exit, style), f);
        assert_eq!(bar.fraction(end, style), 0.);
        bar = Bar::default();
    }
    bar.track(0., start);
    assert_eq!(bar.fraction(start, Motion::Off), 1.);
    bar.track(50., start);
    assert_eq!(bar.fraction(start, Motion::Off), 0.);
}

#[test]
fn brushing_the_edge_before_a_paint_never_flashes_the_controls() {
    use std::time::Duration;
    let start = Instant::now();
    let exit = start + Duration::from_millis(60);
    for motion in [Motion::Natural, Motion::Snappy, Motion::Off] {
        let mut bar = Bar { fullscreen: true, ..Bar::default() };
        assert!(bar.pointer(1., false, start));
        assert!(bar.fraction(exit, motion) > 0.);
        assert!(bar.pointer(80., false, exit));
        assert_eq!(bar.fraction(exit, motion), 0.);
        assert_eq!(bar.fraction(exit + Duration::from_millis(20), motion), 0.);
        assert!(!bar.catch_visible(1., exit));
        assert!(bar.pointer(1., false, exit));
        assert_eq!(bar.fraction(exit + Duration::from_secs(1), motion), 1.);
    }
}

#[test]
fn release_after_capture_retracts_from_last_paint_even_after_a_delay() {
    use std::time::Duration;
    for motion in [Motion::Natural, Motion::Snappy] {
        let mut bar = Bar { fullscreen: true, ..Bar::default() };
        let start = Instant::now();
        assert!(bar.pointer(0., false, start));
        bar.visible = bar.fraction(start + Duration::from_millis(45), motion);
        let release = start + Duration::from_millis(500);
        bar.reconcile(100., true, release);
        assert!(bar.showing);
        bar.reconcile(100., false, release);
        assert!(!bar.showing);
        assert_eq!(bar.fraction(release, motion), bar.visible);
        assert_eq!(bar.fraction(release + Duration::from_secs(1), motion), 0.);
    }
}
