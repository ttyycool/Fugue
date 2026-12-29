//! TabTearoffPreview.advance and TabTearoffCard. Only the shape springs.
//! On a reversal the pointer keeps moving and the spring retains its velocity.
use super::Motion;
use crate::theme::ThemeColors;
use gpui::{prelude::*, px};

pub(super) fn surface(
    theme: ThemeColors,
    sidebar: bool,
    t: f32,
    radius: f32,
    tinted: bool,
) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let inset = if sidebar { 0. } else { 1. - t };
            let rect = bounds.inset(px(inset));
            let fill = |window: &mut gpui::Window, band: f32, ink: gpui::Hsla| {
                window.paint_quad(
                    gpui::fill(rect.inset(px(band)), ink).corner_radii(px(radius - band)),
                );
            };
            if !tinted {
                fill(window, 0., theme.selected_tab_surface);
                return;
            }
            let stroke = |ink: gpui::Hsla| {
                if sidebar {
                    theme.border.blend(ink.opacity(t))
                } else {
                    ink
                }
            };
            let outer = stroke(theme.horizontal_tab_stroke_outer);
            let inner = stroke(theme.horizontal_tab_stroke_inner);
            if window.scale_factor() == 1. {
                fill(window, 0., outer.blend(inner.opacity(0.5)));
            } else {
                fill(window, 0., outer);
                fill(window, 0.5, inner);
            }
            fill(window, 1., theme.selected_tab_surface);
        },
    )
    .absolute()
    .inset_0()
}

use std::time::Instant;

#[derive(Clone, Default)]
pub(super) struct Lift {
    pub value: f32,
    velocity: f32,
    target: f32,
    last: Option<Instant>,
}

impl Lift {
    pub fn begin_return(&mut self) {
        self.target = 0.;
    }

    pub fn follow(&mut self, expanded: bool, motion: Motion, now: Instant) -> bool {
        if let Some(last) = self.last {
            let dt = now.saturating_duration_since(last).as_secs_f32().min(0.05);
            let x = self.value - self.target;
            let v = self.velocity;
            // Exact unit-mass solutions for the two Appearance.swift springs.
            let (position, velocity) = match motion {
                Motion::Off => (0., 0.),
                Motion::Snappy => {
                    let k = 800_f32.sqrt();
                    let e = (-k * dt).exp();
                    let d = (v + k * x) * dt;
                    (e * (x + d), e * (v - k * d))
                }
                Motion::Natural => {
                    let a = 28.95_f32 * 0.5;
                    let w = (340. - a * a).sqrt();
                    let (s, c) = (w * dt).sin_cos();
                    let e = (-a * dt).exp();
                    (
                        e * (x * c + (v + a * x) * s / w),
                        e * (v * c - (a * v + 340. * x) * s / w),
                    )
                }
            };
            self.value = self.target + position;
            self.velocity = velocity;
        }
        self.target = if expanded { 1. } else { 0. };
        if motion == Motion::Off
            || ((self.value - self.target).abs() < 0.0001 && self.velocity.abs() < 0.001)
        {
            self.value = self.target;
            self.velocity = 0.;
            self.last = None;
            false
        } else {
            self.last = Some(now);
            true
        }
    }
}

#[derive(Debug)]
pub(super) struct Header {
    pub height: f32,
    pub radius: f32,
    pub padding: f32,
    pub spacing: f32,
    pub reserved: f32,
    pub dots_right: f32,
}

impl Header {
    pub fn at(
        f: f32,
        sidebar: bool,
        compact: bool,
        capsule: f32,
        spacing: f32,
        working: bool,
    ) -> Self {
        let mix = |a: f32, b: f32| a + (b - a) * f;
        let padding = if sidebar || compact {
            mix(10., 12.)
        } else {
            12.
        };
        let spacing = if spacing == 0. { 0. } else { mix(spacing, 8.) };
        let close = if sidebar {
            9.5 * (1. - f) + spacing
        } else {
            0.
        };
        let status = if working {
            (14. + spacing) * (1. - f)
        } else {
            0.
        };
        Self {
            height: mix(capsule, if compact { 22. } else { 30. }),
            radius: mix(capsule * 0.5, 10.),
            padding,
            spacing,
            reserved: close + status,
            dots_right: padding + close,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn mac_springs_preserve_velocity_on_reentry() {
        for motion in [Motion::Natural, Motion::Snappy] {
            let mut lift = Lift::default();
            let start = Instant::now();
            let at = |ms| start + Duration::from_millis(ms);
            assert!(lift.follow(true, motion, start));
            assert!(lift.follow(false, motion, at(50)));
            let x = lift.value;
            assert!((x - motion.progress(0.05, false)).abs() < 0.0001);
            assert!(lift.follow(false, motion, at(60)));
            assert!(lift.value > x, "the card must decelerate before reversing");
            for i in 1..100 {
                lift.follow(false, motion, at(60 + 16 * i));
            }
            assert_eq!((lift.value, lift.velocity, lift.last), (0., 0., None));
        }
    }

    #[test]
    fn suspended_window_caps_delta_and_motion_off_settles_immediately() {
        let mut lift = Lift::default();
        let now = Instant::now();
        lift.follow(true, Motion::Natural, now);
        lift.follow(true, Motion::Natural, now + Duration::from_secs(3));
        assert!((lift.value - Motion::Natural.progress(0.05, false)).abs() < 0.0001);
        assert!(!lift.follow(false, Motion::Off, now + Duration::from_secs(4)));
        assert_eq!(lift.value, 0.);
        assert!(!lift.follow(true, Motion::Off, now + Duration::from_secs(4)));
        assert_eq!(lift.value, 1.);
    }

    #[test]
    fn working_capsules_release_status_room_and_keep_the_header_centered() {
        let row = Header::at(0., true, true, 30., 7., true);
        assert_eq!(
            (row.height, row.reserved, row.dots_right),
            (30., 37.5, 26.5)
        );
        let top = Header::at(0., false, true, 28., 7., true);
        assert_eq!((top.radius, top.reserved, top.dots_right), (14., 21., 10.));
        let card = Header::at(1., false, true, 28., 7., true);
        assert_eq!(
            (card.radius, card.height, card.padding, card.reserved),
            (10., 22., 12., 0.)
        );
        assert_eq!(Header::at(0.5, false, false, 30., 4., true).spacing, 6.);
        assert_eq!(Header::at(1., true, false, 30., 0., false).spacing, 0.);
    }
}
