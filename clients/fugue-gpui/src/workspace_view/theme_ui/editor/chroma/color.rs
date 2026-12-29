//! Match ThemePickerColor and ThemeChromaRaster. Slider coordinates stay
//! in OKLCH, even when the closest displayable sRGB value is achromatic.
use std::sync::LazyLock;

pub(super) const MAX: f64 = 0.37;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Axis {
    Hue,
    Chroma,
    Lightness,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Color {
    pub l: f64,
    pub c: f64,
    pub h: f64,
}

fn linear(l: f64, a: f64, b: f64) -> [f64; 3] {
    let x = (l + 0.3963377774 * a + 0.2158037573 * b).powi(3);
    let y = (l - 0.1055613458 * a - 0.0638541728 * b).powi(3);
    let z = (l - 0.0894841775 * a - 1.2914855480 * b).powi(3);
    [
        4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z,
        -1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z,
        -0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z,
    ]
}

fn fits(rgb: [f64; 3]) -> bool {
    rgb.iter().all(|v| (-1e-9..=1. + 1e-9).contains(v))
}

fn encode(rgb: [f64; 3]) -> u32 {
    rgb.into_iter().fold(0, |sum, v| {
        let v = if v <= 0.0031308 {
            12.92 * v
        } else {
            1.055 * v.powf(1. / 2.4) - 0.055
        };
        (sum << 8) | (v.clamp(0., 1.) * 255.).round() as u32
    })
}

// Start at a known in-gamut point, approach the out-of-gamut end.
fn boundary(mut inside: f64, mut outside: f64, test: impl Fn(f64) -> bool) -> f64 {
    for _ in 0..24 {
        let mid = (inside + outside) * 0.5;
        if test(mid) {
            inside = mid;
        } else {
            outside = mid;
        }
    }
    inside
}

fn max_chroma(l: f64, h: f64) -> f64 {
    let (sin, cos) = h.to_radians().sin_cos();
    boundary(0., 0.5, |c| fits(linear(l, c * cos, c * sin)))
}

fn cusp(h: f64) -> (f64, f64) {
    let (mut left, mut right) = (0., 1.);
    for _ in 0..28 {
        let a = (2. * left + right) / 3.;
        let b = (left + 2. * right) / 3.;
        if max_chroma(a, h) < max_chroma(b, h) {
            left = a;
        } else {
            right = b;
        }
    }
    let l = (left + right) / 2.;
    (l, max_chroma(l, h))
}

impl Color {
    pub fn from_rgb(rgb: u32) -> Self {
        let [l, a, b] = crate::terminal_colors::oklab(
            [16, 8, 0].map(|shift| ((rgb >> shift) & 255u32) as f64),
            false,
        );
        let c = a.hypot(b);
        Self {
            l,
            c,
            h: if c < 1e-7 {
                0.
            } else {
                b.atan2(a).to_degrees().rem_euclid(360.)
            },
        }
    }

    pub fn position(self) -> (f32, f32) {
        let (sin, cos) = self.h.to_radians().sin_cos();
        ((cos * self.c / MAX) as f32, (-sin * self.c / MAX) as f32)
    }

    pub fn plane(&mut self, x: f64, y: f64) -> u32 {
        let radius = x.hypot(y).min(1.);
        if radius > 1e-9 {
            self.h = (-y).atan2(x).to_degrees().rem_euclid(360.);
        }
        self.c = radius * MAX;
        self.rgb(true, None)
    }

    pub fn fraction(self, axis: Axis) -> f64 {
        match axis {
            Axis::Hue => self.h / 360.,
            Axis::Chroma => self.c / MAX,
            Axis::Lightness => self.l,
        }
        .clamp(0., 1.)
    }

    pub fn change(&mut self, axis: Axis, t: f64) -> u32 {
        self.set(axis, t.clamp(0., 1.));
        self.rgb(axis != Axis::Lightness, None)
    }

    fn set(&mut self, axis: Axis, t: f64) {
        match axis {
            Axis::Hue => self.h = 360. * t,
            Axis::Chroma => self.c = MAX * t,
            Axis::Lightness => self.l = t,
        }
    }

    fn rgb(self, move_lightness: bool, cached: Option<(f64, f64)>) -> u32 {
        let l = self.l.clamp(0., 1.);
        let c = self.c.clamp(0., MAX);
        let (sin, cos) = self.h.to_radians().sin_cos();
        let at = |l, c: f64| linear(l, c * cos, c * sin);
        let direct = at(l, c);
        if fits(direct) {
            return encode(direct);
        }
        if !move_lightness {
            return encode(at(l, max_chroma(l, self.h)));
        }
        let (peak, limit) = cached.unwrap_or_else(|| cusp(self.h));
        let c = c.min(limit);
        let inside = |l| fits(at(l, c));
        let lo = boundary(peak, 0., inside);
        let hi = boundary(peak, 1., inside);
        encode(at(l.clamp(lo, hi), c))
    }

    pub fn gradient(self, axis: Axis) -> [u32; 61] {
        static HUES: LazyLock<[(f64, f64); 61]> =
            LazyLock::new(|| std::array::from_fn(|i| cusp(i as f64 * 6.)));
        let peak = (axis == Axis::Chroma).then(|| cusp(self.h));
        std::array::from_fn(|i| {
            let mut color = self;
            color.set(axis, i as f64 / 60.);
            let cached = if axis == Axis::Hue {
                Some(HUES[i])
            } else {
                peak
            };
            color.rgb(axis != Axis::Lightness, cached)
        })
    }
}

pub(super) fn raster(l: f64) -> image::RgbaImage {
    let limits: [f64; 721] = std::array::from_fn(|i| max_chroma(l, i as f64 * 0.5));
    image::RgbaImage::from_fn(368, 368, |x, y| {
        let a = (x as f64 - 183.5) * MAX / 184.;
        let b = (183.5 - y as f64) * MAX / 184.;
        let radius = a.hypot(b);
        if radius > MAX {
            return image::Rgba([0; 4]);
        }
        let direct = linear(l, a, b);
        let (rgb, alpha) = if fits(direct) {
            (encode(direct), 255)
        } else {
            let h = b.atan2(a).to_degrees().rem_euclid(360.) * 2.;
            let i = (h as usize).min(719);
            let c = limits[i] + (limits[i + 1] - limits[i]) * (h - i as f64);
            (encode(linear(l, a * c / radius, b * c / radius)), 77)
        };
        // RenderImage uses straight-alpha BGRA.
        image::Rgba([rgb as u8, (rgb >> 8) as u8, (rgb >> 16) as u8, alpha])
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn match_macos_picker_sequence() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../Tests/FugueTests/Fixtures/reference-theme-chroma-picker-1696.json"
        )))
        .unwrap();
        let parse =
            |s: &serde_json::Value| super::super::super::parse_hex(s.as_str().unwrap()).unwrap();
        let mut c = Color::from_rgb(parse(&fixture["initialHex"]));
        assert!((c.l - 0.5399242238453297).abs() < 1e-8);
        assert!((c.c - 0.19058426803474363).abs() < 1e-8);
        assert!((c.h - 257.4814566186565).abs() < 1e-8);
        assert_eq!(fixture["maximumChroma"], MAX);
        for sample in fixture["samples"].as_array().unwrap() {
            let value = || sample["fraction"].as_f64().unwrap();
            let rgb = match sample["control"].as_str().unwrap() {
                "hue" => c.change(Axis::Hue, value()),
                "chroma" => c.change(Axis::Chroma, value()),
                "lightness" => c.change(Axis::Lightness, value()),
                "plane" => {
                    let p = &sample["planeUnitPoint"];
                    c.plane(p[0].as_f64().unwrap(), p[1].as_f64().unwrap())
                }
                other => panic!("unhandled picker control {other}"),
            };
            let expected = parse(&sample["expectedHex"]);
            for shift in [0, 8, 16] {
                let channel = |v: u32| (v >> shift) & 255u32;
                assert!(
                    channel(rgb).abs_diff(channel(expected)) <= 1,
                    "{sample} => {rgb:06X}"
                );
            }
        }
    }

    #[test]
    fn lightness_and_gray_keep_coordinates() {
        for rgb in [
            0, 0xffffff, 0x0969da, 0x1f2328, 0xb6d8ff, 0xff0088, 0x00ff00, 0x0000ff,
        ] {
            assert_eq!(Color::from_rgb(rgb).rgb(false, None), rgb);
        }
        let mut c = Color::from_rgb(0x0969da);
        let original = c;
        assert_eq!(c.change(Axis::Lightness, 0.), 0);
        assert_eq!(c.change(Axis::Lightness, 1.), 0xffffff);
        assert_eq!(c.change(Axis::Lightness, original.l), 0x0969da);
        c.plane(0., 0.);
        assert_eq!(c.h, original.h);
        assert_eq!(c.c, 0.);
        c.plane(0., -2.);
        assert_eq!(c.h, 90.);
        assert_eq!(c.c, MAX);
    }
}
