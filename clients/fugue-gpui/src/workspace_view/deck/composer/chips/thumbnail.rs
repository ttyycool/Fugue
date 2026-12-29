//! One screen pixel per thumbnail pixel. Keep the original PNG for the prompt
//! and the lightbox, and upload only the small, centered crop to the atlas.
use gpui::{App, AppContext, Context, Entity, RenderImage};
use image::{imageops, ImageBuffer, Rgba, RgbaImage};
use std::sync::Arc;

pub(super) const HEIGHT: f32 = 56.;

pub(super) fn width(w: u32, h: u32) -> f32 {
    if w == 0 || h == 0 {
        return HEIGHT;
    }
    (HEIGHT * w as f32 / h as f32).round().clamp(42., 112.)
}

fn target(w: u32, h: u32, scale: f32) -> (u32, u32) {
    let scale = scale.max(1.);
    ((width(w, h) * scale).round() as u32, (HEIGHT * scale).round() as u32)
}

// Crop before filtering so a very wide or tall image never needs an equally
// extreme intermediate texture. Filter premultiplied channels to keep hidden
// RGB in transparent pixels from bleeding into a dark or light background.
fn filled(bgra: &[u8], w: u32, h: u32, scale: f32) -> Option<RgbaImage> {
    if w == 0 || h == 0 {
        return None;
    }
    let (tw, th) = target(w, h, scale);
    let source = ImageBuffer::<Rgba<u8>, _>::from_raw(w, h, bgra)?;
    let fit = (w as f64 / tw as f64).min(h as f64 / th as f64);
    let cw = (tw as f64 * fit).round().clamp(1., w as f64) as u32;
    let ch = (th as f64 * fit).round().clamp(1., h as f64) as u32;
    let (left, top) = ((w - cw) / 2, (h - ch) / 2);
    let mut crop = RgbaImage::from_fn(cw, ch, |x, y| *source.get_pixel(left + x, top + y));
    if (cw, ch) == (tw, th) {
        return Some(crop);
    }
    for pixel in crop.pixels_mut() {
        let a = pixel.0[3] as u16;
        if a < 255 {
            for v in &mut pixel.0[..3] {
                *v = ((*v as u16 * a + 127) / 255) as u8;
            }
        }
    }
    let mut small = imageops::resize(&crop, tw, th, imageops::FilterType::Lanczos3);
    for pixel in small.pixels_mut() {
        let a = pixel.0[3] as u16;
        if a < 255 {
            for v in &mut pixel.0[..3] {
                *v = if a == 0 { 0 } else { ((*v as u16 * 255 + a / 2) / a).min(255) as u8 };
            }
        }
    }
    Some(small)
}

pub(super) struct Thumbnail(pub(super) Arc<RenderImage>);

impl Thumbnail {
    pub(super) fn make(bgra: &[u8], w: u32, h: u32, scale: f32) -> Option<Self> {
        let pixels = filled(bgra, w, h, scale)?;
        Some(Self(Arc::new(RenderImage::new([image::Frame::new(pixels)]))))
    }

    // The draft can move to another conversation, finish sending, or be
    // discarded by the user. Release the atlas entry with its last owner.
    pub(super) fn mount(self, cx: &mut App) -> Entity<Self> {
        cx.new(|cx: &mut Context<Self>| {
            cx.on_release(|thumb, cx| {
                let bitmap = thumb.0.clone();
                cx.defer(move |cx| cx.drop_image(bitmap, None));
            })
            .detach();
            self
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounds_are_in_points_and_each_monitor_gets_whole_pixels() {
        assert_eq!(width(0, 50), 56.);
        assert_eq!(width(500, 0), 56.);
        assert_eq!(target(100, 800, 1.), (42, 56));
        assert_eq!(target(800, 100, 1.5), (168, 84));
        assert_eq!(target(100, 100, 0.8), (56, 56));
        assert_eq!(target(4, 3, 1.25), (94, 70));
    }

    #[test]
    fn cropping_keeps_the_center_and_preserves_channels() {
        for (w, h, start, end) in [
            (200, 56, (44, 0), (155, 55)),
            (42, 100, (0, 22), (41, 77)),
        ] {
            let source = RgbaImage::from_fn(w, h, |x, y| Rgba([x as u8, y as u8, 60, 255]));
            let out = filled(source.as_raw(), w, h, 1.).unwrap();
            assert_eq!(out.get_pixel(0, 0), source.get_pixel(start.0, start.1));
            assert_eq!(
                out.get_pixel(out.width() - 1, out.height() - 1),
                source.get_pixel(end.0, end.1)
            );
        }
    }

    #[test]
    fn tiny_transparent_images_fill_without_coloured_fringes() {
        let out = filled(&[255, 0, 0, 0, 0, 0, 255, 255], 2, 1, 2.).unwrap();
        assert_eq!(out.dimensions(), (224, 112));
        assert!(out.pixels().all(|p| p.0[0] == 0));
        assert!(out.pixels().any(|p| p.0[3] > 0 && p.0[3] < 255));
        assert!(filled(&[], 1, 1, 1.).is_none());
    }
}
