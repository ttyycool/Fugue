//! Scale transparent tab and settings artwork to the current display.
use image::{
    imageops::{resize, FilterType},
    Rgba, RgbaImage,
};

pub(crate) fn scaled_pixels(source: &RgbaImage, side: u32) -> RgbaImage {
    scaled_tile(source, side, 0.)
}

// GPUI snaps image bounds to device pixels. Sample a fractional horizontal
// origin in premultiplied space so the icon can still sit on a half point.
pub(crate) fn scaled_tile(source: &RgbaImage, side: u32, shift: f32) -> RgbaImage {
    // Filtering straight RGB against transparent black gives light icons a
    // dark fringe. Filter coverage and premultiplied colors together.
    let rgba = image::Rgba32FImage::from_fn(source.width(), source.height(), |x, y| {
        let [r, g, b, a] = source.get_pixel(x, y).0.map(|v| f32::from(v) / 255.);
        Rgba([r * a, g * a, b * a, a])
    });
    let scaled = resize(&rgba, side, side, FilterType::Lanczos3);
    RgbaImage::from_fn(side, side, |x, y| {
        let src = x as f32 - shift;
        let first = src.floor() as i32;
        let t = src - first as f32;
        let sample = |col: i32| {
            scaled
                .get_pixel_checked(col as u32, y)
                .map_or([0.; 4], |c| c.0)
        };
        let left = sample(first);
        let right = sample(first + 1);
        let [r, g, b, a]: [f32; 4] = std::array::from_fn(|i| left[i] + (right[i] - left[i]) * t);
        if a <= 0. {
            return Rgba([0; 4]);
        }
        // RenderImage expects straight BGRA.
        Rgba([b / a, g / a, r / a, a].map(|v| (v * 255.).round() as u8))
    })
}

#[test]
fn fractional_origin_shifts_coverage_without_darkening_the_tint() {
    let mut image = RgbaImage::new(5, 5);
    image.put_pixel(2, 2, Rgba([180, 100, 60, 255]));
    for (dx, cols) in [(-0.5, [1, 2]), (0.5, [2, 3]), (-1.5, [0, 1])] {
        let tile = scaled_tile(&image, 5, dx);
        for x in 0..5 {
            let expected = if cols.contains(&x) {
                [60, 100, 180, 128]
            } else {
                [0; 4]
            };
            assert_eq!(tile.get_pixel(x, 2).0, expected);
        }
    }
}
