//! SettingsSwitchButtonStyle in FugueSettingsUI/SettingsPrimitives.swift.
use super::*;
use std::{cell::{Cell, RefCell}, rc::Rc, time::Instant};

pub(super) fn applying_indicator(start: Instant, ink: Hsla, animate: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let phase = if animate {
                (start.elapsed().as_millis() / 80 % 12) as usize
            } else {
                0
            };
            if animate {
                w.request_animation_frame();
            }
            for i in 0..12 {
                let angle = std::f32::consts::TAU * (i + phase) as f32 / 12.;
                let at = |r: f32| {
                    bounds.origin + gpui::point(px(8. + r * angle.sin()), px(8. - r * angle.cos()))
                };
                let mut path = gpui::PathBuilder::stroke(px(1.55));
                path.move_to(at(3.4));
                path.line_to(at(7.8));
                if let Ok(p) = path.build() {
                    w.paint_path(p, ink.opacity(0.16 + 0.075 * i as f32));
                }
            }
        },
    )
    .size(px(16.))
    .flex_shrink_0()
}

const WIDTH: f32 = 36.;
const HEIGHT: f32 = 16.;

fn in_track(x: f32, y: f32) -> bool {
    let r = HEIGHT / 2.;
    let dx = x - x.clamp(r, WIDTH - r);
    dx * dx + (y - r).powi(2) <= r * r
}

// SwiftUI easeOut is the cubic Bézier (0, 0, 0.58, 1). Solve x for time.
pub(super) fn ease_out(time: f32) -> f32 {
    if time <= 0. || time >= 1. {
        return time.clamp(0., 1.);
    }
    let (mut lo, mut hi) = (0., 1.);
    for _ in 0..14 {
        let u = (lo + hi) * 0.5;
        if u * u * (1.74 - 0.74 * u) < time {
            lo = u;
        } else {
            hi = u;
        }
    }
    let u = (lo + hi) * 0.5;
    u * u * (3. - 2. * u)
}

/// Only the control that received the primary down can accept its up.
/// A guide and a separate Settings window never share a pending press.
#[derive(Clone, Default, PartialEq)]
pub(super) struct Buttons(Rc<RefCell<Option<ButtonPress>>>);

#[derive(PartialEq)]
struct ButtonPress {
    key: SharedString,
    inside: bool,
    mounted: bool,
    live: Rc<Cell<bool>>,
}

#[cfg(windows)]
pub(super) fn watch_button_capture(live: &Rc<Cell<bool>>, w: &Window, cx: &mut gpui::App) {
    let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
    let cancelled = crate::chrome::capture_drag(hwnd, live);
    let live = Rc::downgrade(live);
    let window = w.window_handle();
    cx.spawn(async move |cx| {
        // WM_CANCELMODE can be immediately followed by WM_LBUTTONUP.
        // held() checks the token synchronously. Only repaint here,
        // since a new press may already have replaced the old one.
        if cancelled.await.is_ok() && live.upgrade().is_some() {
            let _ = window.update(cx, |_, w, _| w.refresh());
        }
    }).detach();
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum ButtonShape {
    Rectangle,
    Rounded(f32),
    Capsule,
}

impl ButtonShape {
    fn contains(self, bounds: gpui::Bounds<Pixels>, point: gpui::Point<Pixels>) -> bool {
        match self {
            Self::Rectangle => bounds.contains(&point),
            Self::Rounded(radius) => floating_ui::rounded_contains(bounds, point, radius),
            Self::Capsule => floating_ui::capsule_contains(bounds, point),
        }
    }
}

impl Buttons {
    pub(super) fn cancel(&self) {
        self.0.borrow_mut().take();
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn has_active_press(&self) -> bool {
        self.0.borrow().as_ref().is_some_and(|p| p.live.get() && p.inside)
    }

    pub(super) fn held(&self, key: &str) -> Option<bool> {
        self.0
            .borrow()
            .as_ref()
            .filter(|press| press.live.get() && press.key.as_ref() == key)
            .map(|press| press.inside)
    }

    fn press(&self, key: SharedString, inside: bool) {
        self.0.replace(Some(ButtonPress {
            key,
            inside,
            mounted: true,
            live: Rc::new(Cell::new(true)),
        }));
    }

    // A settings refresh can remove the listener that would receive mouse-up.
    // Track the pressed control by identity through the whole body and sheet.
    pub(super) fn layout<T>(&self, build: impl FnOnce() -> T) -> T {
        self.begin_layout();
        let result = build();
        self.finish_layout();
        result
    }

    fn begin_layout(&self) {
        if let Some(press) = self.0.borrow_mut().as_mut() {
            press.mounted = false;
        }
    }

    fn mount(&self, key: &str) {
        if let Some(press) = self.0.borrow_mut().as_mut() {
            if press.key.as_ref() == key {
                press.mounted = true;
            }
        }
    }

    fn finish_layout(&self) {
        self.0.borrow_mut().take_if(|press| !press.mounted);
    }

    fn move_inside(&self, inside: bool) {
        if let Some(press) = self.0.borrow_mut().as_mut() {
            press.inside = inside;
        }
    }

    #[cfg(windows)]
    fn watch_capture(&self, w: &Window, cx: &mut gpui::App) {
        let state = self.0.borrow();
        let Some(press) = state.as_ref() else { return };
        watch_button_capture(&press.live, w, cx);
    }

    /// Use the painted capsule for both ends of a press. In particular, a
    /// destructive action cannot start or finish in a transparent corner.
    pub(super) fn capsule(
        &self,
        key: impl Into<SharedString>,
        live: bool,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        self.target(key.into(), live, ButtonShape::Capsule, activate)
    }

    // One outline controls both paint and tracking, including drag re-entry.
    pub(super) fn target(
        &self,
        key: SharedString,
        live: bool,
        shape: ButtonShape,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let pressed = self.clone();
        let button = div().id(key.clone()).relative();
        let button = match shape {
            ButtonShape::Rectangle => button,
            ButtonShape::Rounded(radius) => button.rounded(px(radius)),
            ButtonShape::Capsule => button.rounded_full(),
        };
        button.when(live, |d| {
            self.mount(&key);
            d.cursor_pointer().child(
                gpui::canvas(
                    |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
                    move |_, hit, w, _| {
                        let id = hit.id;
                        let bounds = hit.bounds;
                        track_press(
                            w,
                            pressed,
                            key,
                            move |point, window| {
                                shape.contains(bounds, point) && id.is_hovered(window)
                            },
                            activate,
                        );
                    },
                )
                .absolute()
                .inset_0(),
            )
        })
    }

    // SettingsCapsuleButtonStyle has no hover fade. A press darkens the
    // fill only while the pointer stays inside the painted capsule.
    pub(super) fn form_button(
        &self,
        key: impl Into<SharedString>,
        live: bool,
        ink: Hsla,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        self.shaped_form_button(key.into(), live, ink, ButtonShape::Capsule, activate)
    }

    pub(super) fn shaped_form_button(
        &self,
        key: SharedString,
        live: bool,
        ink: Hsla,
        shape: ButtonShape,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let fill = self.form_fill(&key, live);
        self.target(key, live, shape, activate)
            .flex()
            .items_center()
            .justify_center()
            .flex_shrink_0()
            .h(px(24.))
            .px(px(10.))
            .text_size(px(13.))
            .text_color(ink)
            .whitespace_nowrap()
            .bg(ink.opacity(fill))
            .when(!live, |d| d.opacity(0.45))
    }

    fn form_fill(&self, key: &str, live: bool) -> f32 {
        let held = self.held(key);
        if !live && held.is_some() {
            self.cancel();
        }
        if live && held == Some(true) { 0.11 } else { 0.055 }
    }

    pub(super) fn card(
        &self,
        key: impl Into<SharedString>,
        opacity: f32,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        self.shaped_card(key.into(), opacity, ButtonShape::Rectangle, activate)
    }

    pub(super) fn shaped_card(
        &self,
        key: SharedString,
        opacity: f32,
        shape: ButtonShape,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let inside = self.held(&key) == Some(true);
        self.target(key, true, shape, activate)
            .when(inside, |d| d.opacity(opacity))
    }
}

#[derive(Default)]
pub(super) struct Controls {
    active: bool,
    motion: bool,
    pub(super) pressed: Buttons,
    page: Option<SettingsTab>,
    tracks: RefCell<HashMap<&'static str, (Tween, Tween)>>,
    more: std::cell::Cell<bool>,
}

struct Tween {
    from: f32,
    to: f32,
    velocity: f32,
    start: Instant,
}

// SwiftUI's spring keeps its velocity when a new value interrupts the animation.
// Return displacement from the target and velocity in track lengths per second.
fn spring(seconds: f32, offset: f32, velocity: f32) -> (f32, f32) {
    let w = std::f32::consts::TAU / 0.22;
    let decay = w * 0.82;
    let wd = (w * w - decay * decay).sqrt();
    let (sin, cos) = (wd * seconds).sin_cos();
    let envelope = (-decay * seconds).exp();
    (
        envelope * (offset * cos + (velocity + decay * offset) * sin / wd),
        envelope * (velocity * cos - (w * w * offset + decay * velocity) * sin / wd),
    )
}
impl Tween {
    fn new(to: f32, now: Instant) -> Self {
        Self {
            from: to,
            to,
            velocity: 0.,
            start: now,
        }
    }
    fn moving(&self) -> bool {
        self.from != self.to || self.velocity != 0.
    }
    fn sample(&mut self, to: f32, now: Instant, enabled: bool, press: bool) -> f32 {
        if !enabled {
            *self = Self::new(to, now);
            return to;
        }
        let elapsed = now.saturating_duration_since(self.start).as_secs_f32();
        let done = !self.moving() || elapsed >= if press { 0.12 } else { 0.32 };
        let (current, velocity) = if done {
            (self.to, 0.)
        } else if press {
            (self.from + (self.to - self.from) * ease_out(elapsed / 0.12), 0.)
        } else {
            let (offset, speed) = spring(elapsed, self.from - self.to, self.velocity);
            (self.to + offset, speed)
        };
        if self.to != to || done {
            self.start = now;
            self.from = current;
            self.velocity = velocity;
            self.to = to;
        }
        current
    }
}
impl Controls {
    pub(super) fn begin(&mut self, window: &Window, page: SettingsTab, motion: Motion) {
        self.active = window.is_window_active();
        self.motion = motion != Motion::Off && !crate::config::reduce_motion();
        if self.page != Some(page) {
            self.tracks.get_mut().clear();
            self.page = Some(page);
            self.pressed.cancel();
        }
        if !self.active {
            self.pressed.cancel();
        }
        self.pressed.begin_layout();
        self.more.set(false);
    }
    pub(super) fn animate(&self, window: &Window) {
        self.pressed.finish_layout();
        if self.more.get() {
            window.request_animation_frame();
        }
    }
    // A new sheet must not animate from the previous host's permission.
    pub(super) fn reset_track(&mut self, key: &'static str) {
        self.tracks.get_mut().remove(key);
        if self.pressed.held(key).is_some() {
            self.pressed.cancel();
        }
    }
    fn progress(&self, key: &'static str, on: bool, enabled: bool) -> (f32, f32) {
        let now = Instant::now();
        let state = if on { 1. } else { 0. };
        let held = self.pressed.held(key);
        if enabled && held.is_some() {
            self.pressed.mount(key);
        }
        if !enabled && held.is_some() {
            self.pressed.cancel();
        }
        let press = if enabled && held == Some(true) {
            1.
        } else {
            0.
        };
        let mut map = self.tracks.borrow_mut();
        let (a, b) = map
            .entry(key)
            .or_insert_with(|| (Tween::new(state, now), Tween::new(0., now)));
        let x = a.sample(state, now, self.motion, false);
        let width = b.sample(press, now, self.motion, true);
        if a.moving() || b.moving() {
            self.more.set(true);
        }
        (x, width)
    }
}
// Register both ends of a press in the same paint, including rapid clicks
// whose mouse-up arrives before GPUI can render a pressed style.
fn track_press(
    w: &mut Window,
    pressed: Buttons,
    key: SharedString,
    inside: impl Fn(gpui::Point<Pixels>, &Window) -> bool + Copy + 'static,
    activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
) {
    let down = pressed.clone();
    let down_key = key.clone();
    w.on_mouse_event(move |e: &gpui::MouseDownEvent, phase, w, _cx| {
        // An unrelated secondary click leaves a held switch alone. A
        // contextual menu cancels the owner explicitly when it opens.
        if phase.capture() && e.button == MouseButton::Left && down.held(&down_key).is_some() {
            down.cancel();
            w.refresh();
        }
        if phase.bubble() && e.button == MouseButton::Left && inside(e.position, w) {
            down.press(down_key.clone(), true);
            #[cfg(windows)]
            down.watch_capture(w, _cx);
            w.refresh();
        }
    });
    let drag = pressed.clone();
    let drag_key = key.clone();
    w.on_mouse_event(move |e: &gpui::MouseMoveEvent, phase, w, _| {
        if !phase.capture() {
            return;
        }
        let Some(held) = drag.held(&drag_key) else {
            return;
        };
        let over = inside(e.position, w);
        if e.pressed_button.is_none() {
            drag.cancel();
        } else if over != held {
            drag.move_inside(over);
        } else {
            return;
        }
        w.refresh();
    });
    w.on_mouse_event(move |e: &gpui::MouseUpEvent, phase, w, cx| {
        if phase.capture() && e.button == MouseButton::Left && pressed.held(&key).is_some() {
            pressed.cancel();
            w.refresh();
            if inside(e.position, w) && w.is_window_active() {
                activate(e, w, cx);
            }
        }
    });
}

impl FugueWorkspace {
    pub(super) fn settings_action(
        &self,
        key: &'static str,
        help: SharedString,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        self.switches
            .pressed
            .card(key, 0.7, activate)
            .when(self.switches.pressed.held(key).is_none(), |d| {
                d.tooltip(move |_, cx| update_notice::detail(help.clone(), t, cx))
            })
    }

    pub(super) fn settings_switch(
        &self,
        key: &'static str,
        on: bool,
        enabled: bool,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        self.tinted_switch(key, on, enabled, t.dark, self.settings_tint(&t), activate)
    }

    pub(super) fn tinted_switch(
        &self,
        key: &'static str,
        on: bool,
        enabled: bool,
        dark: bool,
        accent: Hsla,
        activate: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
    ) -> gpui::Stateful<gpui::Div> {
        let active = self.switches.active;
        let (x, press) = self.switches.progress(key, on, enabled);
        let width = 21. + 2. * press;
        let left = 1.5 + (33. - width) * x;
        let tint = |on_dark, on_light| {
            if dark {
                hsla(0., 0., 1., on_dark)
            } else {
                hsla(0., 0., 0., on_light)
            }
        };
        let off = if !enabled {
            tint(0.14, 0.12)
        } else if !active {
            tint(0.14, 0.11)
        } else {
            tint(0.18, 0.16)
        };
        let accent = if active {
            accent
        } else {
            tint(0.28, 0.22)
        };
        let thumb = if enabled {
            0xffffff
        } else if dark {
            0xadadb5
        } else {
            0xf7f7fa
        };
        let shadow = if dark {
            if enabled { 0.32 } else { 0.18 }
        } else if enabled {
            0.18
        } else {
            0.10
        };
        let pressed = self.switches.pressed.clone();
        let rim = tint(0.08, 0.06);
        let opacity = x.clamp(0., 1.);
        div()
            .id(SharedString::from(format!("switch-{key}")))
            .flex_shrink_0()
            .w(px(WIDTH))
            .h(px(HEIGHT))
            .child(
                gpui::canvas(
                    |mut bounds, w, _| {
                        // Odd-height rows reserve 17 pt for a 16 pt track. Center
                        // after layout so the 0.5 pt offset survives pixel snapping.
                        bounds.origin.y += (bounds.size.height - px(HEIGHT)) * 0.5;
                        bounds.size.height = px(HEIGHT);
                        w.insert_hitbox(bounds, Default::default())
                    },
                    move |_, hit, w, _| {
                        let bounds = hit.bounds;
                        // Layout rounds child divs to pixels. Paint the 1.5 pt inset and
                        // the spring displacement directly so the thumb stays centered.
                        if opacity < 1. {
                            w.paint_quad(gpui::quad(
                                interface_ui::control_edges(bounds),
                                px(8.),
                                off.opacity(1. - opacity),
                                px(0.5),
                                rim.opacity(1. - opacity),
                                Default::default(),
                            ));
                        }
                        if opacity > 0. {
                            w.paint_quad(interface_ui::track_fill(
                                bounds,
                                8.,
                                accent.opacity(opacity * if enabled { 1. } else { 0.45 }),
                            ));
                        }
                        let knob = gpui::Bounds::new(
                            bounds.origin + gpui::point(px(left), px(1.5)),
                            gpui::size(px(width), px(13.)),
                        );
                        w.paint_shadows(
                            knob,
                            px(6.5).into(),
                            &[gpui::BoxShadow {
                                color: hsla(0., 0., 0., shadow),
                                offset: gpui::point(px(0.), px(0.5)),
                                blur_radius: px(1.5),
                                spread_radius: px(0.),
                            }],
                        );
                        w.paint_quad(gpui::quad(
                            interface_ui::control_edges(knob),
                            px(6.5),
                            rgb(thumb),
                            px(0.5),
                            hsla(0., 0., 0., if dark { 0.14 } else { 0.06 }),
                            Default::default(),
                        ));
                        if !enabled {
                            return;
                        }
                        let id = hit.id;
                        let inside = move |position: gpui::Point<gpui::Pixels>, win: &Window| {
                            let d = position - bounds.origin;
                            id.is_hovered(win) && in_track(d.x.into(), d.y.into())
                        };
                        if inside(w.mouse_position(), w) {
                            w.set_cursor_style(gpui::CursorStyle::PointingHand, &hit);
                        }
                        track_press(w, pressed, key.into(), inside, activate);
                    },
                )
                .size_full(),
            )
    }
}

#[test]
fn switch_feedback_and_interruption() {
    let now = Instant::now();
    let mut tween = Tween::new(0., now);
    assert_eq!(tween.sample(1., now, true, true), 0.);
    let mid = tween.sample(1., now + Duration::from_millis(60), true, true);
    assert!((mid - 0.68464).abs() < 0.0002);
    assert_eq!(
        tween.sample(1., now + Duration::from_millis(120), true, true),
        1.
    );
    assert_eq!(tween.sample(0., now, false, false), 0.);
    assert!(spring(0.19, -1., 0.).0 > 0.);
    let mut slide = Tween::new(0., now);
    slide.sample(1., now, true, false);
    let halfway = now + Duration::from_millis(55);
    let x = slide.sample(1., halfway, true, false);
    assert!((0.4..0.9).contains(&x));
    assert_eq!(slide.sample(0., halfway, true, false), x);
    assert_eq!(
        slide.sample(0., now + Duration::from_millis(400), true, false),
        0.
    );
}

#[test]
fn rapid_reversals_keep_velocity_until_motion_is_disabled() {
    let now = Instant::now();
    let at = |ms| now + Duration::from_millis(ms);
    let mut slide = Tween::new(0., now);
    slide.sample(1., now, true, false);
    let before = slide.sample(1., at(49), true, false);
    let turn = slide.sample(0., at(50), true, false);
    let after = slide.sample(0., at(51), true, false);
    assert!(before < turn && turn < after);
    assert!(((after - turn) - (turn - before)).abs() < 0.001);
    let reverse = slide.sample(1., at(95), true, false);
    assert!(slide.sample(1., at(96), true, false) < reverse);
    assert_eq!(slide.sample(0., at(97), false, false), 0.);
    assert!(!slide.moving());
    assert_eq!(slide.sample(0., at(98), true, false), 0.);
    slide.sample(1., at(99), true, false);
    slide.sample(0., at(99), true, false);
    assert!(!slide.moving());
}

#[test]
fn hit_testing_follows_the_track_while_the_thumb_moves() {
    for (x, y) in [
        (0., 0.),
        (1., 2.),
        (35., 15.),
        (36., 0.),
        (18., -0.1),
        (-0.1, 8.),
    ] {
        assert!(!in_track(x, y));
    }
    for (x, y) in [(8., 0.), (0., 8.), (18., 8.), (28., 16.), (35.9, 8.)] {
        assert!(in_track(x, y));
    }
}

#[test]
fn press_progress_is_scoped_and_disabled_controls_cancel_tracking() {
    let controls = Controls::default();
    controls.pressed.press("tabs".into(), true);
    assert_eq!(controls.progress("tabs", false, true), (0., 1.));
    assert_eq!(controls.progress("tint", true, true), (1., 0.));
    controls.pressed.press("tabs".into(), false);
    assert_eq!(controls.progress("tabs", false, true), (0., 0.));
    assert_eq!(controls.progress("tabs", false, false), (0., 0.));
    assert!(controls.pressed.held("tabs").is_none());
}

#[test]
fn press_reversal_starts_from_the_visible_width() {
    let now = Instant::now();
    let mut tween = Tween::new(0., now);
    tween.sample(1., now, true, true);
    let at = now + Duration::from_millis(30);
    let value = tween.sample(0., at, true, true);
    assert!((value - 0.3781).abs() < 0.001);
    assert_eq!(tween.sample(0., at, true, true), value);
    assert_eq!(tween.sample(0., at, false, true), 0.);
}

#[test]
fn dynamic_card_presses_follow_the_id_and_stay_in_their_window() {
    let guide = Buttons::default();
    let settings = Buttons::default();
    guide.press(format!("theme-card-{}", 42).into(), true);
    assert_eq!(guide.held("theme-card-42"), Some(true));
    assert_eq!(settings.held("theme-card-42"), None);
    settings.press("app-icon-1".into(), true);
    let listener = guide.clone();
    listener.press("theme-card-42".into(), false);
    assert_eq!(guide.held("theme-card-42"), Some(false));
    listener.cancel();
    assert_eq!(guide.held("theme-card-42"), None);
    assert_eq!(settings.held("app-icon-1"), Some(true));
}

#[test]
fn settings_refresh_keeps_a_moved_button_but_cancels_a_removed_one() {
    let buttons = Buttons::default();
    let key = "relay-machine-1";
    buttons.press(key.into(), true);
    buttons.begin_layout();
    let _ = buttons.card("relay-machine-2", 0.68, |_, _, _| {});
    let _ = buttons.card(key, 0.68, |_, _, _| {});
    buttons.finish_layout();
    assert_eq!(buttons.held(key), Some(true));

    buttons.begin_layout();
    let _ = buttons.card("relay-machine-2", 0.68, |_, _, _| {});
    buttons.finish_layout();
    assert_eq!(buttons.held(key), None);
    buttons.begin_layout();
    let _ = buttons.card(key, 0.68, |_, _, _| {});
    buttons.finish_layout();
    assert_eq!(buttons.held(key), None);

    buttons.press("disconnect".into(), false);
    buttons.begin_layout();
    let _ = buttons.capsule("disconnect", true, |_, _, _| {});
    buttons.finish_layout();
    assert_eq!(buttons.held("disconnect"), Some(false));
    buttons.begin_layout();
    let _ = buttons.capsule("disconnect", false, |_, _, _| {});
    buttons.finish_layout();
    assert_eq!(buttons.held("disconnect"), None);
}

#[test]
fn workspace_sheet_drops_a_held_eye_when_the_token_is_replaced() {
    let buttons = Buttons::default();
    buttons.press("eye-1".into(), true);
    let draw = |key: &'static str| {
        buttons.layout(|| buttons.card(key, 0.65, |_, _, _| {}))
    };
    let _ = draw("eye-1");
    assert_eq!(buttons.held("eye-1"), Some(true));
    let _ = draw("eye-2");
    assert_eq!(buttons.held("eye-1"), None);
    assert_eq!(buttons.held("eye-2"), None);

    buttons.press("eye-2".into(), false);
    buttons.layout(|| ());
    assert_eq!(buttons.held("eye-2"), None);
}

#[test]
fn server_buttons_cancel_when_disabled_and_fill_only_while_inside() {
    let buttons = Buttons::default();
    let key = "server-retry-connection";
    assert_eq!(buttons.form_fill(key, true), 0.055);
    buttons.press(key.into(), true);
    assert_eq!(buttons.form_fill(key, true), 0.11);
    assert_eq!(buttons.form_fill("server-revert-name", false), 0.055);
    assert_eq!(buttons.held(key), Some(true));
    buttons.press(key.into(), false);
    assert_eq!(buttons.form_fill(key, true), 0.055);
    buttons.press(key.into(), true);
    assert_eq!(buttons.form_fill(key, false), 0.055);
    assert_eq!(buttons.held(key), None);
    assert_eq!(buttons.form_fill(key, true), 0.055);
}

#[test]
fn cancelled_button_press_stays_cancelled_across_pointer_reentry() {
    let buttons = Buttons::default();
    buttons.press("confirm-close".into(), true);
    let live = buttons.0.borrow().as_ref().unwrap().live.clone();
    buttons.move_inside(false);
    assert_eq!(buttons.held("confirm-close"), Some(false));
    live.set(false);
    buttons.move_inside(true);
    assert_eq!(buttons.held("confirm-close"), None);
    buttons.press("confirm-close".into(), true);
    assert_eq!(buttons.held("confirm-close"), Some(true));
    assert!(!live.get());
}

#[test]
fn sheet_buttons_use_their_painted_corner_radius_at_every_scale() {
    for scale in [1., 1.25, 1.5, 2.] {
        let p = |x: f32, y: f32| gpui::point(px((10. + x) * scale), px((9. + y) * scale));
        let bounds = gpui::Bounds::new(p(0., 0.), gpui::size(px(54. * scale), px(24. * scale)));
        let system = ButtonShape::Rounded(6. * scale);
        for x in [3., 51.] {
            for y in [3., 21.] {
                assert!(system.contains(bounds, p(x, y)));
                assert!(!ButtonShape::Capsule.contains(bounds, p(x, y)));
            }
        }
        for shape in [system, ButtonShape::Capsule, ButtonShape::Rounded(7. * scale)] {
            assert!(!shape.contains(bounds, p(1., 1.)));
            assert!(!shape.contains(bounds, p(-1., 12.)));
            assert!(shape.contains(bounds, p(27., 1.)));
            assert!(shape.contains(bounds, p(1., 12.)));
        }
        assert!(ButtonShape::Rectangle.contains(bounds, p(1., 1.)));
    }
}

#[test]
fn close_capsules_exclude_transparent_corners_and_track_reentry() {
    let p = |x, y| gpui::point(px(x), px(y));
    for (width, height) in [(104., 24.), (137., 29.), (13., 13.), (8., 24.)] {
        let rect = gpui::Bounds::new(p(10., 40.), gpui::size(px(width), px(height)));
        assert!(!floating_ui::capsule_contains(rect, p(10., 40.)));
        assert!(!floating_ui::capsule_contains(
            rect,
            p(10. + width, 40. + height)
        ));
        assert!(floating_ui::capsule_contains(rect, rect.center()));
    }
    let buttons = Buttons::default();
    buttons.press("close".into(), true);
    assert_eq!(buttons.held("cancel"), None);
    buttons.press("close".into(), false);
    assert_eq!(buttons.held("close"), Some(false));
    buttons.press("close".into(), true);
    buttons.cancel();
    assert_eq!(buttons.held("close"), None);
}
