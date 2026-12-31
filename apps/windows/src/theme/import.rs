use super::*;
use anyhow::{bail, ensure, Context, Result};
use std::io::Read;
use std::path::Path;

const MAX: u64 = 1 << 20;

pub(super) fn read(path: &Path) -> Result<Vec<u8>> {
    ensure!(
        path.is_file(),
        "Choose a Ghostty theme or an iTerm color file."
    );
    let mut bytes = Vec::new();
    std::fs::File::open(path)?
        .take(MAX + 1)
        .read_to_end(&mut bytes)?;
    ensure!(
        bytes.len() as u64 <= MAX,
        "Theme files must be smaller than 1 MiB."
    );
    Ok(bytes)
}
pub(crate) fn hex(c: Hsla) -> u32 {
    let c = c.to_rgb();
    [c.r, c.g, c.b]
        .into_iter()
        .fold(0, |n, v| n << 8 | (v * 255.).round() as u32)
}
fn color(text: &str) -> Option<u32> {
    let value = text.trim().trim_matches('"');
    let hex = value.trim_start_matches('#');
    if hex.len() == 6 && hex.bytes().all(|c| c.is_ascii_hexdigit()) {
        return u32::from_str_radix(hex, 16).ok();
    }
    if hex.len() == 3 && hex.bytes().all(|c| c.is_ascii_hexdigit()) {
        return Some(
            hex.chars()
                .fold(0, |n, c| n << 8 | c.to_digit(16).unwrap() * 17),
        );
    }
    match value.to_ascii_lowercase().as_str() {
        "red" => Some(0xff0000),
        "green" => Some(0x00ff00),
        "blue" => Some(0x0000ff),
        "white" => Some(0xffffff),
        "black" => Some(0),
        "yellow" => Some(0xffff00),
        "cyan" => Some(0x00ffff),
        "magenta" => Some(0xff00ff),
        _ => None,
    }
}
fn slot(text: &str) -> Option<u8> {
    let s = text.trim();
    for (prefix, base) in [("0x", 16), ("0o", 8), ("0b", 2)] {
        if let Some(v) = s.strip_prefix(prefix) {
            return u8::from_str_radix(v, base).ok();
        }
    }
    s.parse().ok()
}
#[derive(Default)]
struct Input {
    values: HashMap<String, u32>,
    ansi: HashMap<u8, u32>,
    generate: bool,
    harmonious: bool,
    bytes: usize,
}
impl Input {
    fn ghostty(&mut self, path: &Path, bytes: &[u8], depth: usize) -> Result<()> {
        self.bytes += bytes.len();
        ensure!(
            depth <= 8 && self.bytes <= MAX as usize * 8,
            "Ghostty configuration includes are nested too deeply or are too large."
        );
        let text = std::str::from_utf8(bytes)
            .context("Expected a UTF-8 Ghostty theme or an iTerm color file.")?;
        for line in text.trim_start_matches('\u{feff}').lines() {
            let Some((k, v)) = line.split_once('=') else {
                continue;
            };
            let v = v.trim().trim_matches('"');
            match k.trim() {
                "config-file" => {
                    let name = v.strip_prefix('?').unwrap_or(v);
                    let target = path.parent().unwrap_or(Path::new(".")).join(name);
                    if v.starts_with('?') && !target.exists() {
                        continue;
                    }
                    self.ghostty(&target, &read(&target)?, depth + 1)?
                }
                "palette" => {
                    if let Some((i, hex)) = v.split_once('=') {
                        if let Some(i) = slot(i) {
                            self.ansi.remove(&i);
                            if let Some(c) = color(hex) {
                                self.ansi.insert(i, c);
                            }
                        }
                    }
                }
                "palette-generate" => self.generate = v == "true",
                "palette-harmonious" => self.harmonious = v == "true",
                key @ ("background"
                | "foreground"
                | "cursor-color"
                | "cursor-text"
                | "selection-background"
                | "selection-foreground") => {
                    self.values.remove(key);
                    if let Some(c) = color(v) {
                        self.values.insert(key.into(), c);
                    }
                }
                _ => {}
            }
        }
        Ok(())
    }
    fn iterm(&mut self, bytes: &[u8]) -> Result<()> {
        let plist = plist::Value::from_reader(std::io::Cursor::new(bytes))
            .context("Expected an iTerm color property list.")?;
        let parse = |key: &str| -> Option<u32> {
            let dict = plist.as_dictionary()?.get(key)?.as_dictionary()?;
            let channel = |name: &str| {
                let v = dict.get(name)?;
                let n = v
                    .as_real()
                    .or_else(|| v.as_unsigned_integer().map(|n| n as f64))?;
                (0.0..=1.0).contains(&n).then_some(n * 255.)
            };
            let rgb = [
                channel("Red Component")?,
                channel("Green Component")?,
                channel("Blue Component")?,
            ];
            let p3 = match dict
                .get("Color Space")
                .and_then(|v| v.as_string())
                .unwrap_or("srgb")
                .to_lowercase()
                .as_str()
            {
                "srgb" | "calibrated" | "devicergb" | "genericrgb" => false,
                "display p3" | "displayp3" | "p3" => true,
                _ => return None,
            };
            Some(hex(crate::terminal_colors::output(rgb, p3)))
        };
        for (k, property) in [
            ("background", "Background Color"),
            ("foreground", "Foreground Color"),
            ("cursor-color", "Cursor Color"),
            ("cursor-text", "Cursor Text Color"),
            ("selection-background", "Selection Color"),
            ("selection-foreground", "Selected Text Color"),
        ] {
            if let Some(v) = parse(property) {
                self.values.insert(k.into(), v);
            }
        }
        for i in 0..16 {
            if let Some(v) = parse(&format!("Ansi {i} Color")) {
                self.ansi.insert(i, v);
            }
        }
        self.generate = true;
        self.harmonious = true;
        Ok(())
    }
}
fn blend(a: u32, b: u32, f: f64) -> u32 {
    [16, 8, 0].into_iter().fold(0, |n, s| {
        let x = ((a >> s) & 255u32) as f64;
        let y = ((b >> s) & 255u32) as f64;
        n << 8 | (x + (y - x) * f).round() as u32
    })
}

impl RawTheme {
    pub fn import(path: &Path) -> Result<Self> {
        let bytes = read(path)?;
        let mut data = Input::default();
        if path
            .extension()
            .is_some_and(|s| s.eq_ignore_ascii_case("itermcolors"))
            || bytes.starts_with(b"bplist")
            || bytes.starts_with(b"<?xml")
        {
            data.iterm(&bytes)?
        } else {
            data.ghostty(path, &bytes, 0)?
        }
        let mut missing: Vec<String> = ["background", "foreground"]
            .into_iter()
            .filter(|k| !data.values.contains_key(*k))
            .map(str::to_owned)
            .collect();
        missing.extend(
            (0..16)
                .filter(|i| !data.ansi.contains_key(i))
                .map(|i| format!("palette {i}")),
        );
        if !missing.is_empty() {
            bail!(
                "The theme is missing valid colors for: {}.",
                missing.join(", ")
            )
        }
        let v = data.values;
        let bg = v["background"];
        let fg = v["foreground"];
        let name = path
            .file_stem()
            .and_then(|v| v.to_str())
            .unwrap_or("Imported Theme")
            .trim()
            .to_owned();
        ensure!(
            !name.is_empty()
                && unicode_segmentation::UnicodeSegmentation::graphemes(name.as_str(), true)
                    .count()
                    <= 255
                && !name.chars().any(char::is_control),
            "The imported theme has an invalid name or color data."
        );
        let mut raw = Self {
            name,
            id: format!("custom-{}", uuid::Uuid::new_v4()),
            appearance: String::new(),
            source_file_name: path.file_name().and_then(|v| v.to_str()).map(str::to_owned),
            ansi: (0..16).map(|i| data.ansi.remove(&i).unwrap()).collect(),
            palette_base: None,
            palette_enabled: None,
            palette_overrides: data.ansi,
            palette_generate: data.generate,
            palette_harmonious: data.harmonious,
            cursor_text: Some(*v.get("cursor-text").unwrap_or(&bg)),
            colors: HashMap::from([
                ("background".into(), bg),
                ("foreground".into(), fg),
                ("cursor".into(), *v.get("cursor-color").unwrap_or(&fg)),
                (
                    "selection".into(),
                    *v.get("selection-background").unwrap_or(&blend(bg, fg, 0.3)),
                ),
                (
                    "selection_foreground".into(),
                    *v.get("selection-foreground").unwrap_or(&fg),
                ),
            ]),
        };
        raw.derive_roles();
        Ok(raw)
    }
    pub fn derive_roles(&mut self) {
        let bg = self.colors["background"];
        let fg = self.colors["foreground"];
        let cursor = self.colors["cursor"];
        let [r, g, b] = [16, 8, 0].map(|shift| {
            let v = ((bg >> shift) & 255u32) as f64 / 255.;
            if v <= 0.04045 {
                v / 12.92
            } else {
                ((v + 0.055) / 1.055).powf(2.4)
            }
        });
        let dark = 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.179;
        self.appearance = if dark { "dark" } else { "light" }.into();
        let mix = |f| blend(bg, fg, f);
        let window = if dark { blend(bg, 0, 0.15) } else { mix(0.025) };
        let border = mix(if dark { 0.16 } else { 0.12 });
        let raised = if dark {
            mix(0.06)
        } else {
            blend(bg, 0xffffff, 0.35)
        };
        for (k, value) in [
            ("chrome", if dark { blend(bg, 0, 0.08) } else { bg }),
            ("window_surface", window),
            ("surface", raised),
            ("inactive_surface", mix(0.035)),
            ("compact_inactive_surface", window),
            ("compact_inactive_header_surface", window),
            ("floating_inactive_surface", window),
            ("border", border),
            ("raised_surface", raised),
            ("selected_tab_surface", raised),
            ("secondary", mix(0.7)),
            ("tertiary", mix(0.5)),
            ("accent_solid", cursor),
            ("accent_on_solid", bg),
            ("horizontal_tab_track", if dark { raised } else { border }),
            ("horizontal_tab_divider", mix(0.2)),
            ("horizontal_tab_stroke_inner", border),
            ("horizontal_tab_stroke_outer", border),
        ] {
            self.colors.insert(k.into(), value);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::FuguePreferences;
    use std::fs::write;
    #[test]
    fn ghostty_includes_overrides_and_storage() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().join("colors");
        let file = dir.path().join("Ocean.conf");
        write(
            &base,
            (0..16)
                .map(|i| format!("palette = {i}=#{i:06x}\n"))
                .collect::<String>(),
        )
        .unwrap();
        let data="config-file = colors\nconfig-file = ?missing\nforeground = #efefef\nbackground = #012345\npalette = 0x14=#abcdef\n";
        write(&file, data).unwrap();
        let raw = RawTheme::import(&file).unwrap();
        assert_eq!(raw.appearance, "dark");
        assert_eq!(raw.name, "Ocean");
        let mut prefs = FuguePreferences::default();
        let t = prefs.store_theme(raw).unwrap();
        assert_eq!(prefs.dark_theme_id, t.id);
        assert_eq!(hex(prefs.selected_theme(true).ansi_256(20)), 0xabcdef);
        prefs.dark_extended_palette = false;
        assert_eq!(hex(prefs.selected_theme(true).ansi_256(20)), 0x0000d7);
        assert_eq!(hex(prefs.selected_theme(true).ansi_256(14)), 14);
        let json = serde_json::to_string(&prefs).unwrap();
        let mut prefs: FuguePreferences = serde_json::from_str(&json).unwrap();
        write(&file, data.replace("012345", "fffefe")).unwrap();
        let changed = prefs.store_theme(RawTheme::import(&file).unwrap()).unwrap();
        assert_eq!(changed.id, t.id);
        assert!(!changed.dark);
        assert_eq!(prefs.light_theme_id, t.id);
        assert_eq!(prefs.custom_themes.len(), 1);
        assert_eq!(prefs.dark_theme_id, "merino-dark");
        assert!(prefs.light_extended_palette);
    }
    #[test]
    fn rejects_invalid_theme_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("invalid");
        for text in [
            "config-file = invalid",
            "foreground=#abc",
            "<?xml bad",
            "config-file = missing",
        ] {
            write(&path, text).unwrap();
            assert!(RawTheme::import(&path).is_err());
        }
        write(&path, vec![0; MAX as usize + 1]).unwrap();
        assert!(RawTheme::import(&path).is_err());
    }
    #[test]
    fn iterm_xml_and_binary() {
        use plist::{Dictionary, Value};
        let dir = tempfile::tempdir().unwrap();
        let file = dir.path().join("Night.itermcolors");
        let mut colors = Dictionary::new();
        for i in 0..18 {
            let name = match i {
                16 => "Foreground Color".to_owned(),
                17 => "Background Color".to_owned(),
                _ => format!("Ansi {i} Color"),
            };
            let mut entry = Dictionary::new();
            for k in ["Red Component", "Green Component", "Blue Component"] {
                entry.insert(k.into(), Value::Real(if i == 16 { 1. } else { 0.1 }));
            }
            colors.insert(name, Value::Dictionary(entry));
        }
        let item = Value::Dictionary(colors);
        for binary in [true, false] {
            if binary {
                item.to_file_binary(&file).unwrap()
            } else {
                item.to_file_xml(&file).unwrap()
            }
            let t = RawTheme::import(&file).unwrap();
            assert_eq!(t.appearance, "dark");
            assert_eq!(t.colors["foreground"], 0xffffff);
            assert!(t.palette_generate && t.palette_harmonious);
        }
    }
}
