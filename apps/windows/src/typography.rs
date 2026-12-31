//! Installed font faces and terminal grid measurements shared by the renderer and Settings.
use gpui::{Font, FontFallbacks, FontFeatures, FontStyle, FontWeight};
use serde::{Deserialize, Serialize};
use std::sync::{Arc, OnceLock};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Face {
    pub name: String,
    pub weight: u16,
    pub italic: bool,
    #[cfg(windows)]
    metrics: OnceLock<Option<DesignMetrics>>,
}
#[derive(Clone, Debug)]
pub struct Family {
    pub name: String,
    pub mono: bool,
    pub faces: Vec<Face>,
}

#[cfg(windows)]
fn installed() -> windows::core::Result<Vec<Family>> {
    use windows::core::{w, Interface};
    use windows::Win32::Graphics::DirectWrite::*;
    fn name(strings: IDWriteLocalizedStrings) -> windows::core::Result<String> {
        // The collection owns the strings. GetString writes the UTF-16 terminator too.
        unsafe {
            let mut index = 0;
            let mut exists = Default::default();
            strings.FindLocaleName(w!("en-us"), &mut index, &mut exists)?;
            if !exists.as_bool() {
                index = 0
            }
            let count = strings.GetStringLength(index)? as usize;
            let mut data = vec![0u16; count + 1];
            strings.GetString(index, &mut data)?;
            Ok(String::from_utf16_lossy(&data[..count]))
        }
    }
    let mut out = Vec::new();
    // Keep COM objects on this thread and retain only owned strings and scalar metrics.
    unsafe {
        let factory: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
        let mut fonts = None;
        factory.GetSystemFontCollection(&mut fonts, true)?;
        let Some(fonts) = fonts else { return Ok(out) };
        for i in 0..fonts.GetFontFamilyCount() {
            let Ok(f) = fonts.GetFontFamily(i) else {
                continue;
            };
            let Ok(family) = f.GetFamilyNames().and_then(name) else {
                continue;
            };
            if family.starts_with(['.', '@']) || family.is_empty() {
                continue;
            }
            let mono = f
                .GetFirstMatchingFont(
                    DWRITE_FONT_WEIGHT_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    DWRITE_FONT_STYLE_NORMAL,
                )
                .and_then(|face| face.cast::<IDWriteFont1>())
                .is_ok_and(|face| face.IsMonospacedFont().as_bool());
            let mut faces = Vec::new();
            for j in 0..f.GetFontCount() {
                let Ok(v) = f.GetFont(j) else { continue };
                let Ok(label) = v.GetFaceNames().and_then(name) else {
                    continue;
                };
                let weight = v.GetWeight().0 as u16;
                let italic = v.GetStyle() != DWRITE_FONT_STYLE_NORMAL;
                if v.GetStretch() == DWRITE_FONT_STRETCH_NORMAL
                    && !faces
                        .iter()
                        .any(|f: &Face| f.weight == weight && f.italic == italic)
                {
                    faces.push(Face {
                        name: label,
                        weight,
                        italic,
                        #[cfg(windows)]
                        metrics: OnceLock::new(),
                    });
                }
            }
            if !faces.is_empty() {
                faces.sort_by_key(|face| (face.weight, face.italic));
                out.push(Family {
                    name: family,
                    mono,
                    faces,
                })
            }
        }
    }
    Ok(out)
}

/// The face's M advance and natural line box, in font design units.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct DesignMetrics {
    em: u16,
    advance: u32,
    height: i32,
}

#[cfg(windows)]
fn design_metrics(family: &str, face: &Face) -> windows::core::Result<Option<DesignMetrics>> {
    use windows::Win32::Graphics::DirectWrite::*;
    // Only open faces actually used in a terminal. Never retain a COM pointer
    // in the catalog or pass it across the UI and session threads.
    unsafe {
        let factory: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)?;
        let mut fonts = None;
        factory.GetSystemFontCollection(&mut fonts, false)?;
        let Some(fonts) = fonts else { return Ok(None) };
        let mut index = 0;
        let mut found = Default::default();
        fonts.FindFamilyName(
            &windows::core::HSTRING::from(family),
            &mut index,
            &mut found,
        )?;
        if !found.as_bool() {
            return Ok(None);
        }
        let font = fonts
            .GetFontFamily(index)?
            .GetFirstMatchingFont(
                DWRITE_FONT_WEIGHT(i32::from(face.weight)),
                DWRITE_FONT_STRETCH_NORMAL,
                if face.italic {
                    DWRITE_FONT_STYLE_ITALIC
                } else {
                    DWRITE_FONT_STYLE_NORMAL
                },
            )?
            .CreateFontFace()?;
        let mut metrics = DWRITE_FONT_METRICS::default();
        font.GetMetrics(&mut metrics);
        let mut glyph = 0;
        font.GetGlyphIndices(&u32::from('M'), 1, &mut glyph)?;
        let mut m = DWRITE_GLYPH_METRICS::default();
        font.GetDesignGlyphMetrics(&glyph, 1, &mut m, false)?;
        let height =
            i32::from(metrics.ascent) + i32::from(metrics.descent) + i32::from(metrics.lineGap);
        Ok(
            (metrics.designUnitsPerEm > 0 && height > 0 && glyph != 0 && m.advanceWidth > 0)
                .then_some(DesignMetrics {
                    em: metrics.designUnitsPerEm,
                    height,
                    advance: m.advanceWidth,
                }),
        )
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CellSize {
    pub width: f32,
    pub height: f32,
}
impl CellSize {
    pub fn pane_minimum(self, header: bool) -> (f32, f32) {
        (
            (self.width * 16. + 20.).max(260.),
            self.height * 3. + if header { 40. } else { 4. },
        )
    }
}

impl crate::config::FuguePreferences {
    pub fn terminal_cell(&self, scale: f32) -> CellSize {
        self.typography
            .cell(&self.font_family, self.font_size, scale)
    }
}

pub fn catalog() -> &'static [Family] {
    static FONTS: OnceLock<Vec<Family>> = OnceLock::new();
    FONTS.get_or_init(|| {
        #[cfg(windows)]
        let mut list = installed().unwrap_or_default();
        #[cfg(not(windows))]
        let mut list = Vec::new();
        if list.is_empty() {
            for name in ["Consolas", "Menlo", "JetBrains Mono"] {
                list.push(Family {
                    name: name.into(),
                    mono: true,
                    faces: vec![Face {
                        name: "Regular".into(),
                        weight: 400,
                        italic: false,
                        #[cfg(windows)]
                        metrics: OnceLock::new(),
                    }],
                })
            }
        }
        list.sort_by_cached_key(|f| f.name.to_lowercase());
        list
    })
}
pub fn family(name: &str) -> Option<&'static Family> {
    catalog().iter().find(|v| v.name.eq_ignore_ascii_case(name))
}
pub fn search(query: &str, mono: bool) -> Vec<&'static Family> {
    let q = query.trim().to_lowercase();
    catalog()
        .iter()
        .filter(|f| (!mono || f.mono) && f.name.to_lowercase().contains(&q))
        .collect()
}
pub fn default_family() -> String {
    #[cfg(windows)]
    if family("Menlo").is_some() {
        return "Menlo".into();
    }
    #[cfg(windows)]
    if family("Cascadia Mono").is_some() {
        return "Cascadia Mono".into();
    }
    #[cfg(windows)]
    return "Consolas".into();
    #[cfg(target_os = "macos")]
    return "Menlo".into();
    #[cfg(not(any(windows, target_os = "macos")))]
    return "JetBrains Mono".into();
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize, Deserialize)]
pub enum Synthesis {
    #[default]
    Always,
    Available,
    Bold,
    Italic,
    Neither,
}
impl Synthesis {
    pub const ALL: [Self; 5] = [
        Self::Always,
        Self::Available,
        Self::Bold,
        Self::Italic,
        Self::Neither,
    ];
    pub fn label(self) -> &'static str {
        match self {
            Self::Always => "Always",
            Self::Available => "If the font has them",
            Self::Bold => "Bold only",
            Self::Italic => "Italic only",
            Self::Neither => "Neither",
        }
    }
    pub fn detail(self) -> &'static str {
        match self{
            Self::Always=>"Always draws bold or slanted text, even when the font doesn't include those styles.",
            Self::Available=>"Uses only the font's own bold and italic. A font without them draws plain text.",
            Self::Bold=>"Italic text draws upright. Bold uses the font's bold, faked if it has none.",
            Self::Italic=>"Bold text draws at the regular weight. Italic uses the font's italic, faked if it has none.",
            Self::Neither=>"Bold and italic text draw like regular text."
        }
    }
}
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Typography {
    pub weight: u16,
    pub italic: bool,
    pub spacing: f32,
    pub percent: bool,
    pub line_adjustment: f32,
    pub ligatures: bool,
    pub smoothing: bool,
    pub synthesis: Synthesis,
    pub fallbacks: Vec<String>,
}
impl Default for Typography {
    fn default() -> Self {
        Self {
            weight: 400,
            italic: false,
            spacing: 0.,
            percent: false,
            line_adjustment: 0.,
            ligatures: true,
            smoothing: false,
            synthesis: Default::default(),
            fallbacks: Vec::new(),
        }
    }
}
impl Typography {
    pub fn normalize(&mut self, primary: &str) {
        self.weight = self.weight.clamp(1, 999);
        let (low, high) = self.spacing_range();
        self.spacing = self.spacing.clamp(low, high);
        self.line_adjustment = self.line_adjustment.clamp(-50., 200.);
        let mut used = std::collections::HashSet::from([primary.to_lowercase()]);
        self.fallbacks
            .retain(|name| used.insert(name.to_lowercase()) && family(name).is_some());
        self.fallbacks.truncate(16);
    }
    pub fn best(&self, f: &Family) -> usize {
        f.faces
            .iter()
            .enumerate()
            .min_by_key(|(_, face)| {
                (
                    face.italic != self.italic,
                    face.weight.abs_diff(self.weight),
                )
            })
            .map_or(0, |(i, _)| i)
    }
    pub fn choose(&mut self, face: &Face) {
        self.weight = face.weight;
        self.italic = face.italic
    }
    pub fn font(&self, family: &str) -> Font {
        Font {
            family: family.to_owned().into(),
            features: if self.ligatures {
                Default::default()
            } else {
                FontFeatures(Arc::new(vec![
                    ("calt".into(), 0),
                    ("liga".into(), 0),
                    ("clig".into(), 0),
                ]))
            },
            fallbacks: (!self.fallbacks.is_empty())
                .then(|| FontFallbacks::from_fonts(self.fallbacks.clone())),
            weight: FontWeight(self.weight as f32),
            style: if self.italic {
                FontStyle::Italic
            } else {
                FontStyle::Normal
            },
        }
    }
    pub fn styles(&self, name: &str) -> (bool, bool) {
        use Synthesis::*;
        match self.synthesis {
            Available => family(name).map_or((false, false), |f| {
                (
                    f.faces.iter().any(|v| v.weight >= 700),
                    f.faces.iter().any(|v| v.italic),
                )
            }),
            mode => (
                matches!(mode, Always | Bold),
                matches!(mode, Always | Italic),
            ),
        }
    }
    pub fn spacing_range(&self) -> (f32, f32) {
        if self.percent {
            (-50., 200.)
        } else {
            (-5., 20.)
        }
    }
    pub fn width(&self, advance: f32, scale: f32) -> f32 {
        let spacing = if self.percent {
            self.spacing * advance / 100.
        } else {
            self.spacing / scale.max(1.)
        };
        (advance + spacing).max(1.)
    }
    pub fn change_unit(&mut self, percent: bool, advance: f32, scale: f32) {
        if self.percent == percent {
            return;
        }
        let spacing = self.width(advance, scale) - advance;
        self.percent = percent;
        let (low, high) = self.spacing_range();
        self.spacing = if percent {
            100. * spacing / advance.max(0.1)
        } else {
            spacing * scale.max(1.)
        }
        .clamp(low, high);
    }
    pub fn cell(&self, name: &str, size: f32, scale: f32) -> CellSize {
        #[cfg(windows)]
        let design = family(name).and_then(|family| {
            let face = family.faces.get(self.best(family))?;
            *face
                .metrics
                .get_or_init(|| design_metrics(&family.name, face).ok().flatten())
        });
        #[cfg(not(windows))]
        let design = None;
        // Fall back to the 12 pt standard grid when the installed face
        // disappears between catalog discovery and first use.
        self.cell_from_design(
            design.unwrap_or(DesignMetrics {
                em: 12,
                advance: 7,
                height: 14,
            }),
            size,
            scale,
        )
    }

    fn cell_from_design(&self, m: DesignMetrics, size: f32, scale: f32) -> CellSize {
        // PaneGeometry.TerminalMetrics rounds widths and rounds heights up
        // after applying the adjustments. Only whole device pixels fit a row.
        let scale = if scale.is_finite() { scale.max(1.) } else { 1. };
        let units = f64::from(size) * f64::from(scale) / f64::from(m.em);
        let width = f64::from(m.advance) * units;
        let adjustment = if self.percent {
            width * f64::from(self.spacing) / 100.
        } else {
            f64::from(self.spacing)
        };
        let height = f64::from(m.height) * units * (1. + f64::from(self.line_adjustment) / 100.);
        CellSize {
            width: (width + adjustment).round().max(1.) as f32 / scale,
            height: height.ceil().max(1.) as f32 / scale,
        }
    }
}
/// Apply SGR traits without losing the selected face, fallbacks or features.
pub fn styled_font(base: &Font, bold: bool, italic: bool) -> Font {
    let mut font = base.clone();
    if bold && font.weight.0 < FontWeight::BOLD.0 {
        font.weight = FontWeight::BOLD;
    }
    if italic {
        font.style = FontStyle::Italic;
    }
    font
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn installed_family_search() {
        let mono = search("", true);
        eprintln!(
            "{} families, {} fixed pitch, default {}",
            catalog().len(),
            mono.len(),
            default_family()
        );
        assert!(!mono.is_empty());
        #[cfg(windows)]
        {
            assert!(catalog().len() > mono.len());
            assert!(mono.iter().any(|f| f.name == "Consolas"));
            assert!(search("CONSOL", true)[0]
                .faces
                .iter()
                .any(|f| f.weight == 700));
            assert!(search("Segoe UI", true).is_empty());
        }
        assert!(search("unavailable-family-123456789", false).is_empty());
    }
    #[test]
    fn style_traits_preserve_selected_face_and_font_options() {
        let prefs = Typography {
            ligatures: false,
            fallbacks: vec!["Segoe UI".into()],
            ..Default::default()
        };
        let base = prefs.font("Cascadia Mono");
        let bold = styled_font(&base, true, false);
        let italic = styled_font(&base, false, true);
        assert_eq!(bold.style, FontStyle::Normal);
        assert_eq!(bold.weight, FontWeight::BOLD);
        assert_eq!(italic.weight, base.weight);
        assert_eq!(italic.style, FontStyle::Italic);
        assert_eq!(
            styled_font(&italic, true, false),
            styled_font(&bold, false, true)
        );
        assert_eq!(styled_font(&base, false, false), base);
        let mut heavy = base.clone();
        heavy.weight = FontWeight(900.);
        assert_eq!(styled_font(&heavy, true, false), heavy);
        assert_eq!(italic.features, base.features);
        assert_eq!(bold.fallbacks, base.fallbacks);
    }

    #[test]
    fn natural_cell_snaps_after_spacing_and_height_adjustment() {
        let mono = DesignMetrics {
            em: 2048,
            advance: 1200,
            height: 2380,
        };
        let t = Typography::default();
        assert_eq!(
            t.cell_from_design(mono, 12., 1.),
            CellSize {
                width: 7.,
                height: 14.
            }
        );
        assert_eq!(
            t.cell_from_design(mono, 12., 2.),
            CellSize {
                width: 7.,
                height: 14.
            }
        );
        let adjusted = Typography {
            spacing: 2.,
            line_adjustment: 25.,
            ..Default::default()
        };
        let other = DesignMetrics {
            em: 2048,
            advance: 1126,
            height: 2398,
        };
        assert_eq!(
            adjusted.cell_from_design(other, 14., 1.),
            CellSize {
                width: 10.,
                height: 21.
            }
        );
        assert_eq!(
            adjusted.cell_from_design(other, 14., 2.),
            CellSize {
                width: 8.5,
                height: 20.5
            }
        );
        let relative = Typography {
            spacing: 10.,
            percent: true,
            ..Default::default()
        };
        assert_eq!(
            relative.cell_from_design(mono, 12., 1.5),
            CellSize {
                width: 8.,
                height: 14.
            }
        );
        let small = Typography {
            spacing: -5.,
            ..Default::default()
        };
        assert_eq!(small.cell_from_design(mono, 4., 2.).width, 0.5);
        assert_eq!(
            t.cell_from_design(mono, 12., f32::NAN).pane_minimum(true),
            (260., 82.)
        );
    }

    #[test]
    fn typography_grid_and_limits() {
        let mut t = Typography {
            spacing: 3.,
            ..Default::default()
        };
        assert_eq!(t.width(10., 1.5), 12.);
        t.change_unit(true, 10., 1.5);
        assert_eq!(t.spacing, 20.);
        assert_eq!(t.width(10., 2.), 12.);
        t.change_unit(false, 10., 2.);
        assert_eq!(t.spacing, 4.);
        t.spacing = -10.;
        t.line_adjustment = 300.;
        t.normalize("");
        assert_eq!(t.width(3., 1.), 1.);
        let m = DesignMetrics {
            em: 2048,
            advance: 1200,
            height: 2380,
        };
        assert_eq!(t.cell_from_design(m, 12., 1.).height, 42.);
        t.synthesis = Synthesis::Bold;
        assert_eq!(t.styles("Consolas"), (true, false));
        t.synthesis = Synthesis::Available;
        assert_eq!(t.styles("absent"), (false, false));
        t.ligatures = false;
        t.fallbacks = vec!["Segoe UI".into()];
        let font = t.font("Consolas");
        assert_eq!(font.features.is_calt_enabled(), Some(false));
        assert_eq!(font.fallbacks.unwrap().fallback_list(), ["Segoe UI"]);
    }
}

/// DirectWrite may shape several terminal cells into one glyph. Place each
/// cluster by its UTF-8 byte offset rather than by the number of earlier glyphs.
/// Keep fractional glyph positions with smoothing on, otherwise snap the
/// origins to device pixels. DirectWrite still handles edge antialiasing.
pub fn grid_line(
    line: gpui::ShapedLine,
    advance: gpui::Pixels,
    scale: f32,
    smoothing: bool,
) -> gpui::ShapedLine {
    let len = line.len();
    let mut owned = line.with_len(len);
    let indices: Vec<_> = if owned.text.is_ascii() {
        Vec::new()
    } else {
        owned.text.char_indices().map(|(i, _)| i).collect()
    };
    let cells = if indices.is_empty() {
        len
    } else {
        indices.len()
    };
    let layout = Arc::get_mut(&mut *owned).expect("with_len creates a private layout");
    layout.width = advance * cells as f32;
    let mut cluster = None;
    for run in &mut layout.runs {
        for glyph in &mut run.glyphs {
            let col = if indices.is_empty() {
                glyph.index
            } else {
                indices.partition_point(|&v| v < glyph.index)
            };
            let shifted = advance * col as f32;
            let x = if smoothing {
                shifted
            } else {
                gpui::px((f32::from(shifted) * scale).round() / scale)
            };
            let delta = match cluster {
                Some((last, delta)) if last == glyph.index => delta,
                _ => {
                    let delta = x - glyph.position.x;
                    cluster = Some((glyph.index, delta));
                    delta
                }
            };
            glyph.position.x += delta;
        }
    }
    owned
}
