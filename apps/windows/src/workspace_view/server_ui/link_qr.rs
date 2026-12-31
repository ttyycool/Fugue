//! Mac pairing and Web Shell cards have a fixed image frame and an outer
//! white margin. Use that margin instead of reserving it a second time
//! inside the image. Keep all modules the same width in physical pixels.
use super::*;
use qrcode::{Color, EcLevel, QrCode};

#[derive(Clone, Copy)]
pub(super) enum Tile {
    Pairing,
    Web,
}

fn edge(start: f32, side: f32, index: usize, count: usize, scale: f32) -> f32 {
    let available = side * scale;
    let pitch = (available / count as f32).floor();
    let margin = (available - pitch * count as f32) / 2.;
    ((start * scale + margin).round() + pitch * index as f32) / scale
}

impl Tile {
    fn correction(self, value: &str) -> EcLevel {
        match self {
            Self::Web if value.len() > 260 => EcLevel::L,
            _ => EcLevel::M,
        }
    }

    pub(super) fn render(self, value: &str, border: Hsla) -> gpui::Div {
        let side: f32 = match self {
            Self::Pairing => 132.,
            Self::Web => 140.,
        };
        let Ok(code) = QrCode::with_error_correction_level(value, self.correction(value)) else {
            return div();
        };
        // Never drop entire columns if an unusually dense code needs more
        // than the default frame even at one pixel per module.
        let side = side.max(code.width() as f32);
        let image = gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, _| {
                let scale = window.scale_factor();
                let n = code.width();
                let pos = |origin: gpui::Pixels, i| px(edge(f32::from(origin), side, i, n, scale));
                for y in 0..n {
                    let top = pos(bounds.top(), y);
                    let bottom = pos(bounds.top(), y + 1);
                    let mut x = 0;
                    while x < n {
                        if code[(x, y)] == Color::Light {
                            x += 1;
                            continue;
                        }
                        let start = x;
                        while x < n && code[(x, y)] == Color::Dark {
                            x += 1;
                        }
                        let left = pos(bounds.left(), start);
                        let right = pos(bounds.left(), x);
                        window.paint_quad(gpui::fill(
                            gpui::Bounds::new(
                                gpui::point(left, top),
                                gpui::size(right - left, bottom - top),
                            ),
                            rgb(0),
                        ));
                    }
                }
            },
        )
        .size(px(side))
        .flex_shrink_0();
        div()
            .size(px(side + 16.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(8.))
            .bg(rgb(0xffffff))
            .when(matches!(self, Self::Web), |d| {
                d.rounded(px(10.)).border_1().border_color(border)
            })
            .child(image)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_long_web_links_use_lower_correction() {
        assert_eq!(Tile::Web.correction(&"x".repeat(260)), EcLevel::M);
        assert_eq!(Tile::Web.correction(&"中".repeat(87)), EcLevel::L);
        assert_eq!(Tile::Pairing.correction(&"x".repeat(320)), EcLevel::M);
    }

    #[test]
    fn application_decoder_reads_pairing_codes_at_native_size() {
        for route in [String::new(), "route-".repeat(31)] {
            let url = format!("https://relay.example/{route}/mobile?token=fixture-token-only");
            let code = QrCode::new(&url).unwrap();
            let n = code.width();
            let at = |i| edge(8., 132., i, n, 1.) as usize;
            let pitch = at(1) - at(0);
            let mut source = rqrr::PreparedImage::prepare_from_greyscale(148, 148, |x, y| {
                if x >= at(0)
                    && x < at(n)
                    && y >= at(0)
                    && y < at(n)
                    && code[((x - at(0)) / pitch, (y - at(0)) / pitch)] == Color::Dark
                {
                    0
                } else {
                    255
                }
            });
            assert!(source
                .detect_grids()
                .iter()
                .any(|grid| { grid.decode().is_ok_and(|(_, text)| text == url) }));
        }
    }

    #[test]
    fn modules_use_the_largest_uniform_pixel_pitch_at_fractional_dpi() {
        for (side, n) in [(132., 33), (132., 61), (140., 41)] {
            for scale in [1., 1.25, 1.5, 2.] {
                let at = |i| (edge(20.5, side, i, n, scale) * scale).round() as i32;
                let widths = (0..n).map(|i| at(i + 1) - at(i)).collect::<Vec<_>>();
                let pitch = (side * scale) as i32 / n as i32;
                assert!(pitch >= 2 && widths.iter().all(|w| *w == pitch));
                let center = (at(0) + at(n)) as f32 / 2.;
                assert!((center - (20.5 + side / 2.) * scale).abs() <= 0.51);
            }
        }
    }
}
