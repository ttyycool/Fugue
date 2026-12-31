//! SGR in saved tool output. VTE only decodes the stream here. Cursor motion,
//! title changes, device queries and clipboard controls have no side effects.
use super::{Mark, Piece};
use alacritty_terminal::vte::{self, Perform};
use gpui::{px, rgb, FontStyle, FontWeight, HighlightStyle, Hsla, UnderlineStyle};
use std::ops::Range;

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
enum Color {
    #[default]
    Default,
    Index(u8),
    Rgb(u32),
}
#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
pub struct Style {
    fg: Color,
    bg: Color,
    bold: bool,
    dim: bool,
    italic: bool,
    underline: bool,
    inverse: bool,
}
impl Color {
    fn resolve(self, dark: bool, fallback: Hsla) -> Hsla {
        // DeckANSIParser uses a separate 16-colour table on paper and dark surfaces.
        const DARK: [u32; 16] = [
            0x262930, 0xf05959, 0x4acc7d, 0xf0bd40, 0x63a3fa, 0xc282fa, 0x38c7d9, 0xd9dee6,
            0x737a8a, 0xfa7a7a, 0x6ee69e, 0xfad66b, 0x8cc2ff, 0xdba6ff, 0x66e3f0, 0xfafafc,
        ];
        const LIGHT: [u32; 16] = [
            0x1f2129, 0xcc2b2b, 0x179442, 0xad7305, 0x2463d9, 0x8c38d1, 0x0a859e, 0x666e7d,
            0x757d8c, 0xe04040, 0x1fad52, 0xc7870a, 0x3378f0, 0xa64de6, 0x0f9eb8, 0x12141a,
        ];
        match self {
            Self::Default => fallback,
            Self::Rgb(n) => rgb(n).into(),
            Self::Index(n) if n < 16 => rgb(if dark {
                DARK[n as usize]
            } else {
                LIGHT[n as usize]
            })
            .into(),
            Self::Index(n) => crate::theme::FugueTheme::standard_color(n),
        }
    }
}
impl Style {
    pub(in crate::workspace_view::deck) fn highlight(
        self,
        dark: bool,
        paper: Hsla,
    ) -> HighlightStyle {
        let fg = self
            .fg
            .resolve(dark, rgb(if dark { 0xe5e7eb } else { 0x181a20 }).into());
        let bg = self.bg.resolve(dark, paper);
        HighlightStyle {
            color: Some(if self.inverse {
                bg
            } else if self.dim {
                fg.opacity(0.6)
            } else {
                fg
            }),
            background_color: if self.inverse {
                Some(fg)
            } else {
                (self.bg != Color::Default).then(|| bg.opacity(0.85))
            },
            font_style: self.italic.then_some(FontStyle::Italic),
            font_weight: self.bold.then_some(FontWeight::SEMIBOLD),
            underline: self.underline.then(|| UnderlineStyle {
                thickness: px(1.),
                ..Default::default()
            }),
            ..Default::default()
        }
    }
    fn apply(&mut self, params: &vte::Params) {
        let mut codes = params.iter().flatten().copied();
        let byte = |n: u16| n.min(255) as u8;
        while let Some(code) = codes.next() {
            match code {
                0 => *self = Self::default(),
                1 => self.bold = true,
                2 => self.dim = true,
                3 => self.italic = true,
                4 => self.underline = true,
                7 => self.inverse = true,
                22 => {
                    self.bold = false;
                    self.dim = false
                }
                23 => self.italic = false,
                24 => self.underline = false,
                27 => self.inverse = false,
                30..=37 => self.fg = Color::Index((code - 30) as u8),
                39 => self.fg = Color::Default,
                40..=47 => self.bg = Color::Index((code - 40) as u8),
                49 => self.bg = Color::Default,
                90..=97 => self.fg = Color::Index((code - 90 + 8) as u8),
                100..=107 => self.bg = Color::Index((code - 100 + 8) as u8),
                38 | 48 => {
                    let color = match codes.next() {
                        Some(5) => {
                            let Some(n) = codes.next() else { break };
                            Color::Index(byte(n))
                        }
                        Some(2) => {
                            let (Some(r), Some(g), Some(b)) =
                                (codes.next(), codes.next(), codes.next())
                            else {
                                break;
                            };
                            Color::Rgb(u32::from_be_bytes([0, byte(r), byte(g), byte(b)]))
                        }
                        _ => continue,
                    };
                    if code == 38 {
                        self.fg = color
                    } else {
                        self.bg = color
                    }
                }
                _ => {}
            }
        }
    }
}

#[derive(Default)]
struct Output {
    text: String,
    runs: Vec<(Range<usize>, Mark)>,
    style: Style,
    start: usize,
}
impl Output {
    fn flush(&mut self) {
        if self.text.len() > self.start {
            self.runs
                .push((self.start..self.text.len(), Mark::Terminal(self.style)));
            self.start = self.text.len();
        }
    }
}
impl Perform for Output {
    fn print(&mut self, c: char) {
        self.text.push(c)
    }
    fn execute(&mut self, byte: u8) {
        if matches!(byte, b'\n' | b'\t') {
            self.text.push(byte as char)
        }
    }
    fn csi_dispatch(&mut self, params: &vte::Params, prefix: &[u8], ignore: bool, action: char) {
        if action == 'm' && !ignore && prefix.is_empty() {
            self.flush();
            self.style.apply(params)
        }
    }
}
pub(in crate::workspace_view::deck) fn output(s: &str) -> Piece {
    let mut out = Output::default();
    vte::Parser::new().advance(&mut out, s.as_bytes());
    out.flush();
    let mut text = Piece::dialog(&out.text);
    text.styles = out.runs;
    text
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn colors_and_resets_preserve_utf8_byte_ranges() {
        let p = output("\x1b[1;31m失败\x1b[22;39m • \x1b[38;5;208mX\x1b[38:2:1:2:3mY\x1b[mZ");
        assert_eq!(p.text, "失败 • XYZ");
        assert_eq!(p.styles[0].0, 0..6);
        let styles = p
            .styles
            .iter()
            .map(|(r, m)| {
                assert!(p.text.get(r.clone()).is_some());
                let Mark::Terminal(s) = m else { panic!() };
                *s
            })
            .collect::<Vec<_>>();
        assert_eq!(
            styles[0],
            Style {
                bold: true,
                fg: Color::Index(1),
                ..Default::default()
            }
        );
        assert_eq!(styles[1], Style::default());
        assert_eq!(styles[2].fg, Color::Index(208));
        assert_eq!(styles[3].fg, Color::Rgb(0x010203));
        assert_eq!(styles[4], Style::default());
    }
    #[test]
    fn only_printable_text_and_visible_links_survive() {
        let p=output("\x1b]0;ignored\x07a\r\n\x1b[2K\t\x1bPdiscard\x1b\\中\x1b]8;;https://hidden.invalid\x07ok\x1b]8;;\x07 https://example.org");
        assert_eq!(p.text, "a\n\t中ok https://example.org");
        assert_eq!(p.links.len(), 1);
        assert_eq!(&p.text[p.links[0].0.clone()], "https://example.org");
    }
    #[test]
    fn inverse_dim_and_theme_colors() {
        let p = output("\x1b[2;3;4;32;44ma\x1b[7mb\x1b[27;23;24;49;22mc");
        let style = |i: usize| {
            let Mark::Terminal(s) = p.styles[i].1 else {
                panic!()
            };
            s
        };
        let bg = rgb(0x111215).into();
        let a = style(0).highlight(true, bg);
        assert!(a.underline.is_some() && a.font_style == Some(FontStyle::Italic));
        assert_eq!(a.color.unwrap().a, 0.6);
        let b = style(1).highlight(true, bg);
        assert_eq!(b.background_color, Some(rgb(0x4acc7d).into()));
        assert_eq!(b.color, Some(rgb(0x63a3fa).into()));
        let c = style(2).highlight(false, bg);
        assert_eq!(c.color, Some(rgb(0x179442).into()));
        assert!(c.underline.is_none() && c.background_color.is_none());
    }
}
