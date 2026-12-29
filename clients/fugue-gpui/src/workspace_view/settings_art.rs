//! Settings art is supplied at 2x or higher. Resolve it at the actual monitor
//! scale so a 20 point icon never relies on a single GPU texture sample.
use gpui::{canvas, px, IntoElement, RenderImage, Styled};
use crate::icon_pixels::scaled_pixels;
use image::{Rgba, RgbaImage};
use std::{
    collections::HashMap,
    sync::{Arc, LazyLock, Mutex},
};

// Draw the two symbol tiles at four samples per axis before applying the same
// coverage filter as the supplied art. Tiny strokes otherwise alias at 100% DPI.
fn symbol_tile(bytes: &[u8], side: u32) -> RgbaImage {
    let tree = resvg::usvg::Tree::from_data(bytes, &Default::default()).expect("settings SVG");
    let mut pixmap = resvg::tiny_skia::Pixmap::new(side, side).unwrap();
    let scale = side as f32 / tree.size().width();
    let transform = resvg::tiny_skia::Transform::from_scale(scale, scale);
    resvg::render(&tree, transform, &mut pixmap.as_mut());
    RgbaImage::from_fn(side, side, |x, y| {
        let c = pixmap.pixel(x, y).unwrap().demultiply();
        Rgba([c.red(), c.green(), c.blue(), c.alpha()])
    })
}

type Cache = HashMap<(usize, u32), Arc<RenderImage>>;
fn sprite(bytes: &'static [u8], side: u32) -> Arc<RenderImage> {
    static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Default::default);
    // Every source is an embedded image with a process-lifetime address.
    let key = (bytes.as_ptr() as usize, side);
    let mut cache = CACHE.lock().unwrap();
    if let Some(icon) = cache.get(&key) {
        return icon.clone();
    }
    let source = if bytes.starts_with(b"<svg") {
        symbol_tile(bytes, side * 4)
    } else {
        image::load_from_memory(bytes)
            .expect("embedded settings icon")
            .into_rgba8()
    };
    let pixels = scaled_pixels(&source, side);
    let icon = Arc::new(RenderImage::new([image::Frame::new(pixels)]));
    if cache.len() >= 256 {
        cache.clear();
    }
    cache.insert(key, icon.clone());
    icon
}

pub(super) fn artwork(bytes: &'static [u8], size: f32) -> impl IntoElement {
    canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let side = (f32::from(bounds.size.width) * window.scale_factor()).round() as u32;
            if side > 0 {
                let _ =
                    window.paint_image(bounds, Default::default(), sprite(bytes, side), 0, false);
            }
        },
    )
    .size(px(size))
    .flex_shrink_0()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filtering_preserves_translucent_edges_and_bgra_channels() {
        let input = RgbaImage::from_fn(2, 2, |x, _| {
            if x == 0 {
                Rgba([253, 129, 30, 255])
            } else {
                Rgba([0; 4])
            }
        });
        assert_eq!(
            scaled_pixels(&input, 1).get_pixel(0, 0).0,
            [30, 129, 253, 128]
        );
    }
    #[test]
    fn symbol_tiles_have_transparent_corners_and_blue_gradients() {
        for source in [
            include_bytes!("../../assets/settings/Search.svg").as_slice(),
            include_bytes!("../../assets/settings/Schedules.svg").as_slice(),
        ] {
            let pixels = scaled_pixels(&symbol_tile(source, 80), 20);
            assert!(pixels.get_pixel(0, 0)[3] < 10);
            let top = pixels.get_pixel(10, 2);
            let bottom = pixels.get_pixel(10, 17);
            assert!(top[0] > 235 && top[1] > bottom[1] + 20 && top[2] < 110);
            assert!(pixels.pixels().filter(|p| p[2] > 200).count() > 18);
        }
    }

    #[test]
    fn cached_icons_distinguish_appearance_and_monitor_scale() {
        let light = include_bytes!("../../assets/settings/Terminal-light.png");
        let dark = include_bytes!("../../assets/settings/Terminal-dark.png");
        let icon = sprite(light, 20);
        assert!(Arc::ptr_eq(&icon, &sprite(light, 20)));
        assert!(!Arc::ptr_eq(&icon, &sprite(dark, 20)));
        for size in [25, 30, 40] {
            assert!(!Arc::ptr_eq(&icon, &sprite(light, size)));
        }
    }
}
