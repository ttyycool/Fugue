//! Approximate regularMaterial inside a GPUI window. Prepaint specifies the
//! region, terminals contribute in paint order and the panel consumes the
//! resulting colours in that same frame. Never copy text or read the HWND.
use crate::{terminal::RenderedRow, theme::ThemeColors};
use gpui::{prelude::*, px, Bounds, Corners, Hsla, Pixels, RenderImage, Window};
use image::{Rgb, RgbImage, Rgba, RgbaImage};
use std::{cell::RefCell, rc::Rc, sync::Arc};

const STEP: f32 = 8.;
const HALO: u32 = 6;

#[derive(Clone, Default)]
pub(crate) struct Material(Rc<RefCell<State>>);

#[derive(Default)]
struct State {
    collecting: Option<Grid>,
    cached: Option<(RgbImage, bool, Arc<RenderImage>)>,
}

struct Grid {
    samples: RgbImage,
    start: [f32; 2],
    step: [f32; 2],
}

fn rgb(c: Hsla) -> Rgb<u8> {
    let c = c.to_rgb();
    Rgb([c.r, c.g, c.b].map(|v| (255. * v).round() as u8))
}

impl Grid {
    fn new(bounds: Bounds<Pixels>, paper: Hsla) -> Self {
        let axis = |origin: Pixels, size: Pixels| {
            let length = f32::from(size).max(1.);
            let n = (length / STEP).ceil() as u32;
            let step = length / n as f32;
            (
                n + HALO * 2,
                f32::from(origin) + (0.5 - HALO as f32) * step,
                step,
            )
        };
        let (w, x, dx) = axis(bounds.left(), bounds.size.width);
        let (h, y, dy) = axis(bounds.top(), bounds.size.height);
        Self {
            samples: RgbImage::from_pixel(w, h, rgb(paper)),
            start: [x, y],
            step: [dx, dy],
        }
    }

    fn indices(&self, axis: usize, from: Pixels, to: Pixels) -> std::ops::Range<u32> {
        let limit = [self.samples.width(), self.samples.height()][axis];
        let index = |p: Pixels| {
            (((f32::from(p) - self.start[axis]) / self.step[axis]).ceil() as u32).min(limit)
        };
        index(from)..index(to)
    }
}

// The neutral material already includes the default terminal paper under
// the dimmer. Retain only the difference, so changing themes or clearing a
// coloured TUI cannot leave a second layer of grey over the panel.
fn tint(samples: &RgbImage, dark: bool) -> RgbaImage {
    let (paper, surface) = if dark {
        ([13, 17, 23], [32, 34, 40])
    } else {
        ([247, 244, 251], [229, 230, 235])
    };
    let soft = image::imageops::blur(samples, 2.0);
    let (w, h) = (samples.width() - HALO * 2, samples.height() - HALO * 2);
    RgbaImage::from_fn(w, h, |x, y| {
        let s = soft.get_pixel(x + HALO, y + HALO);
        let channel = |i: usize| (s[i] as i32 + surface[i] - paper[i]).clamp(0, 255) as u8;
        // DirectX samples neighbouring texels on magnification. Fade the
        // perimeter to the underlying material before the rounded stroke.
        let edge = x == 0 || y == 0 || x + 1 == w || y + 1 == h;
        Rgba([
            channel(2),
            channel(1),
            channel(0),
            if edge { 0 } else { 40 },
        ])
    })
}

impl Material {
    pub(crate) fn clear(&self, window: &mut Window) {
        let mut state = self.0.borrow_mut();
        state.collecting = None;
        if let Some((_, _, image)) = state.cached.take() {
            let _ = window.drop_image(image);
        }
    }

    pub(crate) fn layer(&self, theme: ThemeColors, radius: f32) -> impl IntoElement {
        let prepare = self.clone();
        let paint = self.clone();
        gpui::canvas(
            move |bounds, _, _| {
                prepare.0.borrow_mut().collecting = Some(Grid::new(bounds, theme.background));
            },
            move |bounds, _, window, _| {
                let mut state = paint.0.borrow_mut();
                let Some(grid) = state.collecting.take() else {
                    return;
                };
                // Cursor blinking, list navigation and hover typically leave
                // the backdrop unchanged. Reuse the GPU tile for those frames.
                if !state
                    .cached
                    .as_ref()
                    .is_some_and(|(pixels, dark, _)| *dark == theme.dark && pixels == &grid.samples)
                {
                    if let Some((_, _, old)) = state.cached.take() {
                        let _ = window.drop_image(old);
                    }
                    let image = Arc::new(RenderImage::new([image::Frame::new(tint(
                        &grid.samples,
                        theme.dark,
                    ))]));
                    state.cached = Some((grid.samples, theme.dark, image));
                }
                let image = state.cached.as_ref().unwrap().2.clone();
                let _ = window.paint_image(bounds, Corners::all(px(radius)), image, 0, false);
            },
        )
        .absolute()
        .inset_0()
    }

    pub(crate) fn terminal(
        &self,
        clip: Bounds<Pixels>,
        scroll_clip: Option<std::ops::Range<Pixels>>,
        origin: gpui::Point<Pixels>,
        cell: gpui::Size<Pixels>,
        paper: Hsla,
        edge: crate::palette_options::Edge,
        background: Hsla,
        rows: &[RenderedRow],
    ) {
        let mut state = self.0.borrow_mut();
        let Some(grid) = state.collecting.as_mut() else {
            return;
        };
        let cols = grid.indices(0, clip.left(), clip.right());
        let lines = grid.indices(1, clip.top(), clip.bottom());
        if cols.is_empty() || lines.is_empty() {
            return;
        }
        let paper = rgb(paper);
        for y in lines {
            let py = grid.start[1] + y as f32 * grid.step[1];
            let row = ((py - f32::from(origin.y)) / f32::from(cell.height)).floor() as isize;
            // The server grid can be much narrower than the local pane
            // during a resize or while a peer owns its size. Match the
            // background runs that the terminal extends into its margins.
            let visible = rows.get(row as usize);
            let cells = if let Some(mask) = &scroll_clip {
                // During fractional scrolling the canvas clips both partial
                // rows at the viewport. Nothing is extended beyond this mask.
                visible.filter(|_| mask.contains(&gpui::px(py)))
            } else {
                visible.or_else(|| {
                    let end = if row < 0 { rows.first() } else { rows.last() };
                    end.filter(|r| crate::terminal::extend_row(edge, r, background))
                })
            };
            for x in cols.clone() {
                let px = grid.start[0] + x as f32 * grid.step[0];
                let col = ((px - f32::from(origin.x)) / f32::from(cell.width)).floor() as isize;
                let sample = cells.map_or(paper, |r| {
                    if let Some(c) = r.cells.get(col as usize) {
                        // Above and below the grid only the original paper
                        // extends, never selection, search highlights or ink.
                        if visible.is_none() {
                            return c.bg.map_or(paper, rgb);
                        }
                        let mut bg = c.search_bg.or_else(|| r.display_bg(col as usize)).map_or(paper, rgb);
                        // Only approximate ink coverage survives the low pass.
                        if !matches!(c.ch, ' ' | '\0') {
                            let fg = rgb(c.fg);
                            for i in 0..3 {
                                bg[i] = ((bg[i] as u16 * 4 + fg[i] as u16) / 5) as u8;
                            }
                        }
                        bg
                    } else {
                        let end = if col < 0 {
                            r.cells.first()
                        } else {
                            r.cells.last()
                        };
                        let fill = match end {
                            Some(c) if visible.is_some() && c.selected => {
                                r.display_bg(if col < 0 { 0 } else { r.cells.len() - 1 })
                            }
                            Some(c) if edge != crate::palette_options::Edge::Background => c.bg,
                            _ => None,
                        };
                        fill.map_or(paper, rgb)
                    }
                });
                grid.samples.put_pixel(x, y, sample);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gpui::{point, size};

    #[test]
    fn palette_samples_only_painted_layers_at_terminal_edges() {
        use crate::{palette_options::Edge, terminal::TerminalPane, theme::FugueTheme};
        let theme = FugueTheme::default_light();
        let (pane, _peer) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[48;2;21;48;80m\x1b[2J\x1b[HAA");
        pane.select_cells((0, 0), (99, 23));
        let (mut rows, ..) = pane.snapshot_lines(theme, Default::default());
        rows[0].cells[2].search_bg = Some(theme.ansi[1]);
        let paper = rgb(theme.background);
        let selection = rgb(theme.selection);
        let program = Rgb([21, 48, 80]);
        // Four sample rows and columns outside the grid, including corners.
        let panel = Bounds::new(point(px(0.), px(0.)), size(px(832.), px(224.)));
        let sample = |edge, offset: f32, mask| {
            let material = Material::default();
            material.0.borrow_mut().collecting = Some(Grid::new(panel, theme.background));
            material.terminal(
                panel, mask, point(px(16.), px(16. + offset)), size(px(8.), px(8.)),
                theme.background, edge, theme.background, &rows,
            );
            let grid = material.0.borrow_mut().collecting.take().unwrap();
            move |x: u32, y: u32| *grid.samples.get_pixel(HALO + x, HALO + y)
        };
        for edge in [Edge::Extend, Edge::Always, Edge::Background] {
            let pixel = sample(edge, 0., None);
            let padding = if edge == Edge::Background { paper } else { program };
            for x in [0, 2, 4, 49, 103] {
                assert_eq!(pixel(x, 1), padding);
                assert_eq!(pixel(x, 26), padding);
            }
            assert_eq!(pixel(0, 2), selection);
            assert_eq!(pixel(103, 25), selection);
            assert_eq!(pixel(4, 2), rgb(theme.ansi[1]));
            assert_eq!(pixel(5, 2), selection);
            assert_ne!(pixel(2, 2), selection);
        }
        let pixel = sample(Edge::Always, -5., Some(px(16.)..px(200.)));
        assert_eq!(pixel(0, 1), paper);
        assert_eq!(pixel(4, 1), paper);
        assert_eq!(pixel(4, 2), selection);
        assert_eq!(pixel(4, 25), paper);
    }

    #[test]
    fn samples_track_panel_edges_and_negative_coordinates() {
        let grid = Grid::new(
            Bounds::new(point(px(-35.), px(91.)), size(px(330.), px(487.))),
            gpui::rgb(0xffffff).into(),
        );
        assert_eq!(grid.indices(0, px(-35.), px(295.)), HALO..HALO + 42);
        assert_eq!(grid.indices(1, px(91.), px(578.)), HALO..HALO + 61);
        assert!(grid.indices(0, px(-120.), px(-90.)).is_empty());
        assert!(grid.indices(1, px(710.), px(750.)).is_empty());
    }

    #[test]
    fn neutral_paper_keeps_the_reference_colour_and_the_rim_clear() {
        for (dark, paper, bgra) in [
            (true, [13, 17, 23], [40, 34, 32, 40]),
            (false, [247, 244, 251], [235, 230, 229, 40]),
        ] {
            let layer = tint(&RgbImage::from_pixel(40, 44, Rgb(paper)), dark);
            assert_eq!(layer.dimensions(), (28, 32));
            assert_eq!(layer.get_pixel(9, 8).0, bgra);
            assert_eq!(layer.get_pixel(0, 8)[3], 0);
            assert_eq!(layer.get_pixel(20, 31)[3], 0);
        }
    }

    #[test]
    fn neighbouring_panes_mix_across_the_seam_and_preserve_rgb_order() {
        let samples = RgbImage::from_fn(48, 44, |x, _| {
            if x < 24 {
                Rgb([230, 33, 40])
            } else {
                Rgb([25, 70, 220])
            }
        });
        let layer = tint(&samples, false);
        let left = layer.get_pixel(4, 12);
        let right = layer.get_pixel(32, 12);
        assert!(left[2] > 190 && right[0] > 190);
        let seam = layer.get_pixel(18, 12);
        assert!(seam[2] > right[2] && seam[2] < left[2]);
        assert!(seam[0] > left[0] && seam[0] < right[0]);
    }
}
