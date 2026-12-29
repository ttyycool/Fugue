use super::*;
use unicode_segmentation::UnicodeSegmentation;

pub(in crate::workspace_view::deck::inspector) fn heading(
    w: &Window,
    width: f32,
    buttons: usize,
    title: &str,
    subtitle: &str,
    p: Palette,
    c: Colors,
    theme: crate::theme::ThemeColors,
) -> impl IntoElement {
    // Two outside insets, the 16px symbol, two gaps and the row of 25px buttons.
    let available = (width - 20. - 16. - 12. - (27. * buttons as f32 - 2.)).max(24.);
    let mut font = w.text_style().font();
    font.weight = FontWeight::SEMIBOLD;
    let label = caption::middle_with_font(w, title, 12., available, font);
    let hint = if subtitle.is_empty() { title } else { subtitle }.to_owned();
    div()
        .id("preview-heading")
        .flex_1()
        .min_w_0()
        .overflow_hidden()
        .flex()
        .flex_col()
        .gap(px(1.))
        .tooltip(move |_, cx| update_notice::detail(hint.clone(), theme, cx))
        .child(
            div()
                .whitespace_nowrap()
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(p.ink)
                .text_size(px(12.))
                .line_height(px(15.))
                .child(label),
        )
        .when(!subtitle.is_empty(), |d| {
            d.child(
                div()
                    .font_family("Consolas")
                    .text_size(px(10.5))
                    .line_height(px(13.))
                    .text_color(c.weak)
                    .whitespace_nowrap()
                    .child(tail(w, subtitle, available)),
            )
        })
}

fn tail(w: &Window, text: &str, width: f32) -> String {
    let mut font = w.text_style().font();
    font.family = "Consolas".into();
    let shape = |s: &str| {
        let run = gpui::TextRun {
            len: s.len(),
            font: font.clone(),
            color: gpui::black(),
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        w.text_system()
            .shape_line(s.to_owned().into(), px(10.5), &[run], None)
    };
    let line = shape(text);
    if line.width <= px(width) {
        return text.into();
    }
    let cutoff = line.width + shape("…").width - px(width - 1.);
    let start = text
        .grapheme_indices(true)
        .find(|(i, _)| line.x_for_index(*i) >= cutoff)
        .map_or(text.len(), |(i, _)| i);
    format!("…{}", &text[start..])
}

pub(super) fn parent(local: Option<&Path>, relative: &str, home: Option<&Path>) -> String {
    let Some(path) = local else {
        return relative
            .rsplit_once('/')
            .map_or_else(String::new, |(parent, _)| parent.into());
    };
    let Some(dir) = path.parent() else {
        return String::new();
    };
    let display = dir.to_string_lossy();
    // Canonical Windows paths are used for I/O only. The title should show the familiar path.
    let friendly = if let Some(share) = display.strip_prefix(r"\\?\UNC\") {
        format!(r"\\{share}")
    } else {
        display.strip_prefix(r"\\?\").unwrap_or(&display).into()
    };
    match home {
        Some(home) => crate::workspace_view::path_catalog::abbreviated(Path::new(&friendly), home),
        None => friendly,
    }
}

#[derive(Clone, Copy)]
pub(in crate::workspace_view::deck) enum Icon {
    Photo,
    PhotoError,
    Missing,
    Open,
    Code,
    Fit,
    Actual,
}
pub(in crate::workspace_view::deck) fn folder_icon(color: Hsla, size: f32) -> impl IntoElement {
    folder::icon(folder::Glyph::Folder, color, size, true)
}

pub(in crate::workspace_view::deck) fn document_icon(
    reference: bool,
    color: Hsla,
    size: f32,
) -> impl IntoElement {
    let kind = if reference { folder::Glyph::Source } else { folder::Glyph::Document };
    folder::icon(kind, color, size, true)
}

pub(in crate::workspace_view::deck) fn icon(kind: Icon, color: Hsla, size: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at =
                |x: f32, y: f32| b.origin + gpui::point(px(size * x / 16.), px(size * y / 16.));
            let mut path = gpui::PathBuilder::stroke(px(size * 0.074));
            let poly = |path: &mut gpui::PathBuilder, pts: &[(f32, f32)]| {
                path.move_to(at(pts[0].0, pts[0].1));
                for &(x, y) in &pts[1..] {
                    path.line_to(at(x, y));
                }
            };
            match kind {
                Icon::PhotoError => {
                    poly(&mut path, &[(7., 12.), (1., 12.), (1., 2.), (14., 2.), (14., 6.3)]);
                    poly(&mut path, &[(1., 10.), (4., 7.), (6., 9.), (9., 6.), (10., 7.)]);
                    path.move_to(at(3., 4.8));
                    path.curve_to(at(5., 4.8), at(4., 3.));
                    path.curve_to(at(3., 4.8), at(4., 6.6));
                    path.move_to(at(15.4, 11.6));
                    for i in 1..=24 {
                        let t = i as f32 * std::f32::consts::TAU / 24.;
                        path.line_to(at(12. + 3.4 * t.cos(), 11.6 + 3.4 * t.sin()));
                    }
                    poly(&mut path, &[(12., 9.5), (12., 12.)]);
                    poly(&mut path, &[(12., 12.8), (12., 13.8)]);
                }
                Icon::Photo => {
                    poly(
                        &mut path,
                        &[
                            (1.5, 2.6),
                            (14.5, 2.6),
                            (14.5, 13.4),
                            (1.5, 13.4),
                            (1.5, 2.6),
                        ],
                    );
                    poly(
                        &mut path,
                        &[(1.5, 11.5), (5., 8.), (7., 10.), (10., 6.8), (14.5, 11.3)],
                    );
                    path.move_to(at(4., 5.6));
                    path.curve_to(at(6., 5.6), at(5., 3.5));
                    path.curve_to(at(4., 5.6), at(5., 7.7));
                }
                Icon::Missing => {
                    poly(
                        &mut path,
                        &[
                            (8., 14.5),
                            (3., 14.5),
                            (3., 1.5),
                            (9., 1.5),
                            (13., 5.5),
                            (13., 7.),
                        ],
                    );
                    poly(&mut path, &[(9., 1.5), (9., 5.5), (13., 5.5)]);
                    path.move_to(at(10., 10.3));
                    path.curve_to(at(12., 8.6), at(10., 8.6));
                    path.curve_to(at(14., 10.), at(14., 8.6));
                    path.curve_to(at(12., 12.8), at(14., 11.6));
                    poly(&mut path, &[(12., 14.), (12., 15.)]);
                }
                Icon::Open => {
                    poly(
                        &mut path,
                        &[(7.5, 3.5), (2., 3.5), (2., 14.), (12.5, 14.), (12.5, 8.5)],
                    );
                    poly(&mut path, &[(7., 9.), (14., 2.)]);
                    poly(&mut path, &[(9., 2.), (14., 2.), (14., 7.)]);
                }
                Icon::Code => {
                    poly(&mut path, &[(5., 4.4), (1.5, 8.), (5., 11.6)]);
                    poly(&mut path, &[(11., 4.4), (14.5, 8.), (11., 11.6)]);
                    poly(&mut path, &[(9.5, 2.5), (6.5, 13.5)]);
                }
                Icon::Fit | Icon::Actual => {
                    let (tip, base) = if matches!(kind, Icon::Fit) {
                        (6.6, 2.)
                    } else {
                        (2., 6.6)
                    };
                    for (x, y) in [(tip, base), (16. - tip, 16. - base)] {
                        poly(&mut path, &[(x, y), (x, x), (y, x)]);
                        poly(&mut path, &[(x, x), (y, y)]);
                    }
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(size))
    .flex_none()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn remote_parent_has_no_local_prefix() {
        assert_eq!(
            parent(None, "src/view/main.rs", Some(Path::new("/home/me"))),
            "src/view"
        );
        assert_eq!(parent(None, "main.rs", None), "");
    }
    #[cfg(windows)]
    #[test]
    fn windows_subtitles_hide_device_prefix_and_abbreviate_only_home() {
        let home = Some(Path::new(r"C:\Users\dev"));
        assert_eq!(
            parent(Some(Path::new(r"\\?\C:\Users\dev\src\view.rs")), "", home),
            r"~\src"
        );
        assert_eq!(
            parent(Some(Path::new(r"\\?\C:\Users\dev2\lib.rs")), "", home),
            r"C:\Users\dev2"
        );
        assert_eq!(
            parent(Some(Path::new(r"\\?\UNC\host\share\dir\lib.rs")), "", home),
            r"\\host\share\dir"
        );
    }
}
