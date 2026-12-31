//! `--state-dir`, the effective home (the Mac app's `FugueStateDirectory` has the same rules), and the
//! app bundle this CLI ships in (its version, its GUI binary, its packaged agent guide).

use crate::failure::{Failure, Result};
use crate::request::{CLI_ENV, PANE_ENV, SESSION_ENV, SOCKET_ENV, STATE_DIR_ENV};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

pub type Env = HashMap<String, String>;

/// Removes `--state-dir PATH` / `--state-dir=PATH` (before any `--`).
pub fn extract_flag(arguments: &[String]) -> Result<(Option<String>, Vec<String>)> {
    let mut remaining = Vec::new();
    let mut found = None;
    let mut i = 0;
    while i < arguments.len() {
        let token = &arguments[i];
        if token == "--" {
            remaining.extend(arguments[i..].iter().cloned());
            break;
        } else if token == "--state-dir" {
            i += 1;
            match arguments.get(i) {
                Some(v) if !v.is_empty() => found = Some(v.clone()),
                _ => return Err(Failure::new("--state-dir requires a directory path")),
            }
        } else if let Some(v) = token.strip_prefix("--state-dir=") {
            if v.is_empty() {
                return Err(Failure::new("--state-dir requires a directory path"));
            }
            found = Some(v.to_string());
        } else {
            remaining.push(token.clone());
        }
        i += 1;
    }
    Ok((found, remaining))
}

/// `HOME` when it is an absolute path, else the account's home.
pub fn effective_home() -> PathBuf {
    if let Ok(raw) = std::env::var("HOME") {
        let raw = raw.trim().to_string();
        if crate::request::is_absolute_path(&raw) && !raw.contains('\0') {
            let trimmed = if raw.len() > 1 && raw.ends_with('/') { raw[..raw.len() - 1].to_string() } else { raw };
            return PathBuf::from(trimmed);
        }
    }
    #[cfg(windows)]
    if let Ok(p) = std::env::var("USERPROFILE") {
        return PathBuf::from(p);
    }
    PathBuf::from("/")
}

pub fn resolve(raw: &str, create: bool) -> Result<PathBuf> {
    if raw.is_empty() || raw.contains('\0') {
        return Err(Failure::new("Invalid --state-dir path"));
    }
    let home = effective_home().to_string_lossy().into_owned();
    let expanded = if raw == "~" {
        home.clone()
    } else if let Some(rest) = raw.strip_prefix("~/") {
        format!("{home}/{rest}")
    } else {
        raw.to_string()
    };
    let absolute = if crate::request::is_absolute_path(&expanded) {
        PathBuf::from(&expanded)
    } else {
        std::env::current_dir().unwrap_or_default().join(&expanded)
    };
    if create && !absolute.exists() {
        std::fs::create_dir_all(&absolute).map_err(|e| Failure::new(e.to_string()))?;
        set_private(&absolute);
    }
    let resolved = resolve_symlinks(&absolute);
    if create {
        set_private(&resolved);
    }
    Ok(resolved)
}

#[cfg(unix)]
fn set_private(path: &Path) {
    use std::os::unix::fs::PermissionsExt;
    let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700));
}

#[cfg(not(unix))]
fn set_private(_path: &Path) {}

/// `URL.resolvingSymlinksInPath()`: resolves what exists, keeps the rest as written, and drops a
/// leading `/private` that Foundation hides (`/private/tmp` reads back as `/tmp`).
pub fn resolve_symlinks(path: &Path) -> PathBuf {
    let resolved = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    #[cfg(target_os = "macos")]
    {
        let s = resolved.to_string_lossy();
        if let Some(rest) = s.strip_prefix("/private/") {
            let short = PathBuf::from(format!("/{rest}"));
            if std::fs::canonicalize(&short).ok().as_deref() == Some(resolved.as_path()) {
                return short;
            }
        }
    }
    resolved
}

pub fn control_socket(dir: &Path) -> String {
    dir.join("control.sock").to_string_lossy().into_owned()
}

/// Variables a Fugue terminal exports that name one particular running instance.
const INSTANCE_KEYS: &[&str] = &[SOCKET_ENV, PANE_ENV, SESSION_ENV, CLI_ENV, "FUGUE_TAB"];

/// `FugueStateDirectory.environment(_:pinnedTo:ownCLI:)`: a CLI from a bundle that pins its state
/// directory controls only its own app.
pub fn pinned_environment(env: &Env, pinned: Option<&str>, own_cli: Option<&Path>) -> Env {
    let Some(pinned) = pinned.filter(|p| !p.is_empty()) else { return env.clone() };
    if let (Some(inherited), Some(own)) = (env.get(CLI_ENV), own_cli) {
        if refers_to_same_file(Path::new(inherited), own) {
            return env.clone();
        }
    }
    let mut result = env.clone();
    for key in INSTANCE_KEYS {
        result.remove(*key);
    }
    result.insert(STATE_DIR_ENV.into(), pinned.to_string());
    result
}

pub fn refers_to_same_file(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        match (std::fs::metadata(a), std::fs::metadata(b)) {
            (Ok(x), Ok(y)) => x.dev() == y.dev() && x.ino() == y.ino(),
            _ => false,
        }
    }
    #[cfg(not(unix))]
    {
        match (std::fs::canonicalize(a), std::fs::canonicalize(b)) {
            (Ok(x), Ok(y)) => x == y,
            _ => false,
        }
    }
}

// MARK: - App bundle

#[derive(Debug, Clone, PartialEq)]
pub struct BundleInfo {
    pub bundle: Option<PathBuf>,
    pub gui_executable: Option<PathBuf>,
    pub resource_bundle: Option<PathBuf>,
    pub version: String,
    pub build: String,
    pub pinned_state_dir: Option<String>,
}

impl Default for BundleInfo {
    fn default() -> Self {
        BundleInfo {
            bundle: None,
            gui_executable: None,
            resource_bundle: None,
            version: "Development".into(),
            build: "Unpackaged".into(),
            pinned_state_dir: None,
        }
    }
}

pub fn current_executable() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    Some(std::fs::canonicalize(&exe).unwrap_or(exe))
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else { return false };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Finds the `.app` this executable is in (following symlinks such as `/usr/local/bin/fugue`), its
/// GUI binary, resource bundle and Info.plist values; outside a bundle, a sibling `Fugue`.
pub fn locate(executable: Option<&Path>) -> BundleInfo {
    let Some(raw) = executable.map(Path::to_path_buf).or_else(current_executable) else {
        return BundleInfo::default();
    };
    let resolved = std::fs::canonicalize(&raw).unwrap_or(raw);
    let mut cursor = resolved.parent().map(Path::to_path_buf);
    while let Some(dir) = cursor {
        if dir.extension().is_some_and(|e| e == "app") {
            let contents = dir.join("Contents");
            let plist_path = contents.join("Info.plist");
            if plist_path.exists() {
                let plist = std::fs::read_to_string(&plist_path).map(|s| read_plist_strings(&s)).unwrap_or_default();
                let get = |k: &str| plist.get(k).filter(|v| !v.is_empty()).cloned();
                let version = get("CFBundleShortVersionString").unwrap_or_else(|| "Development".into());
                let build = get("CFBundleVersion").unwrap_or_else(|| "Unpackaged".into());
                let pinned = plist
                    .get("FugueStateDirectory")
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let mut candidates: Vec<String> = Vec::new();
                if let Some(e) = get("CFBundleExecutable") {
                    candidates.push(e);
                }
                for name in ["Fugue", "FugueQA", "FugueDebug", "FugueDev"] {
                    if !candidates.iter().any(|c| c == name) {
                        candidates.push(name.to_string());
                    }
                }
                let macos = contents.join("MacOS");
                let gui = candidates
                    .iter()
                    .map(|c| macos.join(c))
                    .find(|p| is_executable_file(p) && !refers_to_same_file(p, &resolved));
                let resources = contents.join("Resources/Fugue_Fugue.bundle");
                return BundleInfo {
                    bundle: Some(dir.clone()),
                    gui_executable: gui,
                    resource_bundle: resources.exists().then_some(resources),
                    version,
                    build,
                    pinned_state_dir: pinned,
                };
            }
        }
        let parent = dir.parent().map(Path::to_path_buf);
        if parent.as_deref() == Some(dir.as_path()) {
            break;
        }
        cursor = parent;
    }
    let bin_dir = resolved.parent().map(Path::to_path_buf).unwrap_or_default();
    let sibling = bin_dir.join("Fugue");
    let gui = (!refers_to_same_file(&sibling, &resolved) && is_executable_file(&sibling)).then_some(sibling);
    let resources = bin_dir.join("Fugue_Fugue.bundle");
    BundleInfo {
        gui_executable: gui,
        resource_bundle: resources.exists().then_some(resources),
        ..BundleInfo::default()
    }
}

/// The top-level `<key>…</key><string>…</string>` pairs of an XML property list.
pub fn read_plist_strings(xml: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let mut rest = xml;
    let mut depth = 0i32;
    let mut pending_key: Option<String> = None;
    while let Some(start) = rest.find('<') {
        rest = &rest[start..];
        let Some(end) = rest.find('>') else { break };
        let tag = &rest[1..end];
        let after = &rest[end + 1..];
        if tag.starts_with('?') || tag.starts_with('!') {
            rest = after;
            continue;
        }
        let self_closing = tag.ends_with('/');
        let name = tag.trim_start_matches('/').trim_end_matches('/').split_whitespace().next().unwrap_or("");
        if tag.starts_with('/') {
            if name == "dict" || name == "array" {
                depth -= 1;
            }
            rest = after;
            continue;
        }
        match name {
            "dict" | "array" if !self_closing => {
                depth += 1;
                if depth > 1 {
                    pending_key = None;
                }
                rest = after;
            }
            "key" | "string" if !self_closing => {
                let close = format!("</{name}>");
                let Some(stop) = after.find(&close) else { break };
                let text = unescape_xml(&after[..stop]);
                if depth == 1 {
                    if name == "key" {
                        pending_key = Some(text);
                    } else if let Some(k) = pending_key.take() {
                        out.insert(k, text);
                    }
                }
                rest = &after[stop + close.len()..];
            }
            _ => {
                if depth == 1 && name != "key" {
                    pending_key = None;
                }
                rest = after;
            }
        }
    }
    out
}

fn unescape_xml(s: &str) -> String {
    s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'").replace("&amp;", "&")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plist_strings_are_read_at_the_top_level_only() {
        let xml = r#"<?xml version="1.0"?><plist version="1.0"><dict>
            <key>CFBundleShortVersionString</key><string>1.2.3</string>
            <key>Nested</key><dict><key>CFBundleVersion</key><string>bad</string></dict>
            <key>Flag</key><true/>
            <key>CFBundleVersion</key><string>45 &amp; up</string>
        </dict></plist>"#;
        let m = read_plist_strings(xml);
        assert_eq!(m.get("CFBundleShortVersionString").map(String::as_str), Some("1.2.3"));
        assert_eq!(m.get("CFBundleVersion").map(String::as_str), Some("45 & up"));
        assert!(!m.contains_key("Flag"));
    }

    #[test]
    fn state_dir_flag_is_taken_out_before_the_double_dash() {
        let a = |s: &[&str]| s.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        let (flag, rest) = extract_flag(&a(&["ls", "--state-dir", "/x", "--", "--state-dir=y"])).unwrap();
        assert_eq!(flag.as_deref(), Some("/x"));
        assert_eq!(rest, a(&["ls", "--", "--state-dir=y"]));
        assert!(extract_flag(&a(&["--state-dir="])).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn a_command_finds_the_app_it_is_packaged_in() {
        use std::os::unix::fs::PermissionsExt;
        let root = std::env::temp_dir().join(format!("fugue-cli-locate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let app = |name: &str, keys: &str, executable: &str| {
            let contents = root.join(name).join("Contents");
            for dir in ["MacOS", "Resources/bin", "Resources/Fugue_Fugue.bundle"] {
                std::fs::create_dir_all(contents.join(dir)).unwrap();
            }
            std::fs::write(contents.join("Info.plist"), format!("<plist version=\"1.0\"><dict>{keys}</dict></plist>")).unwrap();
            for file in [contents.join("MacOS").join(executable), contents.join("Resources/bin/fugue")] {
                std::fs::write(&file, "#!/bin/sh\n").unwrap();
                std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o755)).unwrap();
            }
            contents
        };
        let real = |path: PathBuf| Some(std::fs::canonicalize(path).unwrap());
        let pin = "<key>FugueStateDirectory</key><string>~/Library/Application Support/Fugue Dev</string>";

        let dev = app("FugueDev.app", &format!("<key>CFBundleExecutable</key><string>FugueDev</string>{pin}"), "FugueDev");
        let found = locate(Some(&dev.join("Resources/bin/fugue")));
        assert_eq!(found.pinned_state_dir.as_deref(), Some("~/Library/Application Support/Fugue Dev"));
        assert_eq!(found.gui_executable, real(dev.join("MacOS/FugueDev")));

        // Through a link such as /usr/local/bin/fugue, and with the app's program not named.
        let unnamed = app("Unnamed.app", pin, "FugueDev");
        let link = root.join("fugue");
        std::os::unix::fs::symlink(unnamed.join("Resources/bin/fugue"), &link).unwrap();
        let found = locate(Some(&link));
        assert_eq!(found.gui_executable, real(unnamed.join("MacOS/FugueDev")));
        assert_eq!(found.resource_bundle, real(unnamed.join("Resources/Fugue_Fugue.bundle")));

        let production = app("Fugue.app", "<key>CFBundleExecutable</key><string>Fugue</string>", "Fugue");
        assert_eq!(locate(Some(&production.join("Resources/bin/fugue"))).pinned_state_dir, None);

        // Outside an app there is none.
        std::fs::create_dir_all(root.join("bin")).unwrap();
        std::fs::write(root.join("bin/fugue"), "").unwrap();
        let alone = locate(Some(&root.join("bin/fugue")));
        assert!(alone.bundle.is_none() && alone.gui_executable.is_none());
        let _ = std::fs::remove_dir_all(&root);
    }
}
