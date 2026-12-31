//! UnseenReportDot on a program tile or the Activity eye. At 100% scaling
//! the highlight, rim and background can all share a single pixel.
use gpui::{canvas, div, px, IntoElement, ParentElement, RenderImage, Styled};
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex},
};

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct Dot {
    dark: bool,
    failed: bool,
    side: u32,
    extent: u8,
}

type Rgb = [f32; 3];

fn mix(a: Rgb, b: Rgb, t: f32) -> Rgb {
    std::array::from_fn(|i| a[i] + (b[i] - a[i]) * t)
}

impl Dot {
    fn colors(self, y: f32) -> (Rgb, Rgb) {
        let t = ((y + 3.5) / 7.).clamp(0., 1.);
        let white = [255.; 3];
        if self.dark {
            let [top, mid, bottom] = if self.failed {
                [[255., 138., 132.], [252., 104., 97.], [238., 92., 86.]]
            } else {
                [[118., 185., 255.], [79., 165., 254.], [74., 154., 240.]]
            };
            let fill = if t < 0.6 {
                mix(top, mid, t / 0.6)
            } else {
                mix(mid, bottom, (t - 0.6) / 0.4)
            };
            let light = if t < 0.4 {
                0.42 - 0.34 * t / 0.4
            } else {
                0.08 - 0.01 * (t - 0.4) / 0.6
            };
            (fill, mix(fill, white, light))
        } else {
            let (base, edge) = if self.failed {
                ([194., 69., 78.], [178., 73., 81.])
            } else {
                ([71., 108., 191.], [64., 97., 171.])
            };
            let fill = if t < 0.6 {
                mix(base, white, 0.27 * (1. - t / 0.6))
            } else {
                mix(base, [0.; 3], 0.05 * (t - 0.6) / 0.4)
            };
            (fill, edge)
        }
    }

    fn raster(self) -> image::RgbaImage {
        const N: u32 = 8;
        let step = self.extent as f32 / (self.side * N) as f32;
        let coord = |p: u32| (p as f32 + 0.5) * step - self.extent as f32 * 0.5;
        let rim = [if self.dark { 31. } else { 255. }; 3];
        let inner = if self.dark { 2.5 } else { 2.75 };
        image::RgbaImage::from_fn(self.side, self.side, |col, row| {
            let mut rgb = [0.; 3];
            let mut coverage = 0.;
            for j in 0..N {
                let y = coord(row * N + j);
                let (fill, edge) = self.colors(y);
                for i in 0..N {
                    let x = coord(col * N + i);
                    let r2 = x * x + y * y;
                    let color = if r2 < inner * inner {
                        fill
                    } else if r2 < 3.5 * 3.5 {
                        edge
                    } else if r2 < 4.5 * 4.5 {
                        rim
                    } else {
                        // Approximate the soft 0.75 pt shadow one point below the rim.
                        let distance = x.hypot(y - 1.) - 4.5;
                        let shadow = 0.15 / (1. + (distance * 1.7 / 0.75).exp());
                        let halo = if r2 < 5.5 * 5.5 { 0.04 } else { 0. };
                        coverage += shadow + halo * (1. - shadow);
                        continue;
                    };
                    for c in 0..3 {
                        rgb[c] += color[c];
                    }
                    coverage += 1.;
                }
            }
            // GPUI takes straight BGRA. Shadow and halo contribute alpha only.
            let [r, g, b] = rgb.map(|v| (v / coverage).round() as u8);
            image::Rgba([b, g, r, (255. * coverage / (N * N) as f32).round() as u8])
        })
    }

    fn cached(self) -> Arc<RenderImage> {
        static CACHE: LazyLock<Mutex<HashMap<Dot, Arc<RenderImage>>>> =
            LazyLock::new(Default::default);
        let mut cache = CACHE.lock().unwrap();
        cache
            .entry(self)
            .or_insert_with(|| Arc::new(RenderImage::new([image::Frame::new(self.raster())])))
            .clone()
    }
}

pub(super) fn mark(x: f32, y: f32, dark: bool, failed: bool) -> impl IntoElement {
    // The eye is centered on a half point, the sidebar tiles on whole
    // points. Keep the padded image aligned to the device pixel grid.
    let extent = if x.fract() == 0.5 { 15 } else { 14 };
    let width = extent as f32;
    div()
        .absolute()
        .left(px(x - width / 2.))
        .top(px(y - width / 2.))
        .child(
            canvas(
                |_, _, _| (),
                move |bounds, _, window, _| {
                    let side = (width * window.scale_factor()).round().clamp(1., 120.) as u32;
                    let dot = Dot {
                        dark,
                        failed,
                        side,
                        extent,
                    };
                    let _ = window.paint_image(bounds, Default::default(), dot.cached(), 0, false);
                },
            )
            .size(px(width)),
        )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn red_and_blue_keep_a_soft_symmetric_rim_at_each_scale() {
        for dark in [false, true] {
            for failed in [false, true] {
                for side in [14, 18, 21, 25, 28, 35, 42, 56] {
                    let image = Dot {
                        dark,
                        failed,
                        side,
                        extent: 14,
                    }
                    .raster();
                    let center = image.get_pixel(side / 2, side / 2).0;
                    assert_eq!(center[3], 255);
                    assert_eq!(center[2] > center[0], failed);
                    for (x, y, p) in image.enumerate_pixels() {
                        assert_eq!(p, image.get_pixel(side - x - 1, y));
                    }
                    let alpha = |row| image.get_pixel(side / 2, row).0[3];
                    let top = side / 8;
                    assert!(alpha(top) < alpha(side - 1 - top));
                    assert!(alpha(side - 1 - top) < 50);
                }
            }
        }
    }

    #[test]
    fn eye_has_a_one_point_rim_and_a_lit_upper_edge() {
        for failed in [false, true] {
            let dot = Dot {
                dark: true,
                failed,
                side: 15,
                extent: 15,
            };
            let dark = dot.raster();
            assert_eq!(dark.get_pixel(7, 3).0, [31, 31, 31, 255]);
            assert!(dark.get_pixel(7, 4).0[1] > dark.get_pixel(7, 10).0[1] + 40);
            let light = Dot { dark: false, ..dot }.raster();
            assert_eq!(light.get_pixel(7, 3).0, [255; 4]);
            assert!(light.get_pixel(7, 5).0[1] > light.get_pixel(7, 9).0[1]);
        }
    }
}
