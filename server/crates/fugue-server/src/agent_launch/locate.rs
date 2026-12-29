//! Finding an agent's CLI on the server's machine.
//!
//! A server started by a GUI app or a service does not get the PATH a login shell has, so the
//! folders agent installers use are searched as well, as the Swift clients did
//! (`AgentExecutableLocator.searchPath`, `DeckAgentCLIRunner.executableSearchPath`). On Windows the
//! names are tried with each `PATHEXT` extension (npm installs `claude.cmd`, native installers
//! `claude.exe`). The search is a pure function of [`LocateEnv`] so every platform's rules are
//! tested anywhere.

use crate::state_dirs::Platform;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct LocateEnv {
    pub platform: Platform,
    pub home: Option<PathBuf>,
    /// `PATH`, as the platform separates it.
    pub path: Option<String>,
    /// Windows: `PATHEXT`, `APPDATA`, `LOCALAPPDATA`.
    pub pathext: Option<String>,
    pub appdata: Option<PathBuf>,
    pub local_appdata: Option<PathBuf>,
}

impl LocateEnv {
    pub fn current() -> Self {
        let var = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
        Self {
            platform: Platform::current(),
            home: home_dir(),
            path: var("PATH"),
            pathext: var("PATHEXT"),
            appdata: var("APPDATA").map(PathBuf::from),
            local_appdata: var("LOCALAPPDATA").map(PathBuf::from),
        }
    }
}

/// The user's home folder: `HOME`, else `USERPROFILE` (Windows).
pub fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var_os("USERPROFILE").filter(|v| !v.is_empty()))
        .map(PathBuf::from)
}

fn path_separator(platform: Platform) -> char {
    if platform == Platform::Windows {
        ';'
    } else {
        ':'
    }
}

/// The folders searched, in order, without duplicates.
pub fn search_dirs(env: &LocateEnv) -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    let path_entries: Vec<PathBuf> = env
        .path
        .as_deref()
        .unwrap_or("")
        .split(path_separator(env.platform))
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .collect();
    match env.platform {
        Platform::Windows => {
            // PATH first: Windows installers put their folders there.
            dirs.extend(path_entries);
            if let Some(appdata) = &env.appdata {
                dirs.push(appdata.join("npm"));
            }
            if let Some(home) = &env.home {
                for rel in [".local/bin", ".bun/bin", ".cargo/bin", ".grok/bin", "scoop/shims"] {
                    dirs.push(join_rel(home, rel));
                }
            }
            if let Some(local) = &env.local_appdata {
                dirs.push(local.join("pnpm"));
                dirs.push(join_rel(local, "Microsoft/WinGet/Links"));
            }
        }
        Platform::MacOS | Platform::Linux => {
            if let Some(home) = &env.home {
                for rel in [
                    ".gemini/antigravity-cli/bin",
                    ".antigravity/bin",
                    ".bun/bin",
                    ".local/bin",
                    ".cargo/bin",
                    ".grok/bin",
                    ".claude/local",
                    ".trae/bin",
                ] {
                    dirs.push(join_rel(home, rel));
                }
                // nvm's node versions, newest first (a GUI app does not get the shell's nvm PATH).
                let nvm = join_rel(home, ".nvm/versions/node");
                let mut versions: Vec<String> = std::fs::read_dir(&nvm)
                    .map(|rd| rd.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect())
                    .unwrap_or_default();
                versions.sort_by(|a, b| compare_numeric(b, a));
                for v in versions {
                    dirs.push(nvm.join(v).join("bin"));
                }
                if env.platform == Platform::MacOS {
                    dirs.push(join_rel(home, "Library/pnpm"));
                } else {
                    dirs.push(join_rel(home, ".local/share/pnpm"));
                }
            }
            for system in ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "/usr/bin", "/bin"] {
                dirs.push(PathBuf::from(system));
            }
            dirs.extend(path_entries);
        }
    }
    let mut seen = std::collections::HashSet::new();
    dirs.retain(|d| seen.insert(d.clone()));
    dirs
}

/// The search path as one `PATH` value, for the CLIs the catalog runs.
pub fn search_path_value(env: &LocateEnv) -> String {
    search_dirs(env)
        .iter()
        .map(|d| d.to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join(&path_separator(env.platform).to_string())
}

fn join_rel(base: &Path, rel: &str) -> PathBuf {
    rel.split('/').fold(base.to_path_buf(), |p, c| p.join(c))
}

/// `"v20.10.0"` before `"v9.1.0"`: numeric runs compared as numbers.
fn compare_numeric(a: &str, b: &str) -> std::cmp::Ordering {
    let key = |s: &str| -> Vec<u64> {
        s.split(|c: char| !c.is_ascii_digit())
            .filter(|p| !p.is_empty())
            .map(|p| p.parse().unwrap_or(0))
            .collect()
    };
    key(a).cmp(&key(b)).then_with(|| a.cmp(b))
}

/// The extensions a bare Windows command name is tried with. `.ps1` is left out: the catalog
/// cannot run one without PowerShell.
fn windows_extensions(pathext: Option<&str>) -> Vec<String> {
    let raw = pathext.unwrap_or(".COM;.EXE;.BAT;.CMD");
    let mut exts: Vec<String> = raw
        .split(';')
        .map(|e| e.trim().to_ascii_lowercase())
        .filter(|e| e.starts_with('.') && e != ".ps1")
        .collect();
    if exts.is_empty() {
        exts = vec![".exe".into(), ".cmd".into(), ".bat".into()];
    }
    exts
}

fn is_executable(path: &Path, platform: Platform) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    if platform == Platform::Windows {
        return true;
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

/// The first executable named `name` in `dirs` (with Windows extensions on Windows).
pub fn resolve_in(name: &str, dirs: &[PathBuf], env: &LocateEnv) -> Option<PathBuf> {
    if name.contains('/') || (env.platform == Platform::Windows && name.contains('\\')) {
        let p = PathBuf::from(name);
        return is_executable(&p, env.platform).then_some(p);
    }
    let candidates: Vec<String> = if env.platform == Platform::Windows {
        let lower = name.to_ascii_lowercase();
        let exts = windows_extensions(env.pathext.as_deref());
        if exts.iter().any(|e| lower.ends_with(e.as_str())) {
            vec![name.to_string()]
        } else {
            exts.iter().map(|e| format!("{name}{e}")).collect()
        }
    } else {
        vec![name.to_string()]
    };
    for dir in dirs {
        for c in &candidates {
            let p = dir.join(c);
            if is_executable(&p, env.platform) {
                return Some(p);
            }
        }
    }
    None
}

pub fn resolve(name: &str, env: &LocateEnv) -> Option<PathBuf> {
    resolve_in(name, &search_dirs(env), env)
}

/// The resolved path with its target's modification time and size: a CLI updated in place gets
/// a new fingerprint, and its cached model list is read again (`executableFingerprint`).
pub fn fingerprint(path: &Path) -> String {
    let target = std::fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let meta = std::fs::metadata(&target).ok();
    let mtime = meta
        .as_ref()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let link_mtime = std::fs::symlink_metadata(path)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let size = meta.map(|m| m.len()).unwrap_or(0);
    format!("{}|{mtime}|{link_mtime}|{size}", target.display())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unique_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-locate-{tag}-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn stub(dir: &Path, name: &str) -> PathBuf {
        let p = dir.join(name);
        std::fs::write(&p, "#!/bin/sh\necho stub\n").unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        p
    }

    #[test]
    fn unix_searches_installer_folders_before_path_and_newest_nvm_first() {
        let home = unique_dir("home");
        for v in ["v9.1.0", "v20.10.0", "v18.0.0"] {
            std::fs::create_dir_all(home.join(".nvm/versions/node").join(v).join("bin")).unwrap();
        }
        let env = LocateEnv {
            platform: Platform::Linux,
            home: Some(home.clone()),
            path: Some("/custom/bin:/usr/bin".into()),
            pathext: None,
            appdata: None,
            local_appdata: None,
        };
        let dirs = search_dirs(&env);
        let pos = |p: PathBuf| dirs.iter().position(|d| *d == p).unwrap();
        assert!(pos(home.join(".local/bin")) < pos(PathBuf::from("/custom/bin")));
        assert!(pos(home.join(".nvm/versions/node/v20.10.0/bin")) < pos(home.join(".nvm/versions/node/v18.0.0/bin")));
        assert!(pos(home.join(".nvm/versions/node/v18.0.0/bin")) < pos(home.join(".nvm/versions/node/v9.1.0/bin")));
        assert!(dirs.contains(&home.join(".local/share/pnpm")));
        assert_eq!(dirs.iter().filter(|d| **d == PathBuf::from("/usr/bin")).count(), 1);
        let _ = std::fs::remove_dir_all(home);
    }

    #[test]
    fn windows_searches_path_then_npm_and_user_folders() {
        let env = LocateEnv {
            platform: Platform::Windows,
            home: Some(PathBuf::from("C:/Users/me")),
            path: Some("C:/Windows/system32;C:/Tools".into()),
            pathext: Some(".COM;.EXE;.BAT;.CMD;.PS1".into()),
            appdata: Some(PathBuf::from("C:/Users/me/AppData/Roaming")),
            local_appdata: Some(PathBuf::from("C:/Users/me/AppData/Local")),
        };
        let dirs = search_dirs(&env);
        assert_eq!(dirs[0], PathBuf::from("C:/Windows/system32"));
        assert_eq!(dirs[1], PathBuf::from("C:/Tools"));
        assert_eq!(dirs[2], PathBuf::from("C:/Users/me/AppData/Roaming").join("npm"));
        assert!(dirs.contains(&PathBuf::from("C:/Users/me").join(".local").join("bin")));
        assert_eq!(windows_extensions(env.pathext.as_deref()), [".com", ".exe", ".bat", ".cmd"]);
        assert!(search_path_value(&env).starts_with("C:/Windows/system32;C:/Tools;"));
    }

    #[test]
    fn finds_stub_executables_and_windows_shims_by_extension() {
        let bin = unique_dir("bin");
        stub(&bin, "claude");
        std::fs::write(bin.join("readme"), "not executable").unwrap();
        let unix = LocateEnv {
            platform: if cfg!(target_os = "macos") { Platform::MacOS } else { Platform::Linux },
            home: None,
            path: Some(bin.to_string_lossy().into_owned()),
            pathext: None,
            appdata: None,
            local_appdata: None,
        };
        if cfg!(unix) {
            assert_eq!(resolve("claude", &unix), Some(bin.join("claude")));
            assert_eq!(resolve("readme", &unix), None);
        }
        assert_eq!(resolve("codex", &unix), None);

        // A Windows npm shim is `codex.cmd`; `codex` finds it, `codex.ps1` is not run.
        let win_bin = unique_dir("winbin");
        std::fs::write(win_bin.join("codex.cmd"), "@echo off\r\n").unwrap();
        std::fs::write(win_bin.join("agy.ps1"), "").unwrap();
        let win = LocateEnv {
            platform: Platform::Windows,
            home: None,
            path: Some(win_bin.to_string_lossy().into_owned()),
            pathext: None,
            appdata: None,
            local_appdata: None,
        };
        assert_eq!(resolve_in("codex", &[win_bin.clone()], &win), Some(win_bin.join("codex.cmd")));
        assert_eq!(resolve_in("agy", &[win_bin.clone()], &win), None);
        let _ = std::fs::remove_dir_all(bin);
        let _ = std::fs::remove_dir_all(win_bin);
    }
}
