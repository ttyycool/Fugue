//! Rotate the existing DirectWrite glyphs in a lifted sidebar caption.
//! GPUI exposes a transform on SVGs but not on glyph or emoji sprites.
//! Map device-pixel centres back into the unrotated line and merge adjacent
//! samples that select the same atlas position. This keeps shaping, font
//! fallback, antialiasing and the ticker clock shared with the level row.
use super::*;

// Device pixel intervals are half open. Every seam lies between pixels,
// including when the display uses a fractional scale factor.
fn bands<T: Copy + PartialEq>(
    start: i32,
    end: i32,
    sample: impl Fn(i32) -> T,
) -> impl Iterator<Item = (i32, i32, T)> {
    let mut next = start;
    std::iter::from_fn(move || {
        if next >= end {
            return None;
        }
        let from = next;
        let value = sample(from);
        next += 1;
        while next < end && sample(next) == value {
            next += 1;
        }
        Some((from, next, value))
    })
}

#[derive(Clone, Copy)]
struct Rotation {
    sin: f32,
    inset: f32,
    pivot: (f32, f32),
}

impl Rotation {
    fn new(degrees: f32, pivot: (f32, f32)) -> Self {
        let (sin, cos) = degrees.to_radians().sin_cos();
        Self {
            sin,
            inset: 1. - cos,
            pivot,
        }
    }

    // Output minus source, from the inverse rotation around the card.
    fn offset(self, x: f32, y: f32) -> (f32, f32) {
        let (x, y) = (x - self.pivot.0, y - self.pivot.1);
        (self.inset * x - self.sin * y, self.sin * x + self.inset * y)
    }
}

pub(super) fn paint(
    window: &mut Window,
    line: &gpui::ShapedLine,
    bounds: gpui::Bounds<Pixels>,
    tilt: session_header::Tilt,
    left: f32,
    scroll_x: f32,
    room: f32,
    fade: bool,
    ink: impl Fn(usize) -> Hsla,
) {
    let scale = window.scale_factor();
    let width = (room * scale).round() as i32;
    let height = (f32::from(bounds.size.height) * scale).round() as i32;
    if width <= 0 || height <= 0 {
        return;
    }
    let mid = height as f32 * 0.5;
    let baseline = mid + f32::from(line.ascent - line.descent) * scale * 0.5;
    let rotation = Rotation::new(tilt.degrees(), (tilt.pivot_x(left) * scale, mid));
    let em = f32::from(line.font_size) * scale;
    let mask_width = if fade { (6. * scale).round() as i32 } else { 0 }.min(width);

    // DirectWrite has one vertical raster position per pixel on Windows.
    // At the maximum 3 degree swing the cosine correction across half a
    // 30 pt caption is only 0.02 pt, so share a baseline within each band.
    let columns: Vec<_> = bands(0, width, |i| {
        let (_, dy) = rotation.offset(i as f32 + 0.5, mid);
        let alpha = if i < width - mask_width {
            1.
        } else {
            ((width - i) as f32 - 0.5) / mask_width as f32
        };
        ((baseline + dy).floor(), alpha)
    })
    .collect();

    window.paint_layer(bounds, |w| {
        for run in &line.runs {
            for glyph in &run.glyphs {
                let x = (scroll_x + f32::from(glyph.position.x)) * scale;
                // Include overhangs and combining marks on both sides.
                if x - em > width as f32 || x + 2. * em < 0. {
                    continue;
                }
                let color = ink(glyph.index);
                let precision = if glyph.is_emoji { 1. } else { 4. };
                for &(lo, hi, (y, alpha)) in &columns {
                    if hi as f32 <= x - em || lo as f32 >= x + 2. * em {
                        continue;
                    }
                    let center = x.clamp(lo as f32, hi as f32);
                    let rows = bands(0, height, |j| {
                        let (dx, _) = rotation.offset(center, j as f32 + 0.5);
                        ((x + dx) * precision).floor() / precision
                    });
                    for (top, bottom, shifted) in rows {
                        let clip = gpui::Bounds::new(
                            bounds.origin
                                + gpui::point(px(lo as f32 / scale), px(top as f32 / scale)),
                            gpui::size(
                                px((hi - lo) as f32 / scale),
                                px((bottom - top) as f32 / scale),
                            ),
                        );
                        // Sample just inside the chosen subpixel bucket so
                        // floating point round trips cannot select its neighbour.
                        let origin = bounds.origin
                            + gpui::point(px((shifted + 0.01) / scale), px((y + 0.01) / scale));
                        w.with_content_mask(Some(gpui::ContentMask { bounds: clip }), |w| {
                            if glyph.is_emoji {
                                let _ =
                                    w.paint_emoji(origin, run.font_id, glyph.id, line.font_size);
                            } else {
                                let _ = w.paint_glyph(
                                    origin,
                                    run.font_id,
                                    glyph.id,
                                    line.font_size,
                                    color.opacity(alpha),
                                );
                            }
                        });
                    }
                }
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rotated_pixels_share_a_pivot_and_move_inside_each_glyph() {
        for angle in [-3., -1.5, 1.5, 3.] {
            let r = Rotation::new(angle, (120., 15.));
            assert_eq!(r.offset(120., 15.), (0., 0.));
            let top = r.offset(40., 9.);
            let bottom = r.offset(40., 21.);
            assert!((top.0 - bottom.0) * angle.signum() > 0.3);
            let right = r.offset(52., 9.);
            assert!((right.1 - top.1) * angle.signum() > 0.3);
            for (x, y) in [(40., 9.), (52., 21.), (195., 12.)] {
                let (dx, dy) = r.offset(x, y);
                let back = Rotation::new(-angle, r.pivot).offset(x - dx, y - dy);
                assert!((dx + back.0).abs() < 0.001 && (dy + back.1).abs() < 0.001);
            }
        }
    }

    #[test]
    fn band_edges_never_duplicate_or_skip_pixels_across_scales() {
        for scale in [1., 1.25, 1.5, 1.75, 2.] {
            let count = (30.0_f32 * scale).round() as i32;
            let rotation = Rotation::new(3., (120. * scale, count as f32 / 2.));
            let phase = |y: i32| (rotation.offset(30., y as f32 + 0.5).0 * 4.).floor() as i32;
            let mut next = 0;
            let mut steps = 0;
            for (lo, hi, sample) in bands(0, count, phase) {
                assert_eq!(lo, next);
                assert!(hi > lo && (lo..hi).all(|y| phase(y) == sample));
                next = hi;
                steps += 1;
            }
            assert_eq!(next, count);
            assert!(steps > 2 && steps < count);
        }
    }
}
