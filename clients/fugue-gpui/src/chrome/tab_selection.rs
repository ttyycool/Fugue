//! Match HorizontalTabGeometry without enlarging the interactive tab or
//! letting layout round the two half-point strokes onto different rows.
use crate::theme::ThemeColors;
use gpui::{prelude::*, px, BoxShadow};

pub(crate) fn track_outset(compact: bool, dark: bool) -> f32 {
    if compact && dark {
        0.
    } else {
        1.
    }
}

fn shadow(sidebar: bool, dark: bool) -> Option<BoxShadow> {
    let (opacity, blur, dy) = match (sidebar, dark) {
        (true, _) => (0.04, 2., 1.),
        (false, false) => (0.12, 1.5, 0.5),
        (false, true) => return None,
    };
    Some(BoxShadow {
        color: gpui::hsla(0., 0., 0., opacity),
        offset: gpui::point(px(0.), px(dy)),
        blur_radius: px(blur),
        spread_radius: px(0.),
    })
}

pub(crate) fn selected(theme: ThemeColors, sidebar: bool, tinted: bool) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let surface = if sidebar {
                bounds
            } else {
                bounds.inset(px(1.))
            };
            let radius = surface.size.height * 0.5;
            if tinted {
                if let Some(shadow) = shadow(sidebar, theme.dark) {
                    window.paint_shadows(surface, radius.into(), &[shadow]);
                }
                if sidebar {
                    window.paint_quad(
                        gpui::fill(surface.dilate(px(1.)), theme.border)
                            .corner_radii(radius + px(1.)),
                    );
                } else if window.scale_factor() == 1. {
                    // At 1x the two half-point bands share a single pixel.
                    // A half-pixel quad would hit opposite rasterization
                    // edges on the top and bottom of the capsule.
                    let stroke = theme
                        .horizontal_tab_stroke_outer
                        .blend(theme.horizontal_tab_stroke_inner.opacity(0.5));
                    window.paint_quad(gpui::fill(surface, stroke).corner_radii(radius));
                } else {
                    // Keep both bands without rounding their bounds in layout.
                    for (inset, color) in [
                        (0., theme.horizontal_tab_stroke_outer),
                        (0.5, theme.horizontal_tab_stroke_inner),
                    ] {
                        window.paint_quad(
                            gpui::fill(surface.inset(px(inset)), color)
                                .corner_radii(radius - px(inset)),
                        );
                    }
                }
            }
            let inset = px(if !sidebar && tinted { 1. } else { 0. });
            window.paint_quad(
                gpui::fill(surface.inset(inset), theme.selected_tab_surface)
                    .corner_radii(radius - inset),
            );
        },
    )
    .absolute()
    .inset_0()
}

#[test]
fn compact_dark_track_and_selected_shadows() {
    for compact in [true, false] {
        for dark in [true, false] {
            assert_eq!(
                track_outset(compact, dark),
                if compact && dark { 0. } else { 1. }
            );
            let side = shadow(true, dark).unwrap();
            assert_eq!(
                (side.color.a, side.blur_radius, side.offset.y),
                (0.04, px(2.), px(1.))
            );
        }
    }
    assert!(shadow(false, true).is_none());
    let top = shadow(false, false).unwrap();
    assert_eq!(
        (top.color.a, top.blur_radius, top.offset.y),
        (0.12, px(1.5), px(0.5))
    );
}
