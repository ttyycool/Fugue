//! Cell-sized terminal graphics, matching TerminalCustomGlyphs.swift.
//! Avoid fallback font bearings, line gaps and PUA replacement boxes.
use super::*;
use gpui::PathBuilder;

pub(super) fn supported(ch: char) -> bool {
    matches!(ch as u32, 0x2580..=0x259f | 0xe0b0..=0xe0bf | 0xe0d2 | 0xe0d4)
}

// Rectangles in eighths of a cell. Adjacent pieces share coordinates,
// including at fractional DPI. Shade characters use ink opacity.
fn block(cp: u32, mut rect: impl FnMut(u32, u32, u32, u32, f32)) {
    match cp {
        0x2580 => rect(0, 0, 8, 4, 1.),
        0x2581..=0x2588 => rect(0, 0x2588 - cp, 8, 8, 1.),
        0x2589..=0x258f => rect(0, 0, 0x2590 - cp, 8, 1.),
        0x2590 => rect(4, 0, 8, 8, 1.),
        0x2591..=0x2593 => rect(0, 0, 8, 8, (cp - 0x2590) as f32 * 0.25),
        0x2594 => rect(0, 0, 8, 1, 1.),
        0x2595 => rect(7, 0, 8, 8, 1.),
        0x2596..=0x259f => {
            // Bits in reading order: upper left, upper right, lower left, lower right.
            let mask = [4, 8, 1, 13, 9, 7, 11, 2, 6, 14][(cp - 0x2596) as usize];
            for i in 0..4 {
                if mask & (1 << i) != 0 {
                    let x = i % 2 * 4;
                    let y = i / 2 * 4;
                    rect(x, y, x + 4, y + 4, 1.);
                }
            }
        }
        _ => unreachable!(),
    }
}

pub(super) fn paint(ch: char, cell: Bounds<Pixels>, ink: Hsla, window: &mut Window) {
    let cp = ch as u32;
    if cp <= 0x259f {
        let unit = size(cell.size.width / 8., cell.size.height / 8.);
        block(cp, |l, t, r, b, alpha| {
            let origin = cell.origin + point(unit.width * l as f32, unit.height * t as f32);
            let extent = size(unit.width * (r - l) as f32, unit.height * (b - t) as f32);
            window.paint_quad(fill(bounds(origin, extent), ink.opacity(alpha)));
        });
        return;
    }
    let w = f32::from(cell.size.width);
    let h = f32::from(cell.size.height);
    let mirror = matches!(
        cp,
        0xe0b2 | 0xe0b3 | 0xe0b6 | 0xe0b7 | 0xe0ba | 0xe0bb | 0xe0bd | 0xe0be | 0xe0d4
    );
    let at = |x: f32, y: f32| cell.origin + point(px(if mirror { w - x } else { x }), px(y));
    let stroke = cp % 2 == 1;
    let thickness = 1.;
    let mut path = if stroke {
        PathBuilder::stroke(px(thickness))
    } else {
        PathBuilder::fill()
    };
    match cp {
        0xe0b0..=0xe0b3 => {
            path.move_to(at(0., 0.));
            path.line_to(at(w, h / 2.));
            path.line_to(at(0., h));
        }
        0xe0b4..=0xe0b7 => {
            // Two cubic quarter circles with a straight stem on tall cells.
            let inset = if stroke { thickness / 2. } else { 0. };
            let r = (w.min(h / 2.) - inset).max(0.);
            let k = r * (std::f32::consts::SQRT_2 - 1.) * 4. / 3.;
            path.move_to(at(0., inset));
            path.cubic_bezier_to(at(r, inset + r), at(k, inset), at(r, inset + r - k));
            path.line_to(at(r, h - inset - r));
            path.cubic_bezier_to(
                at(0., h - inset),
                at(r, h - inset - r + k),
                at(k, h - inset),
            );
        }
        0xe0bc | 0xe0be => {
            path.move_to(at(0., 0.));
            path.line_to(at(w, 0.));
            path.line_to(at(0., h));
        }
        0xe0b8..=0xe0bf => {
            path.move_to(at(0., 0.));
            path.line_to(at(w, h));
            if !stroke {
                path.line_to(at(0., h));
            }
        }
        0xe0d2 | 0xe0d4 => {
            for edge in [0., h] {
                let y = if edge == 0. {
                    (h - thickness) / 2.
                } else {
                    (h + thickness) / 2.
                };
                path.move_to(at(0., edge));
                path.line_to(at(w, edge));
                path.line_to(at(w / 2., y));
                path.line_to(at(0., y));
                path.close();
            }
        }
        _ => unreachable!(),
    }
    if !stroke && cp <= 0xe0bf {
        path.close();
    }
    if let Ok(path) = path.build() {
        // A mitered arrow and diagonal strokes must not bleed into the
        // neighboring cell, including while the viewport is scrolling.
        window.with_content_mask(Some(gpui::ContentMask { bounds: cell }), |w| {
            w.paint_path(path, ink);
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn block_masks_cover_the_expected_fraction_without_overdraw() {
        let eighths = [
            4, 1, 2, 3, 4, 5, 6, 7, 8, 7, 6, 5, 4, 3, 2, 1, 4, 2, 4, 6, 1, 1, 2, 2, 2, 6, 4, 6, 6,
            2, 4, 6,
        ];
        for (i, expected) in eighths.into_iter().enumerate() {
            let mut pixels = [[0.; 8]; 8];
            block(0x2580 + i as u32, |l, t, r, b, alpha| {
                for y in t..b {
                    for x in l..r {
                        let pixel = &mut pixels[y as usize][x as usize];
                        assert_eq!(*pixel, 0.);
                        *pixel = alpha;
                    }
                }
            });
            assert_eq!(pixels.iter().flatten().sum::<f32>(), (expected * 8) as f32);
        }
    }

    #[test]
    fn only_the_fifty_custom_scalars_bypass_font_shaping() {
        assert_eq!(
            (0..=0xffff)
                .filter_map(char::from_u32)
                .filter(|&c| supported(c))
                .count(),
            50
        );
        for ch in ['A', '界', '─', '\u{e0c0}', '\u{e0d3}', '\u{1fb00}'] {
            assert!(!supported(ch));
        }
    }

    #[test]
    fn concealed_cells_preserve_grid_width_paper_and_source_text() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("\x1b[44;8me\u{301}界█\u{e0b0}\x1b[28mX".as_bytes());
        pane.select_cells((0, 0), (5, 0));
        let theme = FugueTheme::default_light();
        let (rows, cursor, ..) = pane.snapshot_lines(theme, Default::default());
        assert_eq!(cursor, (6, 0));
        let row = &rows[0];
        assert!(row.clusters.is_empty());
        assert!(row.cells[..5]
            .iter()
            .all(|c| c.ch == '\0' && c.bg == Some(theme.ansi[4])));
        assert!(row.cells[1].wide && row.cells[2].wide_spacer);
        assert_eq!(row.cells[5].ch, 'X');
        assert_eq!(
            pane.selected_text().as_deref(),
            Some("e\u{301}界█\u{e0b0}X")
        );
    }

    #[test]
    fn all_underline_variants_keep_the_mac_single_stroke() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[4m \x1b[4:2m \x1b[4:3m \x1b[4:4m \x1b[4:5m \x1b[24;9m ");
        let (rows, ..) = pane.snapshot_lines(FugueTheme::default_light(), Default::default());
        assert!(rows[0].cells[..5].iter().all(|c| c.underline));
        assert!(!rows[0].cells[5].underline && rows[0].cells[5].strikeout);
    }
}
