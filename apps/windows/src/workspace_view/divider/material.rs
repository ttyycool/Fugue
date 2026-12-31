//! DividerView's separator plane uses the same compact material recipe for
//! tiled glass panes and for splits inside a floating group.
use super::super::pane_material::catalog;
use super::*;

#[derive(Clone, Copy)]
pub(super) struct Separator {
    ink: Hsla,
    width: f32,
}

fn content(theme: &FugueTheme) -> Hsla {
    let role = &catalog()["themePalettes"][&theme.id]["roles"]["content"];
    let channels = ["red", "green", "blue"].map(|name| role[name].as_f64());
    match channels {
        [Some(r), Some(g), Some(b)] => crate::terminal_colors::output(
            [r, g, b].map(|v| v * 255.),
            role["colorSpace"] == "display-p3",
        ),
        _ => theme.foreground,
    }
}

// GPUI quads use source-over compositing. Resolve the two themed blends
// against the terminal surface. For pure black plusDarker and pure white
// plusLighter, source-over already produces the native result.
fn blended(back: Hsla, front: Hsla, mode: &str) -> Hsla {
    let component = |b: f32, f: f32| match mode {
        "overlay" if b < 0.5 => 2. * b * f,
        "overlay" => 1. - 2. * (1. - b) * (1. - f),
        "plusDarker" => (b + f - 1.).max(0.),
        _ => f,
    };
    let b = back.to_rgb();
    let f = front.to_rgb();
    gpui::Rgba {
        r: component(b.r, f.r),
        g: component(b.g, f.g),
        b: component(b.b, f.b),
        a: f.a,
    }
    .into()
}

pub(super) fn separator(theme: &FugueTheme, tinted: bool, active: bool) -> Separator {
    let mode = if tinted { "blendTheme" } else { "modern" };
    let appearance = if theme.dark { "dark" } else { "light" };
    let state = if active { "active" } else { "inactive" };
    let node = &catalog()["styles"][mode][appearance][state]["compact"]["paneDividers"];
    let color = if tinted {
        blended(
            theme.background,
            content(theme),
            node["blendMode"].as_str().unwrap_or_default(),
        )
    } else if theme.dark {
        gpui::white()
    } else {
        gpui::black()
    };
    Separator {
        ink: color.opacity(node["opacity"].as_f64().unwrap_or_default() as f32),
        width: node["lineWidth"].as_f64().unwrap_or_default() as f32,
    }
}

impl Separator {
    // Snap once in device pixels. With a top-left origin, odd-width
    // strokes fall to the right or below the boundary on both axes.
    fn stroke(self, center: f32, scale: f32) -> (f32, f32, Hsla) {
        let physical = self.width * scale;
        let start = ((center * scale).round() - (physical / 2.).floor()) / scale;
        let occupied = physical.ceil().max(1.);
        (
            start,
            occupied / scale,
            self.ink.opacity(physical / occupied),
        )
    }
    pub(super) fn paint(self, mut bounds: Bounds<Pixels>, columns: bool, w: &mut Window) {
        let center = bounds.center();
        let (origin, width, ink) = self.stroke(
            if columns { center.x } else { center.y }.into(),
            w.scale_factor(),
        );
        if columns {
            bounds.origin.x = px(origin);
            bounds.size.width = px(width);
        } else {
            bounds.origin.y = px(origin);
            bounds.size.height = px(width);
        }
        w.paint_quad(gpui::fill(bounds, ink));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn material_tracks_tint_appearance_and_activation() {
        for theme in [FugueTheme::default_light(), FugueTheme::default_dark()] {
            for (tinted, active, alpha) in [
                (true, true, if theme.dark { 1. } else { 0.1 }),
                (true, false, 0.05),
                (false, true, 0.7),
                (false, false, if theme.dark { 0.55 } else { 0.4 }),
            ] {
                let line = separator(&theme, tinted, active);
                assert_eq!(line.width, if theme.dark && !active { 0.5 } else { 1. });
                assert!((line.ink.a - alpha).abs() < 0.0001);
                if !tinted {
                    assert_eq!(line.ink.l, if theme.dark { 1. } else { 0. });
                }
            }
        }
    }

    #[test]
    fn stroke_preserves_coverage_and_snaps_to_device_grid() {
        for width in [0.5, 1.] {
            let line = Separator {
                ink: gpui::white().opacity(0.4),
                width,
            };
            for scale in [1., 1.25, 1.5, 2.] {
                let (left, size, ink) = line.stroke(320., scale);
                assert_eq!(left * scale, 320. * scale - (width * scale / 2.).floor());
                assert!((size * ink.a - width * 0.4).abs() < 0.0001);
            }
        }
    }
}
