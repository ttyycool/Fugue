//! Palette eligibility follows GhosttyThemeSourceCache in PaletteChoices.swift.
//! Refresh on palette open, never during keystrokes or terminal paint.
use std::{
    fs,
    path::{Component, Path, PathBuf},
    time::SystemTime,
};

struct Roots {
    configs: Vec<PathBuf>,
    themes: Vec<PathBuf>,
}
impl Roots {
    fn for_user(home: &Path, roaming: Option<PathBuf>) -> Self {
        let mut dirs = vec![home.join(".config/ghostty")];
        if let Some(base) = roaming {
            dirs.push(base.join("com.mitchellh.ghostty"));
            dirs.push(base.join("ghostty"));
        }
        let configs = dirs
            .iter()
            .flat_map(|dir| [dir.join("config"), dir.join("config.ghostty")])
            .collect();
        let themes = dirs.iter().map(|d| d.join("themes")).collect();
        Self { configs, themes }
    }
    fn current() -> Option<Self> {
        #[cfg(debug_assertions)]
        if let Some(root) = std::env::var_os("FUGUE_GPUI_DEV_DIR") {
            return Some(Self::for_user(Path::new(&root), None));
        }
        let mut roots = Self::for_user(&dirs::home_dir()?, dirs::config_dir());
        if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME")
            .map(PathBuf::from)
            .filter(|d| d.is_absolute())
        {
            roots.configs.push(xdg.join("ghostty/config"));
            roots.configs.push(xdg.join("ghostty/config.ghostty"));
            roots.themes.push(xdg.join("ghostty/themes"));
        }
        for base in [
            std::env::var_os("ProgramFiles").map(PathBuf::from),
            dirs::data_local_dir().map(|d| d.join("Programs")),
        ]
        .into_iter()
        .flatten()
        {
            roots.themes.push(base.join("Ghostty/share/ghostty/themes"));
        }
        Some(roots)
    }
}

#[derive(PartialEq, Eq)]
struct Stamp {
    path: PathBuf,
    modified: SystemTime,
    created: Option<SystemTime>,
    size: u64,
}
impl Stamp {
    fn file(path: &Path) -> Option<Self> {
        let m = fs::metadata(path).ok()?;
        if !m.is_file() {
            return None;
        }
        Some(Self {
            path: path.into(),
            modified: m.modified().ok()?,
            created: m.created().ok(),
            size: m.len(),
        })
    }
}
struct Config {
    stamp: Stamp,
    name: Option<String>,
    inline: bool,
}
fn theme_name(text: &str) -> Option<String> {
    let value = text
        .lines()
        .filter_map(|line| {
            let (key, value) = line.split_once('=')?;
            (key.trim() == "theme").then_some(value.trim())
        })
        .next_back()?
        .trim_matches('"')
        .split(',')
        .next()?
        .trim();
    let name = value
        .strip_prefix("light:")
        .or_else(|| value.strip_prefix("dark:"))
        .unwrap_or(value)
        .trim()
        .trim_matches('"');
    // Automatic discovery only resolves a name within a theme directory.
    // The user can choose arbitrary files through the explicit importer.
    if name.is_empty()
        || name.contains(['/', '\\', ':', '\0'])
        || !matches!(
            Path::new(name).components().next(),
            Some(Component::Normal(_))
        )
    {
        return None;
    }
    Some(name.to_owned())
}
#[derive(Default)]
pub(crate) struct Cache {
    config: Option<Config>,
    #[cfg(test)]
    reads: usize,
}
impl Cache {
    pub fn discover(&mut self) -> Option<PathBuf> {
        self.resolve(&Roots::current()?)
    }
    fn resolve(&mut self, roots: &Roots) -> Option<PathBuf> {
        let Some(stamp) = roots.configs.iter().find_map(|p| Stamp::file(p)) else {
            self.config = None;
            return None;
        };
        if !self.config.as_ref().is_some_and(|c| c.stamp == stamp) {
            self.config = None;
            #[cfg(test)]
            {
                self.reads += 1;
            }
            let text = String::from_utf8(super::import::read(&stamp.path).ok()?).ok()?;
            self.config = Some(Config {
                stamp,
                name: theme_name(&text),
                inline: text.lines().any(|s| {
                    s.split_once('=')
                        .is_some_and(|(k, _)| matches!(k.trim(), "background" | "palette"))
                }),
            });
        }
        let cfg = self.config.as_ref()?;
        // Named files can be installed or removed while the config is unchanged.
        if let Some(name) = &cfg.name {
            if let Some(path) = roots
                .themes
                .iter()
                .map(|d| d.join(name))
                .find(|p| p.is_file())
            {
                return Some(path);
            }
        }
        cfg.inline.then(|| cfg.stamp.path.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn named_theme_precedes_inline_and_tracks_new_files() {
        let tmp = tempfile::tempdir().unwrap();
        let roots = Roots::for_user(tmp.path(), Some(tmp.path().join("Roaming")));
        let config = &roots.configs[0];
        let named = roots.themes[0].join("Evening Sky");
        let mut cache = Cache::default();
        assert_eq!(cache.resolve(&roots), None);
        fs::create_dir_all(named.parent().unwrap()).unwrap();
        fs::write(config,"theme=old\n# theme=ignored\ntheme = \"dark:Evening Sky,light:Day\"\nbackground=#000000").unwrap();
        for _ in 0..10 {
            assert_eq!(cache.resolve(&roots).as_ref(), Some(config))
        }
        fs::write(&named, "background=#121212").unwrap();
        assert_eq!(cache.resolve(&roots).as_ref(), Some(&named));
        fs::remove_file(&named).unwrap();
        assert_eq!(cache.resolve(&roots).as_ref(), Some(config));
        assert_eq!(cache.reads, 1);
        fs::write(config, "font-size=16\n# background=#ffffff").unwrap();
        assert!(cache.resolve(&roots).is_none());
        assert_eq!(cache.reads, 2);
        fs::remove_file(config).unwrap();
        let fallback = &roots.configs[2];
        fs::create_dir_all(fallback.parent().unwrap()).unwrap();
        fs::write(fallback, "palette=1=#121212").unwrap();
        assert_eq!(cache.resolve(&roots).as_ref(), Some(fallback));
    }
    #[test]
    fn never_resolve_unrelated_paths_from_theme_names() {
        for name in [
            "../outside",
            r"C:\Users\test",
            "",
            ".",
            "..",
            r"\\host\theme",
            "foo:bar",
        ] {
            assert_eq!(theme_name(&format!("theme={name}")), None);
        }
        assert_eq!(
            theme_name("theme=light:First,dark:Second").as_deref(),
            Some("First")
        );
    }
}
