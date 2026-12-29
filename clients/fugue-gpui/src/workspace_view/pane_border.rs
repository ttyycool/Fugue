//! Active pane stroke. Measure the actual GPUI pane in prepaint, then draw in
//! the appropriate layer without changing layout, clipping input or resizing the PTY.
use super::*;
use crate::palette_options::{Behavior, BorderColor, BorderTransition as Transition};
use std::{cell::RefCell, rc::Rc, time::Instant};

const FADE_SECONDS: f32 = 0.16;
#[derive(Clone, Copy, Debug)]
struct Frame {
    id: Uuid,
    floating: bool,
    // x, y, width, height, then the four independent corner radii.
    geometry: [f32; 8],
    alpha: f32,
}
impl Frame {
    fn belongs_to(&self, layer: Option<&[Uuid]>) -> bool {
        match layer {
            None => !self.floating,
            Some(ids) => self.floating && ids.contains(&self.id),
        }
    }

    fn draw(self, window: &mut Window, color: Hsla) {
        let [x, y, w, h, tl, tr, bl, br] = self.geometry;
        if self.alpha <= 0. || w < 4. || h < 4. {
            return;
        }
        let bounds = gpui::Bounds::new(gpui::point(px(x), px(y)), gpui::size(px(w), px(h)));
        let limit = w.min(h) * 0.5;
        let radius = |r: f32| px(r.clamp(0., limit));
        let corners = gpui::Corners {
            top_left: radius(tl),
            top_right: radius(tr),
            bottom_left: radius(bl),
            bottom_right: radius(br),
        };
        window.paint_quad(
            gpui::outline(
                bounds,
                color.opacity(self.alpha),
                gpui::BorderStyle::default(),
            )
            .border_widths(px(2.))
            .corner_radii(corners),
        );
    }
}

fn fade(t: f32) -> f32 {
    crate::config::Motion::ease_in_out(t)
}

// Exact solution for .spring(response: 0.22, dampingFraction: 0.86).
// Preserve velocity across interruptions and integrate independently of frame rate.
fn spring(x: f32, v: f32, target: f32, dt: f32) -> (f32, f32) {
    let omega = std::f32::consts::TAU / 0.22;
    let a = 0.86 * omega;
    let b = (omega * omega - a * a).sqrt();
    let (sin, cos) = (b * dt).sin_cos();
    let decay = (-a * dt).exp();
    let d = x - target;
    (
        target + decay * (d * cos + (v + a * d) * sin / b),
        decay * (v * cos - (v * a + d * omega * omega) * sin / b),
    )
}

#[derive(Default)]
struct Animation {
    current: Option<Frame>,
    outgoing: Vec<(Frame, Instant)>,
    fade_start: Option<(Instant, f32)>,
    velocity: [f32; 8],
    moving: bool,
    last: Option<Instant>,
    mode: Transition,
}
impl Animation {
    fn advance(&mut self, mut target: Frame, mode: Transition, now: Instant) -> bool {
        let dt = self
            .last
            .replace(now)
            .map_or(0., |t| now.saturating_duration_since(t).as_secs_f32());
        if self.mode != mode || mode == Transition::Off || self.current.is_none() {
            self.mode = mode;
            self.velocity = [0.; 8];
            self.moving = false;
            self.outgoing.clear();
            self.fade_start = None;
            self.current = Some(target);
            return false;
        }
        let mut old = self.current.unwrap();
        let mut running = false;
        if mode == Transition::Fade {
            self.outgoing
                .retain(|(_, start)| now.duration_since(*start).as_secs_f32() < FADE_SECONDS);
            if old.id != target.id {
                // Focus can change again before the previous fade was painted.
                // Both sides of the crossfade must sample the same instant.
                if let Some((start, initial)) = self.fade_start {
                    let elapsed = now.saturating_duration_since(start).as_secs_f32();
                    old.alpha = initial + (1. - initial) * fade(elapsed / FADE_SECONDS);
                }
                if old.alpha > 0. {
                    self.outgoing.push((old, now));
                }
                let mut initial = 0.;
                if let Some(i) = self.outgoing.iter().position(|(s, _)| s.id == target.id) {
                    let (s, start) = self.outgoing.swap_remove(i);
                    initial = s.alpha
                        * (1. - fade(now.duration_since(start).as_secs_f32() / FADE_SECONDS));
                }
                self.fade_start = Some((now, initial));
            }
            if let Some((start, initial)) = self.fade_start {
                let t = now.duration_since(start).as_secs_f32() / FADE_SECONDS;
                if t >= 1. {
                    self.fade_start = None;
                } else {
                    target.alpha = initial + (1. - initial) * fade(t);
                    running = true;
                }
            }
            running |= !self.outgoing.is_empty();
        } else {
            // After a long idle period the first frame starts at the old position.
            let dt = if self.moving { dt } else { 0. };
            for ((x, &last), v) in target
                .geometry
                .iter_mut()
                .zip(&old.geometry)
                .zip(&mut self.velocity)
            {
                let (next, velocity) = spring(last, *v, *x, dt);
                if (next - *x).abs() > 0.02 || velocity.abs() > 0.25 {
                    running = true;
                    *x = next;
                    *v = velocity;
                } else {
                    *v = 0.;
                }
            }
        }
        self.moving = running;
        self.current = Some(target);
        running
    }
    fn frames(&self) -> impl Iterator<Item = Frame> + '_ {
        let now = self.last;
        self.outgoing
            .iter()
            .map(move |(s, start)| {
                let t = now.unwrap().duration_since(*start).as_secs_f32() / FADE_SECONDS;
                Frame {
                    alpha: s.alpha * (1. - fade(t)),
                    ..*s
                }
            })
            .chain(self.current)
    }
}

fn color(p: Behavior, t: &crate::theme::ThemeColors, active: bool) -> Hsla {
    let c: Hsla = match p.border_color {
        BorderColor::Accent => rgb(if t.dark { 0x0a84ff } else { 0x007aff }).into(),
        BorderColor::Cursor => t.cursor,
        BorderColor::Foreground => t.foreground,
        BorderColor::Custom => rgb(p.custom_rgb).into(),
    };
    c.opacity(p.border_opacity * if active { 1. } else { 0.45 })
}

#[derive(Default)]
pub(super) struct Ring {
    motion: Rc<RefCell<Animation>>,
    tab: Option<Uuid>,
    mode: Transition,
    stroke: Option<Hsla>,
    #[cfg(feature = "visual-tests")]
    trace: Rc<RefCell<Vec<(f32, f32)>>>,
}
impl Ring {
    #[cfg(feature = "visual-tests")]
    pub(super) fn take_samples(&self) -> Vec<(f32, f32)> {
        std::mem::take(&mut *self.trace.borrow_mut())
    }
    pub(super) fn begin(
        &mut self,
        p: &FuguePreferences,
        t: &crate::theme::ThemeColors,
        active: bool,
        tab: Option<Uuid>,
    ) {
        // WorkspaceView keys the canvas by tab.id. Focus moves inside a
        // split animate, but another tab never inherits its ring or velocity.
        if self.tab != tab {
            self.tab = tab;
            self.motion = Default::default();
        }
        if !p.highlight_active_pane {
            if self.stroke.take().is_some() {
                self.motion = Default::default();
            }
            return;
        }
        self.stroke = Some(color(p.behavior, t, active));
        self.mode = if p.motion == Motion::Off || crate::config::reduce_motion() {
            Transition::Off
        } else {
            p.behavior.border_transition
        };
    }
    pub(super) fn measure(&self, id: Uuid, floating: bool, radii: [f32; 4]) -> impl IntoElement {
        let state = self.motion.clone();
        let mode = self.mode;
        gpui::canvas(
            move |bounds, window, _| {
                let [tl, tr, bl, br] = radii;
                let b = bounds.dilate(px(1.));
                let geometry = [
                    b.origin.x.into(),
                    b.origin.y.into(),
                    b.size.width.into(),
                    b.size.height.into(),
                    tl,
                    tr,
                    bl,
                    br,
                ];
                if state.borrow_mut().advance(
                    Frame {
                        id,
                        floating,
                        geometry,
                        alpha: 1.,
                    },
                    mode,
                    Instant::now(),
                ) {
                    window.request_animation_frame();
                }
            },
            |_, _, _, _| (),
        )
        .absolute()
        .inset_0()
    }
    pub(super) fn overlay(&self, layer: Option<Vec<Uuid>>) -> Option<impl IntoElement> {
        let color = self.stroke?;
        #[cfg(feature = "visual-tests")]
        let trace = self.trace.clone();
        let state = self.motion.clone();
        Some(
            gpui::canvas(
                |_, _, _| (),
                move |_, _, window, _| {
                    for stroke in state.borrow().frames().filter(|s| s.belongs_to(layer.as_deref())) {
                        #[cfg(feature = "visual-tests")]
                        trace.borrow_mut().push((stroke.geometry[0], stroke.alpha));
                        stroke.draw(window, color);
                    }
                },
            )
            .absolute()
            .inset_0(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn frame(id: u128, x: f32) -> Frame {
        Frame {
            id: Uuid::from_u128(id),
            floating: false,
            geometry: [x, 10., 620., 702., 10., 10., 10., 10.],
            alpha: 1.,
        }
    }
    #[test]
    fn ease_in_out_and_reversal() {
        let mut anim = Animation::default();
        let start = Instant::now();
        let stamp = |ms: u64| start + Duration::from_millis(ms);
        let a = frame(1, 0.);
        let b = frame(2, 640.);
        anim.advance(a, Transition::Fade, start);
        anim.advance(b, Transition::Fade, stamp(1));
        assert!(anim.advance(b, Transition::Fade, stamp(81)));
        assert!(anim.frames().all(|f| (f.alpha - 0.5).abs() < 0.001));
        anim.advance(a, Transition::Fade, stamp(81));
        assert_eq!(anim.frames().count(), 2);
        assert!(anim.frames().all(|f| (f.alpha - 0.5).abs() < 0.001));
        assert!(!anim.advance(a, Transition::Fade, stamp(241)));
        assert_eq!(anim.frames().count(), 1);
        assert_eq!(anim.current.unwrap().alpha, 1.);
    }
    #[test]
    fn reversing_focus_between_paints_samples_both_edges_at_the_event_time() {
        let mut anim = Animation::default();
        let now = Instant::now();
        let a = frame(1, 0.);
        let b = frame(2, 640.);
        anim.advance(a, Transition::Fade, now);
        anim.advance(b, Transition::Fade, now);
        // No intervening paint. The second focus change itself samples B.
        anim.advance(a, Transition::Fade, now + Duration::from_millis(80));
        assert_eq!(anim.frames().count(), 2);
        assert!(anim.frames().all(|f| (f.alpha - 0.5).abs() < 0.001));
        assert!(!anim.advance(a, Transition::Fade, now + Duration::from_millis(245)));
        assert_eq!(anim.frames().count(), 1);
    }

    #[test]
    fn switching_tabs_discards_the_previous_split_and_its_velocity() {
        let mut prefs = FuguePreferences::default();
        prefs.highlight_active_pane = true;
        let mut ring = Ring::default();
        let t = FugueTheme::default_dark().colors;
        let tab = Some(Uuid::from_u128(10));
        let now = Instant::now();
        for mode in [Transition::Move, Transition::Fade] {
            ring.begin(&prefs, &t, true, tab);
            ring.motion.borrow_mut().advance(frame(1, 0.), mode, now);
            ring.motion.borrow_mut().advance(frame(2, 640.), mode, now);
            ring.begin(&prefs, &t, false, tab);
            assert!(ring.motion.borrow().moving);
            ring.begin(&prefs, &t, true, Some(Uuid::from_u128(11)));
            assert_eq!(ring.motion.borrow().frames().count(), 0);
            let other = frame(3, 107.);
            assert!(!ring.motion.borrow_mut().advance(other, mode, now));
            let stroke = ring.motion.borrow().current.unwrap();
            assert_eq!(stroke.geometry, other.geometry);
            assert_eq!(stroke.alpha, 1.);
        }
    }

    #[test]
    fn floating_highlight_only_paints_in_its_own_group() {
        let base = frame(1, 0.);
        let floating = Frame { floating: true, ..frame(2, 33.) };
        let front = Frame { floating: true, ..frame(3, 44.) };
        assert!(base.belongs_to(None));
        assert!(!floating.belongs_to(None));
        assert!(!base.belongs_to(Some(&[floating.id])));
        assert!(floating.belongs_to(Some(&[Uuid::nil(), floating.id])));
        assert!(!floating.belongs_to(Some(&[front.id])));
    }

    #[test]
    fn spring_after_idle_is_continuous_and_independent_of_frame_rate() {
        let a = frame(1, 0.);
        let b = frame(2, 640.);
        let mut anim = Animation::default();
        let start = Instant::now();
        let stamp = |ms: u64| start + Duration::from_millis(5000 + ms);
        anim.advance(a, Transition::Move, start);
        assert!(anim.advance(b, Transition::Move, stamp(0)));
        assert_eq!(anim.current.unwrap().geometry, a.geometry);
        for i in 1..=6 {
            anim.advance(b, Transition::Move, stamp(10 * i));
        }
        let x = anim.current.unwrap().geometry[0];
        assert!(x > 300. && x < 550.);
        assert!((x - spring(0., 0., 640., 0.06).0).abs() < 0.01);
        let v = anim.velocity;
        anim.advance(a, Transition::Move, stamp(60));
        assert_eq!(anim.current.unwrap().geometry[0], x);
        assert!((anim.velocity[0] - v[0]).abs() < 0.01);
        assert!(!anim.advance(a, Transition::Move, stamp(1000)));
        assert_eq!(anim.current.unwrap().geometry, a.geometry);
        assert!(!anim.advance(b, Transition::Off, stamp(1001)));
        assert_eq!(anim.current.unwrap().geometry, b.geometry);
    }
    #[test]
    fn shared_preferences_colors_opacity_and_motion() {
        let mut prefs = FuguePreferences::default();
        let t = FugueTheme::default_dark().colors;
        let mut p: Behavior = serde_json::from_str(r#"{"horizontal":22}"#).unwrap();
        assert_eq!(p.custom_rgb, 0x4c8bf5);
        assert_eq!(p.border_transition, Transition::Fade);
        p.border_color = BorderColor::Cursor;
        assert_eq!(color(p, &t, true), t.cursor.opacity(0.85));
        p.border_color = BorderColor::Foreground;
        assert_eq!(color(p, &t, false), t.foreground.opacity(0.85 * 0.45));
        p.border_color = BorderColor::Custom;
        p.custom_rgb = 0x5588dd;
        p.border_opacity = 0.074;
        p.normalize();
        assert_eq!(p.border_opacity, 0.15);
        let bytes = serde_json::to_vec(&p).unwrap();
        assert_eq!(serde_json::from_slice::<Behavior>(&bytes).unwrap(), p);
        prefs.behavior = p;
        prefs.highlight_active_pane = true;
        prefs.motion = Motion::Off;
        let mut r = Ring::default();
        r.begin(&prefs, &t, true, Some(Uuid::from_u128(1)));
        assert_eq!(r.mode, Transition::Off);
        assert_eq!(r.stroke, Some(Hsla::from(rgb(0x5588dd)).opacity(0.15)));
    }
}

#[test]
fn palette_follows_pane_preferences() {
    let mut prefs = FuguePreferences {
        language: Language::English,
        ..Default::default()
    };
    let actions = PaneActions::sample();
    let cases = [
        (
            "border on active",
            AppCommand::TogglePaneBorder,
            "Show Border on Active Pane",
            "Hide Border on Active Pane",
        ),
        (
            "focus follows",
            AppCommand::ToggleFocusFollowsMouse,
            "Enable Focus Follows Mouse",
            "Disable Focus Follows Mouse",
        ),
        (
            "autobalance",
            AppCommand::ToggleAutobalance,
            "Disable Autobalance Splits",
            "Enable Autobalance Splits",
        ),
    ];
    for swapped in [false, true] {
        prefs.highlight_active_pane = swapped;
        prefs.behavior.follow_mouse = swapped;
        prefs.behavior.autobalance = !swapped;
        for (query, cmd, before, after) in cases {
            let items = FugueWorkspace::filtered_palette_items(query, &prefs, &actions);
            assert_eq!(items[0].command, cmd);
            assert_eq!(items[0].title, if swapped { after } else { before });
            assert!(!crate::palette_search::keywords(cmd).is_empty());
        }
    }
}
