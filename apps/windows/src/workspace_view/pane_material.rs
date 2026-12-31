//! Match PanePresentation and WorkspaceMaterialRecipes.contentOpacity.
//! A window losing activation does not change which pane is selected.
use super::*;
use crate::theme::ThemeColors;
use serde_json::Value;
use std::sync::OnceLock;

pub(super) fn catalog() -> &'static Value {
    static MATERIALS: OnceLock<Value> = OnceLock::new();
    MATERIALS.get_or_init(|| {
        let mut json = Vec::new();
        lzfse_rust::decode_bytes(
            include_bytes!("../../../../shared/resources/InterfaceMaterials/catalog.json.lzfse"),
            &mut json,
        )
        .expect("bundled interface materials");
        serde_json::from_slice(&json).expect("interface material catalog")
    })
}

fn content_opacity(
    p: &FuguePreferences,
    dark: bool,
    active: bool,
    focused: bool,
    floating: bool,
) -> f32 {
    if !p.behavior.fade.content() || (active && focused) {
        return 1.;
    }
    let compact = p.pane_style == PaneStyle::Compact;
    if active && !p.glass {
        return if floating || dark || compact {
            0.7
        } else {
            0.6
        };
    }
    let mode = match (p.glass, p.tint_with_theme) {
        (false, true) => "useTheme",
        (false, false) => "system",
        (true, true) => "blendTheme",
        (true, false) => "modern",
    };
    let style = if compact || (floating && p.glass) {
        "compact"
    } else {
        "comfortable"
    };
    let node = &catalog()["styles"][mode][if dark { "dark" } else { "light" }]
        [if active { "active" } else { "inactive" }][style];
    let layer = |name: &str| {
        let plain = &node["panesWithoutGlass"][name];
        if !p.pane_glass && plain.is_object() {
            plain
        } else {
            &node[name]
        }
    };
    let base = layer("pane")["contentOpacity"].as_f64();
    let selected = focused && (active || !p.glass || !p.pane_glass);
    let alpha = if selected {
        layer("activePane")["contentOpacity"].as_f64().or(base)
    } else {
        base
    };
    alpha.unwrap_or(1.) as f32
}

// Source-over inversion from PaneFadePaint. A solid tint on top of the
// finished terminal must leave the measured inactive paper unchanged.
fn source_surface(target: Hsla, tint: Hsla, alpha: f32) -> Hsla {
    if alpha >= 1. || alpha <= 0. || target == tint {
        return target;
    }
    let q = |t: f32, u: f32| (((t - (1. - alpha) * u) / alpha).clamp(0., 1.) * 255.).round() / 255.;
    let t = target.to_rgb();
    let u = tint.to_rgb();
    gpui::Rgba {
        r: q(t.r, u.r),
        g: q(t.g, u.g),
        b: q(t.b, u.b),
        a: t.a,
    }
    .into()
}

#[derive(Clone, Copy)]
pub(super) struct Paint {
    pub(super) surface: Hsla,
    border: Hsla,
    pub(super) header: Option<Hsla>,
    pub(super) opacity: f32,
    pub(super) canvas_alpha: f32,
    pub(super) delegates_background: bool,
    tint: Option<Hsla>,
}

impl Paint {
    pub(super) fn new(
        p: &FuguePreferences,
        theme: ThemeColors,
        window_active: bool,
        focused: bool,
        floating: bool,
        program: Option<Hsla>,
    ) -> Self {
        let active = window_active || !p.behavior.inactive_windows;
        let faded = (!focused || !active) && p.behavior.fade.surface();
        let opacity = content_opacity(p, theme.dark, active, focused, floating);
        let compact = p.pane_style == PaneStyle::Compact;
        // WorkspaceView uses the material's own outline even if a terminal
        // program has supplied a custom background.
        let native = p.glass || (!active && faded);
        let material = native && program.is_none();
        let border = if native {
            gpui::transparent_black()
        } else {
            crate::chrome::toolbar::ink(theme.border)
        };
        let background = program.unwrap_or_else(|| {
            if p.glass && p.pane_glass {
                hsla(0., 0., if theme.dark { 0. } else { 1. }, 0.32)
            } else if !faded {
                theme.background
            } else if floating {
                theme.floating_inactive_surface
            } else if compact {
                theme.compact_inactive_surface
            } else {
                theme.inactive_surface
            }
        });
        let header = (!material).then(|| {
            if faded && compact && !floating && program.is_none() {
                theme.compact_inactive_header_surface
            } else {
                background
            }
        });
        let tint = (!material && opacity < 1.).then(|| {
            let color = if floating || compact {
                if p.glass || !p.tint_with_theme {
                    rgb(if theme.dark { 0x242426 } else { 0xececee }).into()
                } else {
                    theme.window_surface
                }
            } else if p.glass {
                rgb(if theme.dark {
                    if p.pane_glass {
                        0x1b1b1d
                    } else {
                        0x303033
                    }
                } else if p.tint_with_theme {
                    0xf8f8fa
                } else {
                    0xfbfbfb
                })
                .into()
            } else {
                theme.inactive_surface
            };
            // Floating decorations use an 8-bit offscreen alpha.
            let alpha = if floating {
                (opacity * 255.).round() / 255.
            } else {
                opacity
            };
            color.opacity(1. - alpha)
        });
        let surface = match tint {
            Some(ink) if faded && program.is_none() => source_surface(background, ink, opacity),
            _ => background,
        };
        Self {
            surface,
            border,
            header,
            opacity,
            canvas_alpha: if material { opacity } else { 1. },
            delegates_background: material,
            tint,
        }
    }

    // Keep the one-point content inset stable for terminal layout, including
    // during pane transitions. Compact cards have a half-point stroke and
    // their outside edges extend beyond the viewport on macOS.
    pub(super) fn frame(
        self,
        card: gpui::Stateful<gpui::Div>,
        compact: bool,
        tiled: Option<(Rect, Rect)>,
        corners: gpui::Corners<Pixels>,
    ) -> gpui::Stateful<gpui::Div> {
        let card = card.border_1();
        if !compact {
            return card.border_color(self.border);
        }
        let card = card.border_color(gpui::transparent_black());
        if self.border.a == 0. {
            return card;
        }
        card.child(
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, window, _| {
                    let (width, alpha) = hairline(window.scale_factor());
                    let edges = compact_edges(tiled, width);
                    window.paint_quad(
                        gpui::outline(
                            bounds.dilate(px(1.)),
                            self.border.opacity(alpha),
                            gpui::BorderStyle::default(),
                        )
                        .border_widths(edges)
                        .corner_radii(corners),
                    );
                },
            )
            .absolute()
            .inset_0(),
        )
    }

    pub(super) fn overlay(self, corners: gpui::Corners<Pixels>) -> Option<gpui::AnyElement> {
        // Paint after the glyphs, ANSI backgrounds and search highlights.
        // No hitbox, so a dimmed terminal still receives the first click.
        self.tint.map(|ink| {
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, w, _| {
                    w.paint_quad(gpui::fill(bounds, ink).corner_radii(corners));
                },
            )
            .absolute()
            .inset_0()
            .into_any_element()
        })
    }
}

// Below 2x, cover one physical pixel at proportional opacity.
fn hairline(scale: f32) -> (Pixels, f32) {
    (px((1. / scale).max(0.5)), (0.5 * scale).min(1.))
}

fn compact_edges(tiled: Option<(Rect, Rect)>, width: Pixels) -> gpui::Edges<Pixels> {
    let Some((frame, area)) = tiled else {
        // Floating cards keep all four edges.
        return width.into();
    };
    let edge = |inset: f32| if inset > 0.5 { width } else { px(0.) };
    gpui::Edges {
        left: edge(frame.x - area.x),
        top: edge(frame.y - area.y),
        right: edge(area.x + area.w - frame.x - frame.w),
        bottom: edge(area.y + area.h - frame.y - frame.h),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::palette_options::Fade;

    #[test]
    fn card_border_uses_the_theme_unless_the_native_surface_owns_it() {
        let mut p = FuguePreferences::default();
        p.behavior.fade = Fade::Both;
        p.behavior.inactive_windows = true;
        for theme in [
            FugueTheme::default_light().colors,
            FugueTheme::default_dark().colors,
        ] {
            let expected = crate::chrome::toolbar::ink(theme.border);
            for program in [None, Some(theme.foreground)] {
                p.glass = false;
                for focused in [false, true] {
                    assert_eq!(
                        Paint::new(&p, theme, true, focused, false, program).border,
                        expected
                    );
                }
                assert_eq!(
                    Paint::new(&p, theme, false, true, false, program).border.a,
                    0.
                );
                p.glass = true;
                assert_eq!(
                    Paint::new(&p, theme, true, true, true, program).border.a,
                    0.
                );
            }
        }
    }

    #[test]
    fn compact_border_preserves_internal_seams_at_each_scale() {
        let area = Rect::new(0., 0., 880., 600.);
        for scale in [1., 1.25, 1.5, 2., 3.] {
            let (width, alpha) = hairline(scale);
            assert_eq!(width * alpha, px(0.5));
            assert!(width * scale >= px(1.));
            let top = compact_edges(Some((Rect::new(0., 0., 440., 250.), area)), width);
            assert_eq!(
                [top.left, top.top, top.right, top.bottom],
                [px(0.), px(0.), width, width]
            );
            let right = compact_edges(Some((Rect::new(440., 0., 440., 600.), area)), width);
            assert_eq!(
                [right.left, right.top, right.right, right.bottom],
                [width, px(0.), px(0.), px(0.)]
            );
            assert_eq!(compact_edges(None, width), gpui::Edges::from(width));
        }
    }

    #[test]
    fn classic_deactivation_keeps_the_focused_pane_distinct() {
        let mut p = FuguePreferences::default();
        p.glass = false;
        p.tint_with_theme = true;
        p.behavior.fade = Fade::Both;
        p.behavior.inactive_windows = true;
        for (style, dark, selected, other) in [
            (PaneStyle::Comfortable, false, 0.85, 0.5),
            (PaneStyle::Compact, false, 0.6, 0.6),
            (PaneStyle::Comfortable, true, 0.8, 0.5),
            (PaneStyle::Compact, true, 0.8, 0.5),
        ] {
            p.pane_style = style;
            assert_eq!(content_opacity(&p, dark, false, true, false), selected);
            assert_eq!(content_opacity(&p, dark, false, false, false), other);
        }
        p.tint_with_theme = false;
        assert_eq!(content_opacity(&p, false, false, true, false), 0.85);
        p.behavior.inactive_windows = false;
        let theme = FugueTheme::default_light().colors;
        assert_eq!(Paint::new(&p, theme, false, true, false, None).opacity, 1.);
        assert_eq!(
            Paint::new(&p, theme, false, false, false, None).opacity,
            0.7
        );
    }

    #[test]
    fn glass_uses_the_right_density_and_pane_override() {
        let mut p = FuguePreferences::default();
        p.pane_style = PaneStyle::Comfortable;
        p.glass = true;
        p.tint_with_theme = true;
        p.pane_glass = true;
        p.behavior.fade = Fade::Both;
        let theme = FugueTheme::default_light().colors;
        assert!(Paint::new(&p, theme, true, true, false, None).delegates_background);
        let program = Some(theme.background);
        assert!(!Paint::new(&p, theme, true, true, false, program).delegates_background);
        assert_eq!(content_opacity(&p, true, true, false, false), 0.8);
        assert_eq!(content_opacity(&p, true, true, false, true), 0.7);
        assert_eq!(content_opacity(&p, true, false, true, false), 0.5);
        assert_eq!(content_opacity(&p, false, false, true, true), 0.6);
        p.pane_glass = false;
        assert_eq!(content_opacity(&p, true, true, false, false), 0.7);
        assert_eq!(content_opacity(&p, true, false, true, false), 0.8);
        assert_eq!(content_opacity(&p, false, false, true, true), 0.85);
    }

    #[test]
    fn surface_and_ink_can_fade_independently() {
        let theme = FugueTheme::default_light().colors;
        let mut p = FuguePreferences::default();
        p.pane_style = PaneStyle::Comfortable;
        p.glass = false;
        for fade in [Fade::Off, Fade::Surface, Fade::Content, Fade::Both] {
            p.behavior.fade = fade;
            let paint = Paint::new(&p, theme, true, false, false, None);
            let expected = if fade.surface() {
                theme.inactive_surface
            } else {
                theme.background
            };
            assert_eq!(paint.header, Some(expected));
            assert_eq!(paint.opacity, if fade.content() { 0.6 } else { 1. });
            assert_eq!(paint.tint.is_some(), fade.content());
            assert_eq!(paint.canvas_alpha, 1.);
            let focused = Paint::new(&p, theme, true, true, false, None);
            assert!(focused.tint.is_none());
            assert_eq!(focused.opacity, 1.);
        }
    }

    #[test]
    fn floating_quantizes_once_and_program_background_still_receives_tint() {
        let theme = FugueTheme::default_light().colors;
        let mut p = FuguePreferences::default();
        p.behavior.fade = Fade::Both;
        p.glass = false;
        let paint = Paint::new(&p, theme, true, false, true, None);
        assert!((paint.tint.unwrap().a - 76. / 255.).abs() < 0.0001);
        let ink = paint.tint.unwrap();
        let paper = paint.surface.blend(ink).to_rgb();
        let target = theme.floating_inactive_surface.to_rgb();
        assert!((paper.r - target.r).abs() < 0.005 && (paper.b - target.b).abs() < 0.005);
        p.glass = true;
        let custom = Paint::new(&p, theme, true, false, false, Some(gpui::black()));
        assert_eq!(custom.surface, gpui::black());
        assert!(custom.tint.is_some());
        let glass = Paint::new(&p, theme, true, false, false, None);
        assert!(glass.tint.is_none());
        assert_eq!(glass.canvas_alpha, 0.7);
    }
}
