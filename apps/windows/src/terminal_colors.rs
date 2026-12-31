//! Draw-time terminal color rules shared with TerminalColorContrast.swift,
//! TerminalColorPreferences.swift and ColorMath.swift. Keep the VT grid untouched.
use gpui::{Hsla, Rgba};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
#[derive(Default, Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
pub enum SelectionSource {
    #[default]
    Theme,
    Foreground,
    Background,
}
impl SelectionSource {
    pub fn resolve(self, theme: Hsla, fg: Hsla, bg: Hsla) -> Hsla {
        match self {
            Self::Theme => theme,
            Self::Foreground => fg,
            Self::Background => bg,
        }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(default)]
pub struct TerminalColors {
    pub copy_animation: bool,
    pub rounded_selection: bool,
    pub selection_fg: SelectionSource,
    pub selection_bg: SelectionSource,
    pub contrast: bool,
    pub force_palette: bool,
    pub display_p3: bool,
}

impl Default for TerminalColors {
    fn default() -> Self {
        Self {
            copy_animation: true,
            rounded_selection: true,
            selection_fg: Default::default(),
            selection_bg: Default::default(),
            contrast: true,
            force_palette: false,
            display_p3: false,
        }
    }
}

type Rgb = [f64; 3];

fn channels(color: Hsla) -> Rgb {
    let c = color.to_rgb();
    [c.r, c.g, c.b].map(|v| (v as f64 * 255.).round())
}

pub(crate) fn p3_ink(color: Hsla) -> Hsla {
    output(channels(color), true)
}

fn linear(rgb: Rgb) -> Rgb {
    rgb.map(|v| {
        let c = v / 255.;
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    })
}

fn srgb(rgb: Rgb, p3: bool) -> Rgb {
    let [r, g, b] = linear(rgb);
    if p3 {
        [
            1.224745 * r - 0.224904 * g,
            -0.042058 * r + 1.042081 * g,
            -0.019642 * r - 0.078655 * g + 1.098537 * b,
        ]
    } else {
        [r, g, b]
    }
}

pub(crate) fn output(rgb: Rgb, p3: bool) -> Hsla {
    // GPUI's swap chain is sRGB. Convert before clipping to its gamut.
    let [r, g, b] = if p3 {
        srgb(rgb, true).map(|v| {
            let c = v.clamp(0., 1.);
            if c <= 0.0031308 {
                12.92 * c
            } else {
                1.055 * c.powf(1. / 2.4) - 0.055
            }
        })
    } else {
        rgb.map(|c| c / 255.)
    };
    Rgba {
        r: r as f32,
        g: g as f32,
        b: b as f32,
        a: 1.,
    }
    .into()
}

pub(crate) fn oklab(rgb: Rgb, p3: bool) -> Rgb {
    let [r, g, b] = srgb(rgb, p3);
    let l = (0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b).cbrt();
    let m = (0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b).cbrt();
    let s = (0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b).cbrt();
    [
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    ]
}

fn distance(a: Rgb, b: Rgb) -> f64 {
    (0..3).map(|i| (a[i] - b[i]).powi(2)).sum()
}

fn luminance(rgb: Rgb, p3: bool) -> f64 {
    let [r, g, b] = linear(rgb);
    if p3 {
        0.2289745641 * r + 0.6917385218 * g + 0.0792869141 * b
    } else {
        0.2126 * r + 0.7152 * g + 0.0722 * b
    }
}

// TerminalTheme.headerDark uses the sRGB crossover between black and white.
pub fn header_dark(background: Hsla) -> bool {
    luminance(channels(background), false) < 0.179
}

#[test]
fn editor_header_uses_canvas_luminance() {
    assert!(header_dark(gpui::rgb(0x1c365c).into()));
    assert!(header_dark(gpui::rgb(0x757575).into()));
    assert!(!header_dark(gpui::rgb(0x767676).into()));
    assert!(!header_dark(gpui::rgb(0xeeeeee).into()));
}

fn mix(a: Rgb, b: Rgb, t: f64) -> Rgb {
    std::array::from_fn(|i| (a[i] + (b[i] - a[i]) * t).round())
}

fn adjust(ink: Rgb, bg: Rgb, p3: bool) -> Rgb {
    let y = luminance(bg, p3);
    let readable = |color| {
        let x = luminance(color, p3);
        (x.max(y) + 0.05) / (x.min(y) + 0.05) >= 4.5
    };
    if readable(ink) {
        return ink;
    }
    [[0.; 3], [255.; 3]]
        .into_iter()
        .filter(|&target| readable(target))
        .map(|target| {
            let (mut low, mut high) = (0., 1.);
            for _ in 0..20 {
                let middle = (low + high) / 2.;
                if readable(mix(ink, target, middle)) {
                    high = middle
                } else {
                    low = middle
                }
            }
            mix(ink, target, high)
        })
        .min_by(|&a, &b| distance(ink, a).total_cmp(&distance(ink, b)))
        .unwrap_or(ink)
}

/// Cache only the current frame, so changes in appearance cannot reuse stale ink.
pub struct FrameColors {
    options: TerminalColors,
    palette: Vec<(Rgb, Rgb)>,
    cache: HashMap<(Hsla, Hsla, bool, bool), Hsla>,
    backgrounds: HashMap<Hsla, Hsla>,
}

impl FrameColors {
    pub fn new(options: TerminalColors, palette: &[Hsla]) -> Self {
        let palette = if options.force_palette {
            palette
                .iter()
                .map(|&c| {
                    let rgb = channels(c);
                    (rgb, oklab(rgb, options.display_p3))
                })
                .collect()
        } else {
            vec![]
        };
        Self {
            options,
            palette,
            cache: HashMap::new(),
            backgrounds: HashMap::new(),
        }
    }

    pub fn background(&mut self, bg: Hsla) -> Hsla {
        if !self.options.display_p3 {
            return bg;
        }
        *self
            .backgrounds
            .entry(bg)
            .or_insert_with(|| p3_ink(bg))
    }

    pub fn foreground(&mut self, fg: Hsla, bg: Hsla, dim: bool, ch: char) -> Hsla {
        let p3 = self.options.display_p3;
        let correct = (self.options.contrast || self.options.force_palette)
            && !matches!(ch as u32, 0x2500..=0x259f | 0xe0b0..=0xe0d7
                | 0x1fb00..=0x1fbff | 0x1cc00..=0x1cebf);
        if !p3 && !correct && !dim && self.palette.is_empty() {
            return fg;
        }
        *self.cache.entry((fg, bg, dim, correct)).or_insert_with(|| {
            let mut ink = channels(fg);
            if !self.palette.is_empty() {
                let lab = oklab(ink, p3);
                ink = self
                    .palette
                    .iter()
                    .min_by(|a, b| distance(lab, a.1).total_cmp(&distance(lab, b.1)))
                    .unwrap()
                    .0;
            }
            let paper = channels(bg);
            if dim {
                ink = mix(ink, paper, 0.5);
            }
            if correct {
                ink = adjust(ink, paper, p3);
            }
            output(ink, p3)
        })
    }
}

#[test]
fn contrast_matches_mac_threshold_and_preserves_dividers() {
    let mut frame = FrameColors::new(TerminalColors::default(), &[]);
    let gray = gpui::rgb(0xaaaaaa).into();
    let white = gpui::rgb(0xffffff).into();
    assert_eq!(
        channels(frame.foreground(gray, white, false, 'x')),
        [118.; 3]
    );
    for ch in ['─', '█', '\u{e0b0}', '\u{1fb00}', '\u{1cc00}', '\u{1cebf}'] {
        assert_eq!(frame.foreground(gray, white, false, ch), gray);
    }
    assert_eq!(mix([255.; 3], [0.; 3], 0.5), [128.; 3]);
}

#[test]
fn palette_mapping_enforces_readability_and_converts_p3() {
    let mut frame = FrameColors::new(
        TerminalColors {
            contrast: false,
            force_palette: true,
            display_p3: true,
            ..Default::default()
        },
        &[gpui::rgb(0x000000).into(), gpui::rgb(0xffffff).into()],
    );
    let white = gpui::rgb(0xffffff).into();
    assert_eq!(
        channels(frame.foreground(gpui::rgb(0x121212).into(), white, false, 'a')),
        [0.; 3]
    );
    assert_eq!(
        channels(frame.foreground(white, white, false, 'a')),
        [118.; 3]
    );
    assert_ne!(
        channels(frame.background(gpui::rgb(0xaa8855).into())),
        [170., 136., 85.]
    );
}
