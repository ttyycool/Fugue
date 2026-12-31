use gpui::{hsla, rgb, Hsla};
use serde::{Deserialize, Serialize};
use std::sync::Arc;
pub(crate) mod ghostty;
mod import;
mod palette;
mod settings_tint;
pub(crate) use import::hex;
use std::collections::HashMap;
use std::sync::OnceLock;

const BUNDLED_CATALOG: &[u8] = include_bytes!("../../../shared/resources/Themes/catalog.json.lzfse");

#[derive(Debug, Clone, Deserialize)]
struct RawCatalog {
    themes: Vec<RawTheme>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RawTheme {
    pub id: String,
    pub name: String,
    pub appearance: String,
    pub ansi: Vec<u32>,
    pub colors: HashMap<String, u32>,
    #[serde(rename = "cursorText")]
    pub cursor_text: Option<u32>,
    #[serde(default)]
    pub palette_generate: bool,
    #[serde(default)]
    pub palette_harmonious: bool,
    #[serde(default)]
    pub palette_overrides: HashMap<u8, u32>,
    pub palette_base: Option<HashMap<u8, u32>>,
    pub palette_enabled: Option<bool>,
    pub source_file_name: Option<String>,
}

impl RawTheme {
    pub(crate) fn valid_custom(&self) -> bool {
        use unicode_segmentation::UnicodeSegmentation;
        // WorkspaceTheme.valid and WorkspaceThemePreferences.normalized
        // validate every role, including colors used only by inactive tabs.
        const ROLES: &[&str] = &[
            "accent_on_solid",
            "accent_solid",
            "background",
            "border",
            "chrome",
            "compact_inactive_header_surface",
            "compact_inactive_surface",
            "cursor",
            "floating_inactive_surface",
            "foreground",
            "horizontal_tab_divider",
            "horizontal_tab_stroke_inner",
            "horizontal_tab_stroke_outer",
            "horizontal_tab_track",
            "inactive_surface",
            "raised_surface",
            "secondary",
            "selected_tab_surface",
            "selection",
            "selection_foreground",
            "surface",
            "tertiary",
            "window_surface",
        ];
        let valid_name = |s: &str| {
            !s.trim().is_empty()
                && s.graphemes(true).count() <= 255
                && !s.chars().any(char::is_control)
        };
        let palette = |p: &HashMap<u8, u32>| {
            p.iter()
                .all(|(&slot, &value)| slot >= 16 && value <= 0xffffff)
        };
        self.id
            .strip_prefix("custom-")
            .is_some_and(|id| uuid::Uuid::parse_str(id).is_ok())
            && matches!(self.appearance.as_str(), "light" | "dark")
            && valid_name(self.name.trim())
            && self.colors.len() == ROLES.len()
            && ROLES
                .iter()
                .all(|&k| self.colors.get(k).is_some_and(|&v| v <= 0xffffff))
            && self.cursor_text.is_some_and(|v| v <= 0xffffff)
            && self.ansi.len() == 16
            && self.ansi.iter().all(|&v| v <= 0xffffff)
            && palette(&self.palette_overrides)
            && self
                .palette_base
                .as_ref()
                .is_none_or(|p| p.len() == 240 && palette(p))
            && self.source_file_name.as_deref().is_none_or(|name| {
                valid_name(name)
                    && std::path::Path::new(name).file_name() == Some(std::ffi::OsStr::new(name))
            })
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(from = "RawTheme", into = "RawTheme")]
pub struct FugueTheme {
    data: Arc<ThemeData>,
    pub extended: bool,
}
impl std::ops::Deref for FugueTheme {
    type Target = ThemeData;
    fn deref(&self) -> &ThemeData {
        &self.data
    }
}
impl From<FugueTheme> for RawTheme {
    fn from(value: FugueTheme) -> Self {
        value.raw.clone()
    }
}
impl From<RawTheme> for FugueTheme {
    fn from(raw: RawTheme) -> Self {
        Self::from_raw(raw)
    }
}
#[derive(Debug, PartialEq)]
pub struct ThemeData {
    pub(crate) raw: RawTheme,
    palette: Option<[Hsla; 240]>,
    pub id: String,
    pub name: String,
    pub colors: ThemeColors,
}
impl std::ops::Deref for ThemeData {
    type Target = ThemeColors;
    fn deref(&self) -> &ThemeColors {
        &self.colors
    }
}
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ThemeColors {
    pub dark: bool,
    pub ansi: [Hsla; 16],
    pub cursor_text: Hsla,
    pub window_surface: Hsla,
    pub chrome: Hsla,
    pub surface: Hsla,
    pub raised_surface: Hsla,
    pub inactive_surface: Hsla,
    pub floating_inactive_surface: Hsla,
    pub compact_inactive_surface: Hsla,
    pub compact_inactive_header_surface: Hsla,
    pub selected_tab_surface: Hsla,
    pub horizontal_tab_track: Hsla,
    pub horizontal_tab_divider: Hsla,
    pub horizontal_tab_stroke_inner: Hsla,
    pub horizontal_tab_stroke_outer: Hsla,
    pub background: Hsla,
    pub foreground: Hsla,
    pub secondary: Hsla,
    pub tertiary: Hsla,
    pub border: Hsla,
    pub accent_solid: Hsla,
    pub accent_on_solid: Hsla,
    pub cursor: Hsla,
    pub selection: Hsla,
    pub selection_foreground: Hsla,
}

impl FugueTheme {
    pub fn catalog() -> &'static [FugueTheme] {
        static CATALOG: OnceLock<Vec<FugueTheme>> = OnceLock::new();
        CATALOG.get_or_init(|| {
            let mut json = Vec::new();
            lzfse_rust::decode_bytes(BUNDLED_CATALOG, &mut json)
                .expect("bundled Fugue theme catalog must decompress");
            let raw: RawCatalog = serde_json::from_slice(&json)
                .expect("bundled Fugue theme catalog must be valid JSON");
            let mut themes: Vec<FugueTheme> =
                raw.themes.into_iter().map(FugueTheme::from_raw).collect();
            themes.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
            themes
        })
    }

    pub fn by_id(id: &str) -> Option<&'static FugueTheme> {
        Self::catalog().iter().find(|t| t.id == id)
    }

    pub fn default_dark() -> &'static FugueTheme {
        Self::by_id("merino-dark")
            .or_else(|| Self::catalog().iter().find(|t| t.dark))
            .expect("at least one dark theme")
    }

    pub fn default_light() -> &'static FugueTheme {
        Self::by_id("lavender-postcard")
            .or_else(|| Self::by_id("merino-light"))
            .or_else(|| Self::catalog().iter().find(|t| !t.dark))
            .expect("at least one light theme")
    }

    pub fn resolve(dark: bool, dark_id: &str, light_id: &str) -> &'static FugueTheme {
        let wanted = if dark { dark_id } else { light_id };
        if let Some(t) = Self::by_id(wanted) {
            if t.dark == dark {
                return t;
            }
        }
        if dark {
            Self::default_dark()
        } else {
            Self::default_light()
        }
    }

    fn from_raw(raw: RawTheme) -> Self {
        let dark = raw.appearance == "dark";
        let fallback_bg = if dark { 0x1e1f22 } else { 0xf5f5f7 };
        let fallback_fg = if dark { 0xe5e7eb } else { 0x1f2328 };
        let c = |key: &str, def: u32| -> Hsla { rgb(*raw.colors.get(key).unwrap_or(&def)).into() };
        let mut ansi: [Hsla; 16] = [rgb(fallback_fg).into(); 16];
        for (i, val) in raw.ansi.iter().take(16).enumerate() {
            ansi[i] = rgb(*val).into();
        }
        let bg = c("background", fallback_bg);
        let fg = c("foreground", fallback_fg);
        let palette = palette::build(&raw);
        Self {
            extended: true,
            data: Arc::new(ThemeData {
                palette,
                id: raw.id.clone(),
                name: raw.name.clone(),
                colors: ThemeColors {
                    dark,
                    ansi,
                    cursor_text: rgb(raw.cursor_text.unwrap_or(fallback_bg)).into(),
                    // TerminalTheme.windowSurface uses the same P3 components
                    // as chrome ink. Resolve once when loading the theme.
                    window_surface: crate::chrome::toolbar::ink(c("window_surface", fallback_bg)),
                    chrome: c("chrome", fallback_bg),
                    surface: c("surface", fallback_bg),
                    raised_surface: c("raised_surface", fallback_bg),
                    inactive_surface: c("inactive_surface", fallback_bg),
                    floating_inactive_surface: c("floating_inactive_surface", fallback_bg),
                    compact_inactive_surface: c("compact_inactive_surface", fallback_bg),
                    compact_inactive_header_surface: c(
                        "compact_inactive_header_surface",
                        raw.colors
                            .get("compact_inactive_surface")
                            .copied()
                            .unwrap_or(fallback_bg),
                    ),
                    selected_tab_surface: c("selected_tab_surface", fallback_bg),
                    horizontal_tab_track: c("horizontal_tab_track", fallback_bg),
                    horizontal_tab_divider: c("horizontal_tab_divider", 0x3a3a3c),
                    horizontal_tab_stroke_inner: c(
                        "horizontal_tab_stroke_inner",
                        if dark { 0x3c3f44 } else { 0xfffdff },
                    ),
                    horizontal_tab_stroke_outer: c(
                        "horizontal_tab_stroke_outer",
                        if dark { 0x46494f } else { 0xfefbff },
                    ),
                    background: bg,
                    foreground: fg,
                    secondary: c("secondary", 0x8e8e93),
                    tertiary: c("tertiary", 0x6e6e73),
                    border: c("border", if dark { 0x2c2d31 } else { 0xd8d8dc }),
                    accent_solid: c("accent_solid", 0x0a84ff),
                    accent_on_solid: c("accent_on_solid", 0xffffff),
                    cursor: c("cursor", fallback_fg),
                    selection: c("selection", 0x264f78),
                    selection_foreground: c("selection_foreground", fallback_fg),
                },
                raw,
            }),
        }
    }

    /// Resolve an xterm 256-color index into `Hsla`.
    pub fn ansi_256(&self, idx: u8) -> Hsla {
        if idx < 16 {
            return self.ansi[idx as usize].into();
        }
        if self.extended {
            if let Some(p) = &self.palette {
                return p[usize::from(idx) - 16];
            }
        }
        Self::standard_color(idx)
    }
    pub(crate) fn standard_color(idx: u8) -> Hsla {
        if idx < 232 {
            let n = idx - 16;
            let r = n / 36;
            let g = (n % 36) / 6;
            let b = n % 6;
            let to_u8 = |v: u8| if v == 0 { 0u32 } else { 55 + 40 * (v as u32) };
            let hex = (to_u8(r) << 16) | (to_u8(g) << 8) | to_u8(b);
            return rgb(hex).into();
        }
        let gray = 8u32 + 10u32 * ((idx - 232) as u32);
        let hex = (gray << 16) | (gray << 8) | gray;
        rgb(hex).into()
    }
}
impl ThemeColors {
    pub fn fg_alpha(&self, alpha: f32) -> Hsla {
        let mut c: Hsla = self.foreground.into();
        c.a = alpha;
        c
    }

    /// SettingsPrimitives uses the system primary ink, independent of the
    /// terminal foreground. Its 3.5% tint resolves to a seven-step change
    /// on both light and dark macOS group surfaces in sRGB.
    pub fn settings_group_fill(&self) -> Hsla {
        hsla(0., 0., if self.dark { 1. } else { 0. }, 7. / 255.)
    }

    pub fn accent_alpha(&self, alpha: f32) -> Hsla {
        let mut c: Hsla = self.accent_solid.into();
        c.a = alpha;
        c
    }

    pub fn border_alpha(&self, alpha: f32) -> Hsla {
        let mut c: Hsla = self.border.into();
        c.a = alpha;
        c
    }

    // Neutral base beneath the command palette's terminal colour layer.
    // Text and selection continue to follow the user's chosen theme.
    pub fn palette_surface(&self) -> Hsla {
        rgb(if self.dark { 0x202127 } else { 0xe5e6eb }).into()
    }

    pub fn palette_input(&self) -> Hsla {
        hsla(0., 0., if self.dark { 1. } else { 0. }, 0.06)
    }

    // SwiftUI's command palette and sidebar session picker use the same
    // shadow. Floating context menus have a separate, wider shadow.
    pub fn command_palette_shadow(&self) -> Vec<gpui::BoxShadow> {
        vec![gpui::BoxShadow {
            color: hsla(0., 0., 0., 0.2),
            offset: gpui::point(gpui::px(0.), gpui::px(12.)),
            blur_radius: gpui::px(30.),
            spread_radius: gpui::px(0.),
        }]
    }

    pub fn palette_shadow(&self) -> Vec<gpui::BoxShadow> {
        vec![gpui::BoxShadow {
            color: hsla(0., 0., 0., 0.19),
            offset: gpui::point(gpui::px(0.), gpui::px(11.)),
            blur_radius: gpui::px(53.),
            spread_radius: gpui::px(0.),
        }]
    }

    pub fn hover_fill(&self) -> Hsla {
        self.fg_alpha(if self.dark { 0.07 } else { 0.055 })
    }

    pub fn capsule_fill(&self) -> Hsla {
        self.fg_alpha(if self.dark { 0.06 } else { 0.05 })
    }

    pub fn dimmed_backdrop(&self) -> Hsla {
        hsla(0.0, 0.0, 0.0, if self.dark { 0.48 } else { 0.28 })
    }
}
