//! Share the macOS Display P3 catalog between terminal drawing and Settings.
//! SwiftUI tint uses the unrounded cursor independently of terminal preferences.
use super::*;

#[derive(Deserialize)]
struct Catalog {
    format: String,
    #[serde(rename = "colorSpace")]
    space: String,
    themes: Vec<Entry>,
}

#[derive(Deserialize)]
struct Entry {
    id: String,
    roles: HashMap<String, [f64; 4]>,
    palette: Vec<[f64; 4]>,
    #[serde(skip)]
    source: OnceLock<FugueTheme>,
    #[serde(skip)]
    tint: OnceLock<Hsla>,
}

const ROLES: [&str; 6] = [
    "foreground", "background", "cursor", "cursorText", "selection", "selectionForeground",
];

impl Entry {
    fn valid(&self) -> bool {
        matches!(self.palette.len(), 16 | 256)
            && self.roles.len() == ROLES.len()
            && ROLES.iter().all(|&role| self.roles.contains_key(role))
            && self.roles.values().chain(&self.palette).all(|c| {
                c[3] == 1. && c[..3].iter().all(|v| (0.0..=1.0).contains(v))
            })
    }

    // TerminalRenderTheme quantizes the source components before generating
    // the extended grid. Do this once, outside the per-cell paint loop.
    fn terminal(&self, theme: &FugueTheme) -> FugueTheme {
        let bytes = |c: &[f64; 4]| {
            c[..3].iter().fold(0u32, |rgb, v| (rgb << 8) | (v * 255.).round() as u32)
        };
        let source = self.source.get_or_init(|| {
            let mut raw = theme.raw.clone();
            for role in ["foreground", "background", "cursor", "selection"] {
                raw.colors.insert(role.into(), bytes(&self.roles[role]));
            }
            raw.colors.insert("selection_foreground".into(), bytes(&self.roles["selectionForeground"]));
            raw.cursor_text = Some(bytes(&self.roles["cursorText"]));
            raw.ansi = self.palette[..16].iter().map(bytes).collect();
            FugueTheme::from_raw(raw)
        });
        FugueTheme { data: source.data.clone(), extended: theme.extended }
    }
}

fn entries() -> &'static HashMap<String, Entry> {
    static COLORS: OnceLock<HashMap<String, Entry>> = OnceLock::new();
    COLORS.get_or_init(|| {
        let mut bytes = Vec::new();
        let data = include_bytes!("../../../../shared/resources/Themes/display-p3.json.lzfse");
        if lzfse_rust::decode_bytes(data, &mut bytes).is_err() {
            return HashMap::new();
        }
        let Ok(catalog) = serde_json::from_slice::<Catalog>(&bytes) else {
            return HashMap::new();
        };
        if catalog.space != "display-p3" || catalog.format != "fugue-display-p3-theme-catalog-v1" {
            return HashMap::new();
        }
        let mut entries = HashMap::new();
        for entry in catalog.themes {
            if !entry.valid() || entries.insert(entry.id.clone(), entry).is_some() {
                return HashMap::new();
            }
        }
        entries
    })
}

impl FugueTheme {
    pub(crate) fn settings_tint(&self) -> Hsla {
        if self.accent_solid == self.cursor {
            if let Some(entry) = entries().get(&self.id) {
                return *entry.tint.get_or_init(|| {
                    let [r, g, b, _] = entry.roles["cursor"];
                    crate::terminal_colors::output([r, g, b].map(|c| c * 255.), true)
                });
            }
        }
        self.accent_solid
    }

    pub(crate) fn terminal_source(&self, wide: bool) -> Self {
        if wide {
            if let Some(entry) = entries().get(&self.id) {
                return entry.terminal(self);
            }
        }
        self.clone()
    }

    // Resolve only the roles painted directly into the sRGB swap chain.
    // VT colors stay in their source space through contrast and palette mapping.
    pub(crate) fn terminal_ink(&self, wide: bool) -> ThemeColors {
        if !wide {
            return self.colors;
        }
        let native = self.terminal_source(true);
        let convert = crate::terminal_colors::p3_ink;
        ThemeColors {
            background: convert(native.background),
            foreground: convert(native.foreground),
            selection: convert(native.selection),
            selection_foreground: convert(native.selection_foreground),
            cursor: convert(native.cursor),
            cursor_text: convert(native.cursor_text),
            ..self.colors
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn terminal_uses_native_components_without_mutating_the_selected_theme() {
        for theme in [FugueTheme::default_light(), FugueTheme::default_dark()] {
            let entry = &entries()[&theme.id];
            let initial = theme.colors;
            let source = theme.terminal_source(true);
            let packed = |c: &[f64; 4]| {
                let [r, g, b, _] = c.map(|v| (v * 255.).round() as u32);
                r << 16 | g << 8 | b
            };
            for (role, color) in [
                ("background", source.background), ("foreground", source.foreground),
                ("cursor", source.cursor), ("cursorText", source.cursor_text),
                ("selection", source.selection), ("selectionForeground", source.selection_foreground),
            ] {
                assert_eq!(hex(color), packed(&entry.roles[role]), "{role}");
            }
            for (i, expected) in entry.palette.iter().take(16).enumerate() {
                assert_eq!(hex(source.ansi_256(i as u8)), packed(expected));
            }
            let mut basic = theme.clone();
            basic.extended = false;
            assert_eq!(basic.terminal_source(true).ansi_256(70), FugueTheme::standard_color(70));
            assert!(Arc::ptr_eq(&source.data, &basic.terminal_source(true).data));
            assert_eq!(theme.terminal_ink(true).window_surface, initial.window_surface);
            assert_eq!(theme.terminal_ink(false), initial);
            assert_eq!(theme.colors, initial);
        }
    }

    #[test]
    fn imported_terminal_colors_convert_once_and_leave_the_tint_alone() {
        let mut raw = FugueTheme::default_light().raw.clone();
        raw.id = "user-preview".into();
        raw.colors.insert("background".into(), 0xf2c691);
        raw.colors.insert("selection".into(), 0xac6a86);
        let theme = FugueTheme::from_raw(raw);
        assert_eq!(hex(theme.terminal_source(true).background), 0xf2c691);
        let ink = theme.terminal_ink(true);
        assert_eq!(hex(ink.background), 0xfbc489);
        assert_eq!(hex(ink.selection), 0xb76687);
        assert_eq!(ink.accent_solid, theme.accent_solid);
        assert_eq!(hex(theme.terminal_ink(false).background), 0xf2c691);
    }

    #[test]
    fn settings_groups_follow_the_surface_instead_of_terminal_ink() {
        for (theme, expected) in [
            (FugueTheme::default_light(), [233, 231, 238]),
            (FugueTheme::default_dark(), [16, 20, 25]),
        ] {
            let mut colors = theme.colors;
            let fill = colors.settings_group_fill();
            colors.foreground = rgb(0xff0080).into();
            assert_eq!(colors.settings_group_fill(), fill);
            let c = colors.window_surface.blend(fill).to_rgb();
            let channels = [c.r, c.g, c.b].map(|v| (v * 255.).round() as i32);
            assert!(channels.into_iter().zip(expected).all(|(a, b)| (a - b).abs() <= 1),
                "group color {channels:?}, expected {expected:?}");
        }
    }

    #[test]
    fn settings_tints_match_the_tagged_mac_captures() {
        for (theme, expected) in [
            (FugueTheme::default_light(), [122, 90, 194]),
            (FugueTheme::default_dark(), [36, 128, 254]),
        ] {
            let c = theme.settings_tint().to_rgb();
            let actual = [c.r, c.g, c.b].map(|v| (v * 255.).round() as i32);
            assert!(
                actual.iter().zip(expected).all(|(a, b)| (a - b).abs() <= 2),
                "{} {actual:?}",
                theme.id
            );
        }
    }
    #[test]
    fn independent_or_imported_accents_stay_srgb() {
        let mut raw = FugueTheme::default_dark().raw.clone();
        raw.colors.insert("accent_solid".into(), 0x3210ed);
        assert_eq!(
            hex(FugueTheme::from_raw(raw.clone()).settings_tint()),
            0x3210ed
        );
        raw.id = "example-user-theme".into();
        raw.colors.insert("cursor".into(), 0x3210ed);
        assert_eq!(hex(FugueTheme::from_raw(raw).settings_tint()), 0x3210ed);
    }
}
