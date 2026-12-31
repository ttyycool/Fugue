//! One-line file paths retain both the drive and the final component.
use super::*;
use crate::theme::ThemeColors;

// GPUI uses the desktop icon font for .SystemUIFont. Its Latin metrics
// vary with the Windows locale and can change both tab origins and clipping.
// Keep the OS font for mixed scripts. Use the small optical size for Latin
// labels, including the ellipsis inserted by middle truncation.
pub(super) const LATIN_FACE: &str = "Segoe UI Variable Small";
pub(super) fn latin(text: &str) -> bool {
    cfg!(windows)
        && (text.is_ascii()
            || text
                .chars()
                .all(|c| c <= '\u{00ff}' || matches!(c, '…' | '–' | '—' | '‘' | '’' | '“' | '”')))
}

pub(super) fn label_size(text: &str, size: f32) -> f32 {
    if latin(text) {
        size + 0.25
    } else {
        size
    }
}

// GPUI can measure the child at its natural width before applying the
// header's 60% cap. Shape the actual face and reserve a complete ellipsis
// explicitly, without cutting through a combining mark or a joined emoji.
pub(super) fn pane_title(w: &Window, text: String, size: f32, width: f32) -> String {
    if text.is_empty() || width <= 0. {
        return String::new();
    }
    let mut font = w.text_style().font();
    if latin(&text) {
        font.family = LATIN_FACE.into();
    }
    let shape = |s: &str| {
        let run = gpui::TextRun {
            len: s.len(),
            font: font.clone(),
            color: gpui::black(),
            background_color: None,
            underline: None,
            strikethrough: None,
        };
        w.text_system().shape_line(s.to_owned().into(), px(size), &[run], None)
    };
    let line = shape(&text);
    if line.width <= px(width) {
        return text;
    }
    let remaining = px(width - 1.) - shape("…").width;
    if remaining < px(0.) {
        return String::new();
    }
    tab_preview::clipped_prefix(&text, |i| line.x_for_index(i) <= remaining)
}

// Preserve the drive and the leaf name, including extensions, on long paths.
// Shape once, then trim by grapheme boundaries using the actual glyph positions.
pub(super) fn middle_label(w: &Window, text: &str, size: f32, width: f32) -> String {
    middle_with_font(w, text, size, width, w.text_style().font())
}

pub(super) fn session(w: &Window, text: &str) -> String {
    let mut font = w.text_style().font();
    font.weight = FontWeight::MEDIUM;
    if latin(text) {
        font.family = LATIN_FACE.into();
    }
    middle_with_font(w, text, label_size(text, 12.), 110., font)
}

pub(super) fn middle_with_font(w: &Window, text: &str, size: f32, width: f32, font: gpui::Font) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    if text.len() <= 16 && width >= size * 16. {
        return text.to_owned();
    }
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
            .shape_line(s.to_owned().into(), px(size), &[run], None)
    };
    let line = shape(text);
    if line.width <= px(width) {
        return text.to_owned();
    }
    let available = px(width - 2.) - shape("…").width;
    let mut left = 0;
    let mut right = text.len();
    for (i, _) in text.grapheme_indices(true) {
        if line.x_for_index(i) > available / 2. {
            break;
        }
        left = i;
    }
    let head = line.x_for_index(left);
    for (i, _) in text.grapheme_indices(true).rev() {
        if i <= left || head + line.width - line.x_for_index(i) > available {
            break;
        }
        right = i;
    }
    format!("{}…{}", &text[..left], &text[right..])
}

pub(super) fn path(text: String, pane: Uuid, theme: ThemeColors, scale: f32, live: bool) -> impl IntoElement {
    let font_size = if latin(&text) { 11. } else { 10.75 } * scale;
    let tooltip = SharedString::from(text.clone());
    div()
        .relative()
        .id(("header-path", pane.as_u128() as u64))
        .min_w_0()
        .overflow_hidden()
        .when(latin(&text), |d| d.font_family(LATIN_FACE).bottom(px(scale)))
        .text_size(px(font_size))
        .line_height(px(16. * scale))
        .when(live, |d| d.tooltip(move |_, cx| update_notice::detail(tooltip.clone(), theme, cx)))
        // Measure the whole string for flex layout, then paint to the actual
        // space left after the title and the fixed-width header buttons.
        .child(div().whitespace_nowrap().invisible().child(text.clone()))
        .child(
            gpui::canvas(
                |_, _, _| (),
                move |bounds, _, window, cx| {
                    if bounds.size.width < px(5.) {
                        return;
                    }
                    let label = middle_label(window, &text, font_size, bounds.size.width.into());
                    let run = gpui::TextRun {
                        len: label.len(),
                        font: window.text_style().font(),
                        color: theme.secondary,
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    };
                    let line =
                        window
                            .text_system()
                            .shape_line(label.into(), px(font_size), &[run], None);
                    let _ = line.paint(bounds.origin, bounds.size.height, window, cx);
                },
            )
            .absolute()
            .inset_0(),
        )
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    #[test]
    fn latin_names_keep_their_face_after_truncation() {
        for name in ["PowerShell", "Git – Café", "Build…QA", "review · test"] {
            assert!(latin(name));
            assert_eq!(label_size(name, 12.), 12.25);
        }
    }

    #[test]
    fn mixed_script_labels_keep_the_system_metrics() {
        for name in ["检查 Windows 客户端", "repo/開発", "a\u{301}", "Agent 🚀"] {
            assert!(!latin(name));
            assert_eq!(label_size(name, 13.), 13.);
        }
    }
}
