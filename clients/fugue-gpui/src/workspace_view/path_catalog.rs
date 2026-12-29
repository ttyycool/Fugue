//! Path candidates for Insert Path and Go to Directory.
mod remote;
pub(super) use remote::Host;
use super::FuguePreferences;
use std::cmp::Ordering;
use std::path::{Component, Path, PathBuf, MAIN_SEPARATOR};

const MAX_RECENT: usize = 20;
const MAX_ENTRIES: usize = 500;

#[derive(Debug, Clone, PartialEq)]
pub(super) struct Entry {
    pub path: PathBuf,
    pub input: String,
    pub name: String,
    pub directory: bool,
    pub recent: bool,
}

fn valid(s: &str) -> bool {
    !s.is_empty() && !s.chars().any(char::is_control)
}
fn key(p: &Path) -> String {
    let s = p.to_string_lossy();
    if cfg!(windows) {
        s.to_lowercase()
    } else {
        s.into_owned()
    }
}
fn history_file() -> PathBuf {
    FuguePreferences::config_path().with_file_name("recent-paths.json")
}

fn edited(mut paths: Vec<PathBuf>, change: Option<(&Path, bool)>) -> Vec<PathBuf> {
    let mut seen = std::collections::HashSet::new();
    if let Some((path, remember)) = change {
        if remember {
            paths.insert(0, path.to_owned());
        } else {
            seen.insert(key(path));
        }
    }
    paths.retain(|p| p.is_absolute() && p.to_str().is_some_and(valid) && seen.insert(key(p)));
    paths.truncate(MAX_RECENT);
    paths
}

fn read_history() -> Vec<PathBuf> {
    let bytes = std::fs::read(history_file()).unwrap_or_default();
    serde_json::from_slice(&bytes).unwrap_or_default()
}

pub(super) fn recent() -> Vec<PathBuf> {
    edited(read_history(), None)
}
// Serialize edits on the app thread. Keep history separate from each window's
// preferences so an unrelated setting cannot overwrite another window's list.
pub(super) fn update_recent(path: &Path, remember: bool) {
    let paths = edited(read_history(), Some((path, remember)));
    let file = history_file();
    if let Some(parent) = file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    if let Ok(json) = serde_json::to_vec(&paths) {
        let _ = std::fs::write(file, json);
    }
}

pub(super) fn abbreviated(path: &Path, home: &Path) -> String {
    if let Ok(tail) = path.strip_prefix(home) {
        if tail.as_os_str().is_empty() {
            return "~".into();
        }
        return format!("~{MAIN_SEPARATOR}{}", tail.display());
    }
    path.to_string_lossy().into_owned()
}

pub(super) fn directory_text(mut s: String) -> String {
    if !s.ends_with(['\\', '/']) {
        s.push(MAIN_SEPARATOR);
    }
    s
}

impl Entry {
    fn new(
        path: PathBuf,
        home: &Path,
        abbreviate: bool,
        directory: bool,
        recent: bool,
    ) -> Option<Self> {
        let full = path.to_str()?;
        if !valid(full) {
            return None;
        }
        let name = if recent {
            abbreviated(&path, home)
        } else {
            path.file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(full)
                .to_owned()
        };
        let mut input = if abbreviate && !recent {
            abbreviated(&path, home)
        } else {
            full.to_owned()
        };
        if directory {
            input = directory_text(input);
        }
        Some(Self {
            path,
            input,
            name,
            directory,
            recent,
        })
    }
    pub fn suffix(&self, query: &str) -> String {
        if query.is_empty() {
            return String::new();
        }
        let query = query.replace('\\', "/");
        let rest = |text: &str| {
            let index = text.char_indices().nth(query.chars().count())?.0;
            (text[..index].replace('\\', "/").to_lowercase() == query.to_lowercase())
                .then(|| text[index..].to_string())
        };
        if let Some(s) = rest(&self.input) {
            return s;
        }
        if !query.contains('/') {
            let leaf = if self.directory {
                format!("{}{}", self.name, if self.input.ends_with('/') { '/' } else { MAIN_SEPARATOR })
            } else {
                self.name.clone()
            };
            return rest(&leaf).unwrap_or_default();
        }
        String::new()
    }
}

fn normalize(path: &Path) -> PathBuf {
    let mut result = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => (),
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other.as_os_str()),
        }
    }
    result
}

// Compare digit runs without parsing potentially unbounded numbers.
pub(super) fn natural(mut a: &str, mut b: &str) -> Ordering {
    while !a.is_empty() && !b.is_empty() {
        let x = a.as_bytes()[0];
        let y = b.as_bytes()[0];
        if x.is_ascii_digit() && y.is_ascii_digit() {
            let end = |v: &str| v.bytes().take_while(u8::is_ascii_digit).count();
            let (left, right) = (end(a), end(b));
            let (l, r) = (
                a[..left].trim_start_matches('0'),
                b[..right].trim_start_matches('0'),
            );
            let order = l
                .len()
                .cmp(&r.len())
                .then_with(|| l.cmp(r))
                .then_with(|| left.cmp(&right));
            if order != Ordering::Equal {
                return order;
            }
            a = &a[left..];
            b = &b[right..];
        } else {
            let (l, r) = (a.chars().next().unwrap(), b.chars().next().unwrap());
            if l != r {
                return l.cmp(&r);
            }
            a = &a[l.len_utf8()..];
            b = &b[r.len_utf8()..];
        }
    }
    a.len().cmp(&b.len())
}

pub(super) fn scan(
    base: &Path,
    home: &Path,
    query: &str,
    recents: &[PathBuf],
    folders_only: bool,
    cancelled: impl Fn() -> bool,
) -> Vec<Entry> {
    if !base.is_absolute()
        || !base.to_str().is_some_and(valid)
        || query.chars().any(char::is_control)
        || cancelled()
    {
        return vec![];
    }
    let q = query.replace('\\', "/");
    let shorten = !Path::new(&q).is_absolute();
    let candidate = |p: &Path, recent| {
        let dir = p.metadata().ok()?.is_dir();
        if folders_only && !dir {
            return None;
        }
        Entry::new(p.to_owned(), home, shorten, dir, recent)
    };
    if q == "~" {
        return candidate(home, false).into_iter().collect();
    }
    let (root, leaf) = q.split_at(q.rfind('/').map_or(0, |i| i + 1));
    let folder = normalize(&if let Some(rest) = root.strip_prefix("~/") {
        home.join(rest)
    } else {
        base.join(root)
    });
    let mut result = Vec::new();
    if q.is_empty() && !folders_only {
        for path in recents.iter().take(MAX_RECENT) {
            if cancelled() {
                return vec![];
            }
            if let Some(row) = candidate(path, true) {
                result.push(row);
            }
        }
    } else if !q.is_empty() && leaf.is_empty() {
        result.extend(candidate(&folder, false));
    }
    let known: std::collections::HashSet<_> = result.iter().map(|e| key(&e.path)).collect();
    let prefix = leaf.to_lowercase();
    let Ok(list) = folder.read_dir() else {
        return result;
    };
    let mut items = vec![];
    for child in list.flatten() {
        if cancelled() {
            return vec![];
        }
        let Ok(name) = child.file_name().into_string() else {
            continue;
        };
        if !valid(&name) || (name.starts_with('.') && !prefix.starts_with('.')) {
            continue;
        }
        let lower = name.to_lowercase();
        if !lower.starts_with(&prefix) || known.contains(&key(&child.path())) {
            continue;
        }
        let Ok(kind) = child.file_type() else {
            continue;
        };
        if folders_only && !kind.is_dir() && !kind.is_symlink() {
            continue;
        }
        items.push((lower, child.path(), kind));
    }
    if cancelled() {
        return vec![];
    }
    items.sort_unstable_by(|a, b| natural(&a.0, &b.0).then_with(|| a.1.cmp(&b.1)));
    for (_, path, kind) in items {
        if cancelled() {
            return vec![];
        }
        if result.len() >= MAX_ENTRIES {
            break;
        }
        let entry = if kind.is_symlink() {
            candidate(&path, false)
        } else {
            Entry::new(path, home, shorten, kind.is_dir(), false)
        };
        result.extend(entry);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recents_are_shared_ordered_and_bounded_without_deleting_files() {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("hello world's.txt");
        std::fs::write(&p, "keep").unwrap();
        let mut paths = (0..25)
            .map(|i| d.path().join(i.to_string()))
            .collect::<Vec<_>>();
        paths.insert(0, "relative".into());
        paths.insert(1, p.clone());
        paths = edited(paths, Some((&p, true)));
        assert_eq!(paths.len(), 20);
        assert_eq!(paths[0], p);
        assert_eq!(paths[1], d.path().join("0"));
        let items = scan(d.path(), d.path(), "", &paths, false, || false);
        assert_eq!(items.len(), 1);
        assert!(items[0].recent && items[0].input == p.to_str().unwrap());
        let paths = edited(paths, Some((&p, false)));
        assert!(!paths.contains(&p));
        assert_eq!(std::fs::read_to_string(p).unwrap(), "keep");
    }

    #[test]
    fn completion_respects_home_nested_paths_hidden_files_and_numeric_order() {
        let d = tempfile::tempdir().unwrap();
        let base = d.path();
        for file in ["item10", "item2", ".hidden", "日本語.txt"] {
            std::fs::write(base.join(file), "").unwrap();
        }
        std::fs::create_dir(base.join("Item1")).unwrap();
        let find = |q| scan(base, base, q, &[], false, || false);
        let hits = find("it");
        assert_eq!(
            hits.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["Item1", "item2", "item10"]
        );
        assert_eq!(hits[0].suffix("it"), directory_text("em1".into()));
        assert_eq!(hits[1].suffix("ITEM"), "2");
        assert_eq!(find("日本")[0].suffix("日本"), "語.txt");
        assert_eq!(find(".")[0].name, ".hidden");
        assert!(find("").iter().all(|e| !e.name.starts_with('.')));
        assert_eq!(find("~")[0].path, base);
        assert_eq!(find("~/Item1/../it").len(), 3);
        assert_eq!(find("~/item2")[0].suffix("~/item2"), "");
        assert_eq!(find("~/it")[1].suffix("~/it"), "em2");
        assert_eq!(scan(base, base, "", &[], true, || false).len(), 1);
        assert!(find("a\r").is_empty());
        assert!(scan(base, base, "", &[], false, || true).is_empty());
    }
}
