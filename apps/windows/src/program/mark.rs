//! SettingsCommandMark.swift. The gap reveals the surface underneath the
//! program tile, including the selection tint and any overlapping icons.
use gpui::{div, prelude::*, px, FontWeight, Hsla, SharedString};
use unicode_segmentation::UnicodeSegmentation;

pub(crate) fn command_letter(name: &str) -> SharedString {
    name.trim()
        .graphemes(true)
        .next()
        .unwrap_or("?")
        .to_uppercase()
        .into()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub(crate) struct Mark {
    // The program atlas includes one extra point on each side of a tab tile.
    frame: u8,
    inset: u8,
}

impl Mark {
    pub(crate) fn tab(prominent: bool) -> Self {
        Self {
            frame: if prominent { 24 } else { 20 },
            inset: 1,
        }
    }

    pub(super) fn plain(side: f32) -> Self {
        Self {
            frame: side.round() as u8,
            inset: 0,
        }
    }

    fn size(self) -> f32 {
        if self.frame - 2 * self.inset < 20 {
            9.5
        } else {
            11.
        }
    }

    fn reach(self) -> f32 {
        3.5 - f32::from(self.inset)
    }

    // Coordinates of the rounded cutout in the final image, including
    // the 1.5 point gap. The same mask applies to tinted SVG shell tiles.
    fn hole(self, width: f32) -> (f32, f32, f32) {
        let scale = width / f32::from(self.frame);
        let start = width + (self.reach() - self.size() - 1.5) * scale;
        (start, (self.size() + 3.) * scale, 5. * scale)
    }

    pub(super) fn cut(self, pixels: &mut image::RgbaImage) {
        let (start, width, radius) = self.hole(pixels.width() as f32);
        let center = start + width * 0.5;
        let edge = |i: u32| ((i as f32 + 0.5 - center).abs() - (width * 0.5 - radius)).max(0.);
        for (x, y, p) in pixels.enumerate_pixels_mut() {
            let outside = (edge(x).hypot(edge(y)) - radius + 0.5).clamp(0., 1.);
            p[3] = (f32::from(p[3]) * outside).round() as u8;
        }
    }

    pub(crate) fn svg_mask(self) -> String {
        let (start, width, radius) = self.hole(24.);
        format!(
            r##"<defs><mask id="command" maskUnits="userSpaceOnUse" x="0" y="0" width="24" height="24"><rect width="24" height="24" fill="white"/><rect x="{start}" y="{start}" width="{width}" height="{width}" rx="{radius}" fill="black"/></mask></defs>"##
        )
    }

    pub(crate) fn draw(
        self,
        letter: SharedString,
        frame: f32,
        ink: Hsla,
        paper: Hsla,
    ) -> gpui::Div {
        let scale = frame / f32::from(self.frame);
        let side = self.size() * scale;
        let offset = px(-self.reach() * scale);
        div()
            .absolute()
            .bottom(offset)
            .right(offset)
            .min_w(px(side))
            .h(px(side))
            .rounded(px(3.5 * scale))
            .bg(ink)
            .text_color(paper)
            .text_size(px((self.size() - 3.) * scale))
            .line_height(px(side))
            .font_weight(FontWeight::BOLD)
            .flex()
            .items_center()
            .justify_center()
            .whitespace_nowrap()
            .child(letter)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn initial_is_the_first_complete_grapheme() {
        for (name, expected) in [
            ("  studio", "S"),
            ("\n e\u{301}quipe", "E\u{301}"),
            ("🧑🏽‍💻 Dev", "🧑🏽‍💻"),
            ("ßeta", "SS"),
            (" 构建", "构"),
            (" \t", "?"),
        ] {
            assert_eq!(command_letter(name).as_ref(), expected);
        }
    }

    #[test]
    fn transparent_gap_scales_with_the_tile_and_preserves_the_far_edge() {
        assert_eq!(Mark::tab(false).size(), 9.5);
        assert_eq!(Mark::plain(20.).size(), 11.);
        for mark in [
            Mark::tab(false),
            Mark::tab(true),
            Mark::plain(16.),
            Mark::plain(22.),
        ] {
            for scale in [1., 1.25, 2.] {
                let side = (f32::from(mark.frame) * scale).round() as u32;
                let mut pixels =
                    image::RgbaImage::from_pixel(side, side, image::Rgba([0, 0, 0, 220]));
                mark.cut(&mut pixels);
                let alpha = |x, y| pixels.get_pixel(x, y)[3];
                assert_eq!(alpha(side - 1, side - 1), 0);
                assert_eq!(alpha(0, side - 1), 220);
                assert_eq!(alpha(side - 1, 0), 220);
                let start = mark.hole(side as f32).0.ceil() as u32;
                assert!(alpha(start, start) > 128);
                assert!(alpha(side - 1, start) < 32);
            }
        }
    }
}
