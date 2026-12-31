//! CursorEffectShader.swift in window coordinates (positive Y points down).
//! Only the moving region is rasterized, then composited by GPUI's D3D atlas.
use gpui::{point, px, size, Bounds, Hsla, Pixels, RenderImage, Window};
use serde::{Deserialize, Serialize};
use std::sync::Arc;
use std::time::{Duration, Instant};
use uuid::Uuid;

#[derive(Default, Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Effect {
    Warp,
    Sweep,
    #[default]
    Comet,
    Blaze,
    Tapered,
    NoTrail,
    Rainbow,
    Gradient,
    Frozen,
}
impl Effect {
    pub const ALL: [Self; 9] = [
        Self::Warp,
        Self::Sweep,
        Self::Comet,
        Self::Blaze,
        Self::Tapered,
        Self::NoTrail,
        Self::Rainbow,
        Self::Gradient,
        Self::Frozen,
    ];
    pub fn label(self) -> &'static str {
        match self {
            Self::Warp => "Warp",
            Self::Sweep => "Sweep",
            Self::Comet => "Comet",
            Self::Blaze => "Blaze",
            Self::Tapered => "Blaze Tapered",
            Self::NoTrail => "Blaze No Trail",
            Self::Rainbow => "Rainbow",
            Self::Gradient => "Gradient",
            Self::Frozen => "Frozen",
        }
    }
    fn duration(self) -> f32 {
        match self {
            Self::Warp | Self::Sweep => 0.2,
            Self::Comet => 0.32,
            Self::Rainbow => 0.5,
            Self::Gradient => 0.25,
            _ => 0.3,
        }
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct V(f32, f32);
impl V {
    fn add(self, v: V) -> V {
        V(self.0 + v.0, self.1 + v.1)
    }
    fn sub(self, v: V) -> V {
        V(self.0 - v.0, self.1 - v.1)
    }
    fn mul(self, t: f32) -> V {
        V(self.0 * t, self.1 * t)
    }
    fn dot(self, v: V) -> f32 {
        self.0 * v.0 + self.1 * v.1
    }
    fn len(self) -> f32 {
        self.dot(self).sqrt()
    }
    fn lerp(self, v: V, t: f32) -> V {
        self.add(v.sub(self).mul(t))
    }
    fn rect(self, center: V, half: V) -> f32 {
        let x = (self.0 - center.0).abs() - half.0;
        let y = (self.1 - center.1).abs() - half.1;
        V(x.max(0.), y.max(0.)).len() + x.max(y).min(0.)
    }
    fn polygon(self, corners: &[V]) -> f32 {
        let mut a = *corners.last().unwrap();
        let mut inside = false;
        let mut nearest = f32::MAX;
        for &b in corners {
            let e = b.sub(a);
            let w = self.sub(a);
            let fraction = (w.dot(e) / e.dot(e).max(1e-9)).clamp(0., 1.);
            let diff = w.sub(e.mul(fraction));
            nearest = nearest.min(diff.dot(diff));
            if (a.1 > self.1) != (b.1 > self.1) && self.0 < a.0 + e.0 * w.1 / e.1 {
                inside = !inside
            }
            a = b;
        }
        if inside {
            -nearest.sqrt()
        } else {
            nearest.sqrt()
        }
    }
}

type Rgb = [f32; 3];
fn mix(a: Rgb, b: Rgb, t: f32) -> Rgb {
    std::array::from_fn(|i| a[i] + (b[i] - a[i]) * t)
}
fn smooth(t: f32) -> f32 {
    let v = t.clamp(0., 1.);
    v * v * (3. - 2. * v)
}
fn saturated(c: Rgb, amount: f32) -> Rgb {
    let gray = c[0] * 0.299 + c[1] * 0.587 + c[2] * 0.114;
    mix([gray; 3], c, amount)
}
fn linear(c: Rgb) -> Rgb {
    c.map(|v| {
        if v <= 0.04045 {
            v / 12.92
        } else {
            ((v + 0.055) / 1.055).powf(2.4)
        }
    })
}
fn cubic(t: f32) -> f32 {
    1. - (1. - t).powi(3)
}
fn gradient(t: f32) -> Rgb {
    let colors = [[1., 0.843, 0.], [0.216, 1., 0.58], [0., 0.663, 1.]];
    let p = t.rem_euclid(1.) * 3.;
    let i = p as usize % 3;
    mix(colors[i], colors[(i + 1) % 3], p.fract())
}

#[derive(Clone, Copy)]
struct Sample {
    pane: Uuid,
    center: V,
    half: V,
    cell: (usize, usize),
}
impl Sample {
    fn same_pixels(self, other: Self) -> bool {
        // Compare the painted bounds in device pixels. A fractional layout
        // pass can shift a sibling jump slightly without moving the caret.
        let delta = self.center.sub(self.half).sub(other.center.sub(other.half));
        let size = self.half.sub(other.half).mul(2.);
        [delta.0, delta.1, size.0, size.1]
            .into_iter()
            .all(|x| x.abs() < 0.5)
    }

    fn origin(self) -> V {
        self.center.sub(self.half)
    }

    fn corners(self, sign: V) -> [V; 4] {
        let x = self.half.0 * sign.0;
        let y = self.half.1 * sign.1;
        let tail = V(-x, -y);
        let [a, b] = if sign.0 == sign.1 {
            [V(-x, y), V(x, -y)]
        } else {
            [V(x, -y), V(-x, y)]
        };
        [tail, a, b, V(x, y)].map(|offset| self.center.add(offset))
    }
}
struct Frame {
    effect: Effect,
    from: Sample,
    to: Sample,
    age: f32,
    clock: f32,
    resolution: V,
    color: Rgb,
    accent: Rgb,
    vertices: Vec<V>,
}
impl Frame {
    fn new(
        effect: Effect,
        from: Sample,
        to: Sample,
        age: f32,
        clock: f32,
        resolution: V,
        c: Rgb,
    ) -> Option<Self> {
        // Metal stops Warp a millisecond before its final, collapsed quad.
        if !(0.0..1.0).contains(&age)
            || (effect == Effect::Warp && age >= 1. - 0.001 / effect.duration())
        {
            return None;
        }
        let a = from.center;
        let b = to.center;
        let d = b.sub(a);
        // CursorEffectShader chooses trail corners using the two top left
        // positions. Center displacement can point the other way when a
        // TUI changes from a wide block to a beam or an underline.
        let delta = to.origin().sub(from.origin());
        if d.len() < 0.5
            || match effect {
                Effect::Sweep | Effect::Warp => d.len() <= to.half.1 * 3.,
                Effect::Comet => d.len() < to.half.0 * 3.,
                _ => false,
            }
        {
            return None;
        }
        let mut color = linear(c);
        let mut accent = linear(c.map(|v| v * 0.6));
        let mut vertices = Vec::new();
        match effect {
            Effect::Comet => color = c,
            Effect::Warp => {
                let x = if d.0 == 0. { 0. } else { d.0.signum() };
                let y = if d.1 == 0. { 0. } else { d.1.signum() };
                for V(i, j) in [V(-1., -1.), V(1., -1.), V(1., 1.), V(-1., 1.)] {
                    let dot = i * x + j * y;
                    let time = if i * x > 0. || dot > 0. {
                        0.2
                    } else if dot == 0. {
                        0.6
                    } else {
                        1.
                    };
                    let f = (1. - (1. - (age / time).min(1.)).powi(2)).sqrt();
                    let corner = |sample: Sample| {
                        sample
                            .center
                            .add(V(i * sample.half.0 * 0.9, j * sample.half.1))
                    };
                    vertices.push(corner(from).lerp(corner(to), f))
                }
            }
            Effect::Gradient | Effect::Rainbow => {
                let sign = V(
                    if delta.0 >= 0. { 1. } else { -1. },
                    if delta.1 <= 0. { -1. } else { 1. },
                );
                let [p1, p2, p3, _] = from.corners(sign);
                let [c1, c2, c3, c4] = to.corners(sign);
                let fast = cubic((age * 2.).min(1.));
                vertices = vec![
                    p1.lerp(c1, cubic(age)),
                    p2.lerp(c2, fast),
                    c2,
                    c4,
                    c3,
                    p3.lerp(c3, fast),
                ]
            }
            Effect::Sweep | Effect::Blaze | Effect::Tapered | Effect::Frozen => {
                let width = to.half.0 * 2.;
                let (bottom, top) = if delta.0 * delta.1 < 0. {
                    (width, 0.)
                } else {
                    (0., width)
                };
                let p = to.origin().add(V(bottom, to.half.1 * 2.));
                let q = to.origin().add(V(top, 0.));
                vertices = if effect == Effect::Tapered {
                    // Select the corner facing the old position. Zero on
                    // either axis stays on the leading (left/top) boundary.
                    let tip = to.origin().add(V(
                        if delta.0 < 0. { width } else { 0. },
                        if delta.1 < 0. { to.half.1 * 2. } else { 0. },
                    ));
                    vec![p, tip, q, a]
                } else {
                    // Both rails use the destination width. Their source
                    // endpoints retain the previous cursor's top and bottom.
                    let old_top = from.origin().add(V(top, 0.));
                    let old_bottom = from.origin().add(V(bottom, from.half.1 * 2.));
                    let length = if effect == Effect::Sweep {
                        0.5 * (1. - cubic(age))
                    } else {
                        1.
                    };
                    vec![p, q, q.lerp(old_top, length), p.lerp(old_bottom, length)]
                };
                if effect == Effect::Frozen {
                    color = [0.502, 0.98, 1.];
                    accent = [0., 0., 1.]
                }
                if effect == Effect::Blaze {
                    color = saturated(color, 1.5);
                    accent = saturated(accent, 1.5)
                }
            }
            Effect::NoTrail => {}
        }
        Some(Self {
            effect,
            from,
            to,
            age,
            clock,
            resolution,
            color,
            accent,
            vertices,
        })
    }
    fn sample(&self, p: V) -> (Rgb, f32) {
        let head = self.to.center;
        let from = self.from.center;
        let rect = p.rect(head, self.to.half);
        let unit = self.resolution.1 / 2.;
        let gap = head.sub(from).len();
        let clear = ([0.; 3], 0.);
        match self.effect {
            Effect::Comet => {
                let tail = from.lerp(head, cubic(self.age));
                let axis = head.sub(tail);
                let along = (p.sub(tail).dot(axis) / axis.dot(axis).max(1e-4)).clamp(0., 1.);
                let dist = p.sub(tail.add(axis.mul(along))).len();
                let radius = (self.to.half.1 * 0.84 * (0.2 + 0.8 * along)).max(1.);
                let core = 1. - smooth((dist / radius - 0.35) / 0.65);
                let glow = (-(dist * dist) / (radius * radius * 5.)).exp() * 0.55;
                (
                    mix(self.color, [1.; 3], 0.25 * core),
                    ((core + glow) * along * (1. - self.age)).clamp(0., 1.),
                )
            }
            Effect::Warp | Effect::Sweep => {
                if rect <= 0. {
                    return clear;
                }
                let delta = head.sub(from);
                let sweep = self.effect == Effect::Sweep;
                let straight = delta.0.abs().min(delta.1.abs()) <= unit * 0.001;
                let dist = if sweep && straight {
                    let tail = delta.mul(0.25 * (1. - cubic(self.age)));
                    p.rect(
                        head.sub(tail),
                        self.to.half.add(V(tail.0.abs(), tail.1.abs())),
                    )
                } else {
                    p.polygon(&self.vertices)
                };
                let alpha = if sweep {
                    1. - smooth(dist / 2.)
                } else if delta.0 == 0. || delta.1 == 0. {
                    if dist <= 0. {
                        1.
                    } else {
                        0.
                    }
                } else {
                    1. - smooth(dist)
                };
                (self.color, alpha)
            }
            Effect::Gradient | Effect::Rainbow => {
                if rect <= 0. {
                    return clear;
                }
                let alpha = 1. - smooth((p.polygon(&self.vertices) + 1.) * 0.5);
                if alpha == 0. {
                    return clear;
                }
                let x = (p.0 - self.resolution.0 * 0.5) / unit;
                let y = 1. - p.1 / unit;
                let t = self.clock;
                let c = if self.effect == Effect::Gradient {
                    gradient((y + 1.) * 0.5 * t.sin())
                } else {
                    let plasma = ((10. * x + t).sin()
                        + (10. * y + 4.5 * t).sin()
                        + (10. * (x + y) + t * 0.5).sin()
                        + (10. * V(x, y).len() + t * 2.).sin())
                        * 1.57;
                    let fade = 1. - smooth(p.sub(head).len() / gap);
                    [0., 2.09, 4.18].map(|v| (0.5 + 0.5 * (plasma + v).sin()) * fade)
                };
                (saturated(c, 1.8), alpha)
            }
            _ => {
                if rect <= 0. {
                    return clear;
                }
                let mask = smooth((1. - self.age).powi(3) * gap / rect);
                let halo = smooth(0.004 * unit / (rect + 0.002 * unit));
                let distance = if self.vertices.is_empty() {
                    f32::INFINITY
                } else {
                    p.polygon(&self.vertices) + 0.007 * unit
                };
                let edge = if distance <= 0. {
                    1.
                } else {
                    smooth(0.007 * unit / distance)
                };
                let fill = if distance <= 0. {
                    1.
                } else {
                    smooth(0.006 * unit / distance)
                };
                let mut alpha = 0.;
                let mut c = [0.; 3];
                for (rgb, a) in [
                    (self.accent, edge),
                    (self.color, fill),
                    (self.accent, halo),
                    (self.color, halo),
                ] {
                    c = mix(c, rgb, a);
                    alpha += (1. - alpha) * a;
                }
                if alpha < 0.001 {
                    return clear;
                }
                (c.map(|v| v / alpha), mask * alpha)
            }
        }
    }

    fn raster(&self) -> Option<(V, V, image::RgbaImage)> {
        let a = self.from.center;
        let b = self.to.center;
        let mut tail = match self.effect {
            Effect::Comet | Effect::Gradient | Effect::Rainbow => a.lerp(b, cubic(self.age)),
            Effect::Sweep => a.lerp(b, 0.5 + 0.5 * cubic(self.age)),
            Effect::NoTrail => b,
            _ => a,
        };
        if self.effect == Effect::Warp {
            tail = a.lerp(b, (1. - (1. - self.age).powi(2)).sqrt());
        }
        // Include the source extent as well. At a large font size a
        // transitioning block can be much taller than the new underline.
        let half = self.to.half;
        let extent = half.0.max(half.1);
        let extent = match self.effect {
            Effect::Comet | Effect::NoTrail => extent,
            _ => extent.max(self.from.half.0).max(self.from.half.1),
        };
        let pad = (extent
            * if self.effect == Effect::Comet {
                4.8
            } else {
                1.5
            }
            + self.resolution.1 * 0.009
            + 2.)
            .ceil();
        let origin = V(
            (tail.0.min(b.0) - pad).max(0.).floor(),
            (tail.1.min(b.1) - pad).max(0.).floor(),
        );
        let w = (tail.0.max(b.0) + pad).min(self.resolution.0).ceil() - origin.0;
        let h = (tail.1.max(b.1) + pad).min(self.resolution.1).ceil() - origin.1;
        if w <= 0. || h <= 0. {
            return None;
        }
        // Bound the transient atlas footprint on long diagonals and high DPI screens.
        let step = (w * h / 100000.).sqrt().max(w.max(h) / 1800.).max(1.);
        let width = (w / step).ceil() as u32;
        let height = (h / step).ceil() as u32;
        let mut pixels = image::RgbaImage::new(width, height);
        let axis = b.sub(tail);
        let mut has_color = false;
        for y in 0..height {
            let py = origin.1 + (y as f32 + 0.5) * h / height as f32;
            let mut start = 0;
            let mut end = width;
            if axis.1.abs() > 1. {
                let x = tail.0 + axis.0 * ((py - tail.1) / axis.1).clamp(0., 1.) - origin.0;
                let radius = pad * (1. + (axis.0 / axis.1).abs());
                start = ((x - radius) * width as f32 / w).floor() as u32;
                end = (((x + radius) * width as f32 / w).ceil() as u32).min(width)
            }
            for x in start..end {
                let px = origin.0 + (x as f32 + 0.5) * w / width as f32;
                let (color, alpha) = self.sample(V(px, py));
                if alpha < 1. / 255. {
                    continue;
                }
                let [r, g, b] = color.map(|v| (255. * v.clamp(0., 1.)).round() as u8);
                // GPUI consumes unpremultiplied BGRA in the sprite atlas.
                pixels.put_pixel(x, y, image::Rgba([b, g, r, (alpha * 255.).round() as u8]));
                has_color = true;
            }
        }
        has_color.then_some((origin, V(w, h), pixels))
    }
}
#[cfg(all(windows, feature = "visual-tests"))]
pub static PAINTED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
// A PTY can be mirrored into several windows. Only its input and reflow
// timestamps are shared. Pixel coordinates and transitions belong to one HWND.
#[derive(Default, Clone, Copy)]
pub(crate) struct Activity {
    until: Option<Instant>,
    input: Option<Instant>,
}
impl Activity {
    pub fn settle(&mut self, duration: Duration) {
        let until = Instant::now() + duration;
        self.until = Some(self.until.map_or(until, |old| old.max(until)));
    }

    pub fn note_input(&mut self) {
        self.input = Some(Instant::now());
        self.until = None;
    }
}

#[derive(Clone)]
pub(crate) struct Overlay {
    state: std::rc::Rc<std::cell::RefCell<Trail>>,
    // As on macOS the palette phase belongs to this window. Changing
    // panes, hiding the cursor or re-anchoring after a resize only resets
    // the motion, never the clock used by Rainbow and Gradient.
    epoch: Instant,
}
impl Default for Overlay {
    fn default() -> Self {
        Self {
            state: Default::default(),
            epoch: Instant::now(),
        }
    }
}

impl Overlay {
    pub fn reset(&self) {
        *self.state.borrow_mut() = Trail::default();
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(crate) fn hold_age(&self, age: Option<f32>) {
        self.state.borrow_mut().held_age = age;
    }

    // Collect just the focused terminal during paint. The final canvas
    // composites across the divider, outside both terminals' content masks.
    pub fn observe(
        &self,
        pane: Uuid,
        cell: (usize, usize),
        rect: Bounds<Pixels>,
        ink: Hsla,
        activity: Activity,
        scale: f32,
    ) {
        let origin = V(rect.origin.x.into(), rect.origin.y.into()).mul(scale);
        let half = V(rect.size.width.into(), rect.size.height.into()).mul(scale / 2.);
        let sample = Sample {
            pane,
            center: origin.add(half),
            half,
            cell,
        };
        let mut trail = self.state.borrow_mut();
        trail.set_scale(scale);
        trail.pending = Some((sample, ink, activity));
    }

    pub fn layer(
        &self,
        effect: Effect,
        session: Uuid,
        tab: Uuid,
        zoom: Option<Uuid>,
        retained: impl FnOnce(Uuid) -> bool,
    ) -> gpui::AnyElement {
        use gpui::prelude::*;
        let mut trail = self.state.borrow_mut();
        if trail.current.is_some_and(|old| !retained(old.pane)) {
            trail.current = None;
            trail.previous = None;
        }
        trail.begin((session, tab, zoom), Instant::now());
        let state = self.state.clone();
        let epoch = self.epoch;
        gpui::canvas(
            |_, _, _| (),
            move |_, _, window, _| {
                state.borrow_mut().paint(effect, epoch, window);
            },
        )
        .absolute()
        .inset_0()
        .into_any_element()
    }
}

type Context = (Uuid, Uuid, Option<Uuid>);
#[derive(Default)]
struct Trail {
    scale: Option<f32>,
    context: Option<Context>,
    pending: Option<(Sample, Hsla, Activity)>,
    ink: Option<Hsla>,
    anchored: Option<Instant>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    held_age: Option<f32>,
    current: Option<Sample>,
    previous: Option<Sample>,
    changed: Option<Instant>,
    burst: Option<Instant>,
    moves: u16,
    suppressed_until: Option<Instant>,
    settling_until: Option<Instant>,
}
impl Trail {
    // Samples are in device pixels. A DPI change may reflow text and move
    // the cursor to another cell, even though the program never moved it.
    fn set_scale(&mut self, scale: f32) {
        if self.scale.is_some_and(|old| old != scale) {
            *self = Self {
                context: self.context,
                settling_until: self.settling_until,
                ..Default::default()
            };
        }
        self.scale = Some(scale);
    }

    fn begin(&mut self, context: Context, now: Instant) {
        self.pending = None;
        if self.context.is_some_and(|old| old != context) {
            *self = Self {
                settling_until: Some(now + Duration::from_millis(350)),
                ..Default::default()
            };
        }
        self.context = Some(context);
    }

    fn advance(&mut self, next: Sample, now: Instant, activity: Activity) {
        let Some(last) = self.current.replace(next) else {
            self.anchored = Some(now);
            return;
        };
        let sibling = last.pane != next.pane;
        if sibling {
            self.anchored = Some(now);
        } else if activity.input > self.anchored {
            self.settling_until = None;
        }
        if last.same_pixels(next) {
            if sibling {
                self.previous = None;
            }
            return;
        }
        // A focus-in report may cause a TUI repaint. Suppress reflow within
        // that pane, but keep the intentional jump from its sibling.
        if self.settling_until.is_some_and(|until| now < until)
            || (!sibling
                && (last.cell == next.cell || activity.until.is_some_and(|until| now < until)))
        {
            self.previous = None;
            return;
        }
        if self
            .burst
            .is_none_or(|t| now.duration_since(t) > Duration::from_millis(150))
        {
            self.burst = Some(now);
            self.moves = 0;
        }
        self.moves = self.moves.saturating_add(1);
        if self.moves >= 10 || self.suppressed_until.is_some_and(|t| now < t) {
            self.suppressed_until = Some(now + Duration::from_millis(250));
            self.previous = None;
        } else {
            self.changed = Some(now);
            self.previous = Some(last);
        }
    }
    // The overlay owns its clock. During a TUI redraw the program may
    // hide the cursor for several frames. Finish the trail already in
    // flight without synthesizing a visible cursor or restarting the move.
    fn transition(&mut self, effect: Effect, now: Instant) -> Option<(Sample, Sample, Hsla, f32)> {
        if let Some((next, ink, activity)) = self.pending.take() {
            self.ink = Some(ink);
            self.advance(next, now, activity);
        }
        let age = now.saturating_duration_since(self.changed?).as_secs_f32() / effect.duration();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let age = self.held_age.unwrap_or(age);
        if age >= 1. {
            self.previous = None;
            self.changed = None;
            return None;
        }
        Some((self.previous?, self.current?, self.ink?, age))
    }

    fn paint(&mut self, effect: Effect, epoch: Instant, window: &mut Window) {
        let now = Instant::now();
        let scale = window.scale_factor();
        self.set_scale(scale);
        let Some((from, next, ink, age)) = self.transition(effect, now) else {
            return;
        };
        let viewport = window.viewport_size();
        let resolution = V(viewport.width.into(), viewport.height.into()).mul(scale);
        let color = ink.to_rgb();
        let time = now.saturating_duration_since(epoch).as_secs_f32();
        let Some(frame) = Frame::new(
            effect,
            from,
            next,
            age,
            time,
            resolution,
            [color.r, color.g, color.b],
        ) else {
            return;
        };
        if let Some((o, s, pixels)) = frame.raster() {
            let atlas = Arc::new(RenderImage::new([image::Frame::new(pixels)]));
            let area = Bounds::new(
                point(px(o.0 / scale), px(o.1 / scale)),
                size(px(s.0 / scale), px(s.1 / scale)),
            );
            if window
                .paint_image(area, Default::default(), atlas.clone(), 0, false)
                .is_ok()
            {
                #[cfg(all(windows, feature = "visual-tests"))]
                PAINTED.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            }
            window.on_next_frame(move |win, _| {
                let _ = win.drop_image(atlas);
            });
        }
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.held_age.is_some() {
            return;
        }
        window.request_animation_frame()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(i: usize) -> Sample {
        Sample {
            pane: Uuid::nil(),
            center: V(85. + i as f32 * 14., 55. + i as f32 * 3.),
            half: V(4., 8.),
            cell: (i, 1),
        }
    }
    #[test]
    fn all_effects_move_and_expire() {
        for e in Effect::ALL {
            for (a, b) in [(sample(0), sample(18)), (sample(18), sample(0))] {
                let frame = |age| Frame::new(e, a, b, age, 0.4, V(600., 520.), [0.5, 0.3, 0.95]);
                let first = frame(0.12)
                    .unwrap()
                    .raster()
                    .unwrap_or_else(|| panic!("empty {e:?}"));
                // The stationary halo stays bright until the fade reaches the cursor.
                let second = frame(if e == Effect::NoTrail { 0.85 } else { 0.45 })
                    .unwrap()
                    .raster()
                    .unwrap();
                assert!(first.2 != second.2, "unchanged frame for {e:?}");
                assert!(frame(1.).is_none());
                assert_eq!(
                    e.duration(),
                    match e {
                        Effect::Warp | Effect::Sweep => 0.2,
                        Effect::Comet => 0.32,
                        Effect::Gradient => 0.25,
                        Effect::Rainbow => 0.5,
                        _ => 0.3,
                    }
                );
            }
        }
    }
    fn at(origin: V, half: V) -> Sample {
        Sample {
            center: origin.add(half),
            half,
            ..sample(0)
        }
    }

    fn render(effect: Effect, from: Sample, to: Sample, progress: f32) -> Option<Frame> {
        Frame::new(
            effect,
            from,
            to,
            progress,
            0.6,
            V(600., 520.),
            [0.5, 0.3, 0.95],
        )
    }

    #[test]
    fn rails_follow_previous_height_and_destination_width_across_shape_changes() {
        let block = at(V(10., 16.), V(9., 12.));
        let beam = at(V(100., 70.), V(1., 6.));
        let p = V(100., 82.);
        let q = V(102., 70.);
        for effect in [Effect::Blaze, Effect::Frozen] {
            let frame = render(effect, block, beam, 0.15).unwrap();
            assert_eq!(frame.vertices, [p, q, V(12., 16.), V(10., 40.)]);
        }
        let first = render(Effect::Sweep, block, beam, 0.).unwrap();
        assert_eq!(first.vertices, [p, q, V(57., 43.), V(55., 61.)]);
        let later = render(Effect::Sweep, block, beam, 0.5).unwrap();
        assert_eq!(
            later.vertices,
            [
                p,
                q,
                q.lerp(V(12., 16.), 0.0625),
                p.lerp(V(10., 40.), 0.0625)
            ]
        );
    }

    #[test]
    fn blaze_tapered_faces_the_old_origin_including_horizontal_and_vertical_steps() {
        let to = at(V(100., 80.), V(4., 8.));
        for (x, y, tip) in [
            (40., 30., V(100., 80.)),
            (160., 30., V(108., 80.)),
            (40., 130., V(100., 96.)),
            (160., 130., V(108., 96.)),
            (100., 130., V(100., 96.)),
            (160., 80., V(108., 80.)),
        ] {
            let from = at(V(x, y), V(10., 15.));
            let frame = render(Effect::Tapered, from, to, 0.25).unwrap();
            assert_eq!(frame.vertices[1], tip);
            assert_eq!(frame.vertices[3], from.center);
        }
    }

    #[test]
    fn palette_uses_origin_when_changing_a_wide_block_into_a_narrow_beam() {
        let from = at(V(20., 30.), V(10., 12.));
        let to = at(V(22., 34.), V(1., 5.));
        // Both centers moved left and up. The top left moved right and down.
        for effect in [Effect::Gradient, Effect::Rainbow] {
            let frame = render(effect, from, to, 0.).unwrap();
            assert_eq!(
                frame.vertices,
                [
                    V(20., 30.),
                    V(20., 54.),
                    V(22., 44.),
                    V(24., 44.),
                    V(24., 34.),
                    V(40., 30.)
                ]
            );
        }
    }

    #[test]
    fn diagonal_underline_to_block_preserves_both_ends_at_fractional_scales() {
        // The same movement as the Windows cursor fixture, without a window.
        for scale in [1., 1.25, 1.5, 1.75, 2.] {
            let from = at(V(54., 138.).mul(scale), V(3.4, 1.).mul(scale));
            let to = at(V(339.6, 294.).mul(scale), V(3.4, 7.).mul(scale));
            let reach = |effect, age| {
                let frame = Frame::new(
                    effect,
                    from,
                    to,
                    age,
                    0.,
                    V(1280., 800.).mul(scale),
                    [0., 1., 0.],
                )
                .unwrap();
                let (origin, size, img) = frame.raster().unwrap();
                let left = img
                    .enumerate_pixels()
                    .filter(|(_, _, rgba)| rgba[3] > 55)
                    .map(|(x, _, _)| x)
                    .min()
                    .unwrap();
                (to.origin().0 - origin.0 - (left as f32 + 0.5) * size.0 / img.width() as f32)
                    / scale
            };
            let early = reach(Effect::Sweep, 0.08);
            let late = reach(Effect::Sweep, 0.47);
            let tapered = reach(Effect::Tapered, 0.08);
            assert!(
                (80.0..145.0).contains(&early) && (8.0..45.0).contains(&late) && tapered > 145.,
                "scale {scale}, early {early}, late {late}, tapered {tapered}"
            );
        }
    }

    #[test]
    fn warp_retires_before_the_collapsed_quad_and_comet_never_overflows_alpha() {
        let (a, b) = (sample(0), sample(10));
        assert!(render(Effect::Warp, a, b, 0.994).is_some());
        assert!(render(Effect::Warp, a, b, 0.995).is_none());
        let frame = render(Effect::Comet, a, b, 0.01).unwrap();
        assert_eq!(frame.sample(b.center).1, 1.);
    }

    #[test]
    fn overlay_time_belongs_to_the_window_even_when_anchors_reset() {
        let overlay = Overlay::default();
        let copy = overlay.clone();
        let epoch = copy.epoch;
        let session = Uuid::nil();
        let mut t = overlay.state.borrow_mut();
        t.begin((session, session, None), epoch);
        t.advance(sample(2), epoch, Activity::default());
        t.begin(
            (session, Uuid::new_v4(), None),
            epoch + Duration::from_millis(800),
        );
        assert!(t.current.is_none());
        t.set_scale(1.);
        t.set_scale(1.5);
        drop(t);
        overlay.reset();
        assert_eq!(overlay.epoch, epoch);
    }

    #[test]
    fn focus_and_resize_settle_until_typing_or_timeout() {
        let mut trail = Trail::default();
        let now = Instant::now();
        let mut activity = Activity::default();
        trail.advance(sample(0), now, activity);
        activity.settle(Duration::from_millis(350));
        activity.settle(Duration::from_millis(300));
        trail.advance(sample(1), now + Duration::from_millis(325), activity);
        assert!(trail.previous.is_none());
        activity.note_input();
        trail.advance(sample(2), now + Duration::from_millis(330), activity);
        assert_eq!(trail.previous.unwrap().cell, sample(1).cell);
        activity.settle(Duration::from_millis(300));
        trail.advance(
            sample(3),
            Instant::now() + Duration::from_millis(360),
            activity,
        );
        assert_eq!(trail.previous.unwrap().cell, sample(2).cell);
    }
    #[test]
    fn trail_keeps_its_clock_while_a_tui_temporarily_hides_the_caret() {
        let mut trail = Trail::default();
        let t = Instant::now();
        let at = |ms| t + Duration::from_millis(ms);
        let color = gpui::hsla(0., 0., 1., 1.);
        let effect = Effect::Rainbow;
        trail.pending = Some((sample(0), color, Activity::default()));
        assert!(trail.transition(effect, t).is_none());
        let mut destination = sample(20);
        trail.pending = Some((destination, color, Activity::default()));
        assert_eq!(trail.transition(effect, at(10)).unwrap().3, 0.);
        // No new VT cursor, yet the independently composited trail advances.
        let (from, to, _, age) = trail.transition(effect, at(135)).unwrap();
        assert_eq!((from.cell, to.cell), ((0, 1), (20, 1)));
        assert!((age - 0.25).abs() < 0.001);
        destination.center.0 += 0.25;
        trail.pending = Some((destination, color, Activity::default()));
        assert!((trail.transition(effect, at(260)).unwrap().3 - 0.5).abs() < 0.001);
        assert!(trail.transition(effect, at(510)).is_none());
        assert!(trail.previous.is_none());
    }

    #[test]
    fn sibling_jump_survives_focus_reports_and_same_cell_repaint() {
        let mut trail = Trail::default();
        let now = Instant::now();
        let mut activity = Activity::default();
        activity.settle(Duration::from_millis(350));
        let right = Sample {
            pane: Uuid::new_v4(),
            cell: sample(0).cell,
            ..sample(18)
        };
        trail.advance(sample(0), now, activity);
        trail.advance(right, now, activity);
        trail.advance(right, now, activity);
        assert_eq!(trail.previous.unwrap().pane, Uuid::nil());
        trail.advance(
            Sample {
                pane: right.pane,
                ..sample(19)
            },
            now,
            activity,
        );
        assert!(trail.previous.is_none());
        trail.advance(sample(19), now, activity);
        assert!(trail.previous.is_none(), "same pixels after focus change");
    }
    #[test]
    fn scale_change_reanchors_in_device_pixels_before_the_next_move() {
        let now = Instant::now();
        let id = Uuid::new_v4();
        let mut trail = Trail::default();
        let activity = Activity::default();
        let context = (id, id, None);
        trail.begin(context, now);
        for scale in [1., 1.25, 1.5, 2., 1.] {
            trail.set_scale(scale);
            assert_eq!(trail.context, Some(context));
            assert!(trail.current.is_none() && trail.previous.is_none());
            trail.advance(sample(1), now, activity);
            assert!(trail.previous.is_none());
            trail.set_scale(scale);
            trail.advance(sample(2), now, activity);
            assert!(trail.previous.is_some());
        }
    }

    #[test]
    fn tab_session_and_zoom_changes_settle_until_input_or_timeout() {
        let mut trail = Trail::default();
        let now = Instant::now();
        let id = Uuid::new_v4();
        let other = Uuid::new_v4();
        let mut activity = Activity::default();
        trail.begin((id, id, None), now);
        for context in [
            (id, other, None),
            (other, other, None),
            (other, other, Some(id)),
            (other, other, None),
        ] {
            trail.advance(sample(0), now, activity);
            trail.begin(context, now);
            assert!(trail.current.is_none());
            trail.advance(sample(1), now, activity);
            trail.advance(sample(2), now + Duration::from_millis(349), activity);
            assert!(trail.previous.is_none());
            trail.advance(sample(3), now + Duration::from_millis(351), activity);
            assert!(trail.previous.is_some());
        }
        trail.begin((id, id, None), now);
        trail.advance(sample(0), now, activity);
        activity.note_input();
        trail.advance(sample(1), now + Duration::from_millis(10), activity);
        assert!(trail.previous.is_some());
    }
    #[test]
    fn layout_and_output_bursts_suppress_motion() {
        let start = Instant::now();
        let activity = Activity::default();
        let mut trail = Trail::default();
        trail.advance(sample(0), start, activity);
        assert!(trail.previous.is_none());
        trail.advance(sample(1), start, activity);
        assert!(trail.previous.is_some());
        trail.advance(
            Sample {
                cell: (1, 1),
                ..sample(3)
            },
            start,
            activity,
        );
        assert!(trail.previous.is_none());
        for i in 2..=10 {
            trail.advance(
                sample(i),
                start + Duration::from_millis(i as u64 * 10),
                activity,
            )
        }
        assert!(trail.previous.is_none());
        trail.advance(sample(11), start + Duration::from_millis(330), activity);
        assert!(trail.previous.is_none());
        trail.advance(sample(12), start + Duration::from_millis(600), activity);
        assert!(trail.previous.is_some());
    }
}
