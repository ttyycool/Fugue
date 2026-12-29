//! Movement and painting of the floating sidebar group (SessionDragging.swift).
use super::*;
use std::time::Duration;

const SETTLE: Duration = Duration::from_millis(300);
const OMEGA: f32 = std::f32::consts::TAU / 0.3;
const DAMPING: f32 = 0.75;

#[derive(Default)]
pub(super) struct Lean {
    last: Option<(f32, Instant)>,
    swing: Option<Swing>,
}
struct Swing {
    start: Instant,
    angle: f32,
    velocity: f32,
    target: f32,
}

// Exact damped spring step, preserving velocity when the pointer reverses.
fn spring(angle: f32, velocity: f32, target: f32, time: f32) -> (f32, f32) {
    let decay = DAMPING * OMEGA;
    let freq = OMEGA * (1. - DAMPING * DAMPING).sqrt();
    let delta = angle - target;
    let (s, c) = (freq * time).sin_cos();
    let envelope = (-decay * time).exp();
    (
        target + envelope * (delta * c + (velocity + decay * delta) * s / freq),
        envelope * (velocity * c - (decay * velocity + OMEGA * OMEGA * delta) * s / freq),
    )
}
impl Lean {
    pub(super) fn update(&mut self, x: f32, now: Instant, animate: bool) {
        let Some((last, previous)) = self.last.replace((x, now)) else {
            return;
        };
        if x == last || now <= previous {
            return;
        }
        let elapsed = (now - previous).as_secs_f32().max(1. / 120.);
        let speed = ((x - last) / elapsed * 0.001).clamp(-3., 3.);
        let old = self
            .swing
            .as_ref()
            .filter(|s| now - s.start < SETTLE)
            .map_or(0., |s| s.target);
        let target = if old == 0. { speed } else { (old + speed) / 2. };
        let (angle, velocity) = self.sample(now, animate);
        self.swing = Some(Swing {
            start: now,
            angle,
            velocity,
            target,
        });
    }
    fn sample(&self, now: Instant, animate: bool) -> (f32, f32) {
        let Some(s) = &self.swing else {
            return (0., 0.);
        };
        let age = now.saturating_duration_since(s.start);
        if !animate {
            return (if age < SETTLE { s.target } else { 0. }, 0.);
        }
        let (angle, velocity) =
            spring(s.angle, s.velocity, s.target, age.min(SETTLE).as_secs_f32());
        if age < SETTLE {
            (angle, velocity)
        } else {
            spring(angle, velocity, 0., (age - SETTLE).as_secs_f32())
        }
    }
    pub(super) fn frame(&mut self, now: Instant, animate: bool, w: &Window) -> f32 {
        let Some(s) = &self.swing else { return 0. };
        if now - s.start
            >= SETTLE
                + if animate {
                    Duration::from_millis(470)
                } else {
                    Duration::ZERO
                }
        {
            self.swing = None;
            return 0.;
        }
        w.request_animation_frame();
        self.sample(now, animate).0.clamp(-3., 3.)
    }
}

/// The group returns to its slot with the same angle it had on mouse-up.
pub(super) struct Landing {
    pub(super) id: Uuid,
    pub(super) start: Instant,
    pub(super) angle: f32,
}
impl Landing {
    pub(super) fn sample(&self, now: Instant) -> Option<f32> {
        let elapsed = now.saturating_duration_since(self.start).as_secs_f32();
        (elapsed < 0.47).then(|| spring(self.angle, 0., 0., elapsed).0)
    }
}

/// GPUI exposes path rotation but no rotation on a Div. Use the same pivot
/// for the card, its row surfaces, glyph baselines and program badges.
#[derive(Copy, Clone, Default)]
pub(in crate::workspace_view) struct Tilt {
    degrees: f32,
    sin: f32,
    width: f32,
    height: f32,
}
impl Tilt {
    pub(super) fn new(degrees: f32, width: f32, height: f32) -> Self {
        Self {
            degrees,
            sin: degrees.to_radians().sin(),
            width,
            height,
        }
    }
    pub(in crate::workspace_view) fn degrees(self) -> f32 {
        self.degrees
    }
    pub(in crate::workspace_view) fn rise(self, distance: f32) -> f32 {
        distance * self.sin
    }
    pub(in crate::workspace_view) fn dx(self, y: f32) -> f32 {
        (0.5 * self.height - y) * self.sin
    }
    // A sub-pixel tail of the spring can outlive the visible tilt. Snap
    // the row as a unit: otherwise one edge of a half-point caption rounds
    // up while the other rounds down and restarts its ticker on landing.
    pub(in crate::workspace_view) fn row_dx(self, y: f32, scale: f32) -> f32 {
        if !self.active() {
            return 0.;
        }
        (self.dx(y) * scale).round() / scale
    }
    pub(in crate::workspace_view) fn pivot_x(self, left: f32) -> f32 {
        0.5 * self.width - left
    }
    pub(in crate::workspace_view) fn dy(self, x: f32) -> f32 {
        -self.pivot_x(x) * self.sin
    }
    pub(in crate::workspace_view) fn active(self) -> bool {
        self.degrees.abs() > 0.01
    }
    pub(in crate::workspace_view) fn plate(
        self,
        theme: crate::theme::ThemeColors,
        selected: Option<f32>,
        lifted: bool,
    ) -> gpui::Div {
        let surface = theme.window_surface.blend(gpui::hsla(0., 0., 0.5, 0.05));
        let rim = gpui::white().opacity(if theme.dark { 0.12 } else { 0.7 });
        let shadow = if theme.dark { 0.4 } else { 0.16 };
        div().absolute().inset_0().child(
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, w, _| {
                    let center = bounds.center();
                    let half_w = f32::from(bounds.size.width) * 0.5;
                    let half_h = f32::from(bounds.size.height) * 0.5;
                    let mut paint =
                        |inset: f32, y: f32, h: f32, r: f32, color: Hsla, stroke: bool| {
                            let right = half_w - inset;
                            let (top, bottom) = (y - half_h, y - half_h + h);
                            let p = |x, y| gpui::point(px(x), px(y));
                            let mut path = if stroke {
                                gpui::PathBuilder::stroke(px(0.5))
                            } else {
                                gpui::PathBuilder::fill()
                            };
                            let k = r * 0.447715;
                            path.move_to(p(-right + r, top));
                            path.line_to(p(right - r, top));
                            path.cubic_bezier_to(
                                p(right, top + r),
                                p(right - k, top),
                                p(right, top + k),
                            );
                            path.line_to(p(right, bottom - r));
                            path.cubic_bezier_to(
                                p(right - r, bottom),
                                p(right, bottom - k),
                                p(right - k, bottom),
                            );
                            path.line_to(p(-right + r, bottom));
                            path.cubic_bezier_to(
                                p(-right, bottom - r),
                                p(-right + k, bottom),
                                p(-right, bottom - k),
                            );
                            path.line_to(p(-right, top + r));
                            path.cubic_bezier_to(
                                p(-right + r, top),
                                p(-right, top + k),
                                p(-right + k, top),
                            );
                            path.close();
                            path.rotate(self.degrees);
                            path.translate(center);
                            if let Ok(path) = path.build() {
                                w.paint_path(path, color);
                            }
                        };
                    if lifted {
                        let height = half_h * 2.;
                        // Approximate the eight-point Gaussian shadow by nested contours.
                        for i in (0..16).rev() {
                            let d = i as f32 + 0.5;
                            let weight = (-(d / 8.).powi(2) / 2.).exp() / 20.;
                            paint(
                                7. - d,
                                2. - d,
                                height + 2. * d,
                                16. + d,
                                gpui::black().opacity(shadow * weight),
                                false,
                            );
                        }
                        paint(7., 0., height, 16., surface, false);
                        paint(7.25, 0.25, height - 0.5, 15.75, rim, true);
                    }
                    if let Some(y) = selected {
                        paint(9., y - 15., 32., 16., gpui::black().opacity(0.07), false);
                        paint(
                            10.,
                            y - 15.,
                            30.,
                            15.,
                            theme.selected_tab_surface.into(),
                            false,
                        );
                    }
                },
            )
            .size_full(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn speed_is_capped_smoothed_and_only_horizontal_changes_restart_settling() {
        let mut lean = Lean::default();
        let t = Instant::now();
        let ms = |n| t + Duration::from_millis(n);
        lean.update(140., t, true);
        lean.update(50., ms(150), true);
        assert!((lean.sample(ms(150), false).0 + 0.6).abs() < 0.001);
        lean.update(170., ms(151), true);
        assert!((lean.sample(ms(151), false).0 - 1.2).abs() < 0.001);
        lean.update(170., ms(440), true);
        assert_eq!(lean.sample(ms(451), false).0, 0.);
        assert!(lean.sample(ms(451), true).0 > 1.);
        assert!(lean.sample(ms(800), true).0.abs() < 0.01);
        lean.update(169., ms(801), true);
        lean.update(168., ms(802), true);
        assert!((lean.sample(ms(802), false).0 + 0.0614).abs() < 0.001);
    }
    #[test]
    fn landing_starts_at_the_displayed_angle_and_finishes_level() {
        let start = Instant::now();
        let landing = Landing {
            id: Uuid::new_v4(),
            start,
            angle: -2.6,
        };
        assert_eq!(landing.sample(start), Some(-2.6));
        assert!((-2.6..0.).contains(&landing.sample(start + Duration::from_millis(90)).unwrap()));
        assert!(
            landing
                .sample(start + Duration::from_millis(420))
                .unwrap()
                .abs()
                < 0.01
        );
        assert!(landing.sample(start + Duration::from_millis(480)).is_none());
    }
    #[test]
    fn settling_preserves_a_half_point_caption_width() {
        for scale in [1., 1.25, 1.5, 2.] {
            for angle in [-3., -0.012, -0.009, 0., 0.009, 0.012, 3.] {
                let tilt = Tilt::new(angle, 240., 58.);
                let shift = tilt.row_dx(42., scale) * scale;
                assert!((shift - shift.round()).abs() < 0.0001);
                assert_eq!((204.5 + shift).round() - (48. + shift).round(), 157.);
                if !tilt.active() {
                    assert_eq!(shift, 0.);
                }
            }
        }
    }

    #[test]
    fn reversing_keeps_position_and_velocity_continuous() {
        let mut lean = Lean::default();
        let t = Instant::now();
        lean.update(0., t, true);
        lean.update(60., t + Duration::from_millis(20), true);
        let now = t + Duration::from_millis(90);
        let before = lean.sample(now, true);
        lean.update(0., now, true);
        assert_eq!(before, lean.sample(now, true));
        let tilt = Tilt::new(3., 240., 58.);
        assert_eq!(tilt.dy(120.), 0.);
        assert_eq!(tilt.dx(29.), 0.);
        assert!(tilt.dy(200.) > 4. && tilt.dy(40.) < -4.);
    }
}
