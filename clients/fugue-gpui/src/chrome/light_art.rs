//! Rasterize the window controls at the current display scale. At 1x, a
//! half-point rim and the transparent edge occupy the same device pixel.
use super::Light;
use gpui::{canvas, px, IntoElement, RenderImage, Rgba, Styled};
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex},
};

use super::LIGHT_DIAMETER as DIAMETER;
const RIM: f32 = 0.5;

#[derive(Clone, Copy, Hash, Eq, PartialEq)]
struct Disc {
    side: u32,
    face: u32,
    edge: u32,
    glyph: Option<(Light, u32)>,
}

fn on_mark(symbol: Light, x: f32, y: f32) -> bool {
    // Keep endpoints round and composite the crossing strokes only once.
    let stroke = |along: f32, across: f32, half: f32| {
        (along.abs() - half).max(0.).powi(2) + across * across <= 0.675f32.powi(2)
    };
    match symbol {
        Light::Close => {
            let a = (x + y) * std::f32::consts::FRAC_1_SQRT_2;
            let b = (x - y) * std::f32::consts::FRAC_1_SQRT_2;
            stroke(a, b, 3.45) || stroke(b, a, 3.45)
        }
        Light::Minimize => stroke(x, y, 3.25),
        Light::Zoom => stroke(x, y, 3.25) || stroke(y, x, 3.25),
        Light::EnterFullscreen => x.abs().max(y.abs()) <= 3.5 && (x + y).abs() >= 1.7,
        Light::ExitFullscreen => x * y > 0. && x.abs().min(y.abs()) >= 0.6 && (x + y).abs() <= 4.4,
    }
}

impl Disc {
    fn raster(self) -> image::RgbaImage {
        const N: u32 = 12;
        let step = DIAMETER / (self.side * N) as f32;
        let radius = DIAMETER / 2.;
        let inner = (radius - RIM).powi(2);
        image::RgbaImage::from_fn(self.side, self.side, |col, row| {
            let mut face = 0u32;
            let mut edge = 0u32;
            let mut mark = 0u32;
            for j in 0..N {
                let y = ((row * N + j) as f32 + 0.5) * step - radius;
                for i in 0..N {
                    let x = ((col * N + i) as f32 + 0.5) * step - radius;
                    let r2 = x * x + y * y;
                    if r2 >= radius * radius {
                        continue;
                    }
                    if r2 >= inner {
                        edge += 1;
                    } else if self.glyph.is_some_and(|(symbol, _)| on_mark(symbol, x, y)) {
                        mark += 1;
                    } else {
                        face += 1;
                    }
                }
            }
            // Average only the visible samples. RenderImage takes straight
            // BGRA and composites coverage against the actual titlebar.
            let covered = face + edge + mark;
            if covered == 0 {
                return image::Rgba([0; 4]);
            }
            let ink = self.glyph.map_or(0, |(_, color)| color);
            let channel = |shift: u32| {
                let c = |rgb: u32| (rgb >> shift) & 255;
                ((face * c(self.face) + edge * c(self.edge) + mark * c(ink) + covered / 2)
                    / covered) as u8
            };
            image::Rgba([
                channel(0),
                channel(8),
                channel(16),
                ((covered * 255 + N * N / 2) / (N * N)) as u8,
            ])
        })
    }

    fn cached(self) -> Arc<RenderImage> {
        static CACHE: LazyLock<Mutex<HashMap<Disc, Arc<RenderImage>>>> =
            LazyLock::new(Default::default);
        let mut cache = CACHE.lock().unwrap();
        if let Some(image) = cache.get(&self) {
            return image.clone();
        }
        let image = Arc::new(RenderImage::new([image::Frame::new(self.raster())]));
        if cache.len() >= 128 {
            cache.clear();
        }
        cache.insert(self, image.clone());
        image
    }
}

pub(super) fn disc(
    appearance: impl FnOnce(u32) -> (u32, u32, Option<(Light, u32)>) + 'static,
) -> impl IntoElement {
    canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let side = (DIAMETER * window.scale_factor()).round().clamp(1., 112.) as u32;
            let c: Rgba = window.text_style().color.into();
            let [r, g, b] = [c.r, c.g, c.b].map(|v| (v * 255.).round() as u32);
            let (face, edge, glyph) = appearance((r << 16) | (g << 8) | b);
            let art = Disc {
                face,
                edge,
                glyph,
                side,
            };
            let _ = window.paint_image(bounds, Default::default(), art.cached(), 0, false);
        },
    )
    .size(px(DIAMETER))
    .flex_shrink_0()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn red(side: u32) -> Disc {
        Disc {
            side,
            face: 0xff5c60,
            edge: 0xfb1627,
            glyph: None,
        }
    }

    #[test]
    fn diameter_and_rim_preserve_symmetry_at_every_monitor_scale() {
        for side in [14, 18, 21, 25, 28, 35, 42, 56] {
            let pixels = red(side).raster();
            let area = pixels.pixels().map(|p| p.0[3] as f64 / 255.).sum::<f64>();
            let expected = std::f64::consts::PI * (side as f64 / 2.).powi(2);
            assert!(
                (area / expected - 1.).abs() < 0.005,
                "{side} pixels, {area} vs {expected}"
            );
            assert_eq!(pixels.get_pixel(0, 0)[3], 0);
            assert_eq!(pixels.get_pixel(side / 2, side / 2).0, [96, 92, 255, 255]);
            for (x, y, pixel) in pixels.enumerate_pixels() {
                let opposite = pixels.get_pixel(side - 1 - x, side - 1 - y);
                assert_eq!(pixel, opposite, "{side} @ {x},{y}");
                assert_eq!(pixel, pixels.get_pixel(y, x));
            }
            let rim = pixels.get_pixel(side / 2, 0);
            assert!(rim[1] < 70 && rim[3] > 228);
            for pixel in pixels.pixels().filter(|p| p[3] != 0) {
                assert!(pixel[2] >= 251, "transparent black leaked into the edge");
            }
        }
    }

    #[test]
    fn hover_marks_have_separate_zoom_enter_and_exit_shapes() {
        use Light::*;
        for symbol in [Close, Minimize, EnterFullscreen, ExitFullscreen, Zoom] {
            let marked = |x, y| on_mark(symbol, x, y);
            assert_eq!(marked(0., 0.), matches!(symbol, Close | Minimize | Zoom));
            assert_eq!(
                marked(3., 0.),
                matches!(symbol, Minimize | Zoom | EnterFullscreen)
            );
            assert_eq!(
                marked(1., 1.),
                matches!(symbol, Close | EnterFullscreen | ExitFullscreen)
            );
            assert_eq!(
                marked(2.75, 2.75),
                matches!(symbol, Close | EnterFullscreen)
            );
            assert_eq!(marked(0., -1.5), symbol == Zoom);
            assert_eq!(marked(-2., 2.), symbol == Close);
            assert!(!marked(4.2, 0.));
        }
    }

    #[test]
    fn cache_distinguishes_hover_press_disabled_and_dark_rim() {
        let base = red(14);
        let normal = base.cached();
        let hover = Disc {
            glyph: Some((Light::Close, 0x5f0000)),
            ..base
        };
        let pressed = Disc {
            face: 0xd43639,
            ..hover
        };
        let disabled = Disc {
            face: 0xd3d1d8,
            edge: 0xd3d1d8,
            ..base
        };
        let dark = Disc {
            edge: 0xf0001a,
            ..base
        };
        assert!(Arc::ptr_eq(&normal, &base.cached()));
        for state in [hover, pressed, disabled, dark, red(28)] {
            assert!(!Arc::ptr_eq(&normal, &state.cached()));
        }
        assert!(!Arc::ptr_eq(&pressed.cached(), &hover.cached()));
        let plain = base.raster();
        let marked = hover.raster();
        assert_ne!(plain.get_pixel(7, 7), marked.get_pixel(7, 7));
        for (x, y, pixel) in plain.enumerate_pixels() {
            assert_eq!(pixel[3], marked.get_pixel(x, y)[3]);
        }
        assert!(disabled
            .raster()
            .pixels()
            .filter(|p| p[3] != 0)
            .all(|p| p.0[..3] == [216, 209, 211]));
    }
}
