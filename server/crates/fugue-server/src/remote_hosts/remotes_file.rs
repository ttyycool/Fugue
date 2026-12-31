//! `remotes.json`: the saved hosts file of older `fugue` CLIs (`fugue --host NAME`,
//! `fugue remote add`), and of Fugue Agents before it used the server's list.
//!
//! `{"hosts": [{"name", "url", "token", "source"?}]}`, mode 0600. `source` is `deck` for
//! hosts Fugue Agents wrote, `server` for hosts this server mirrors from its registry, absent for
//! hosts `fugue remote add` saved. The server imports the file once and then keeps writing its
//! own HTTP(S) hosts into it, so CLIs that predate the registry still find them; entries it did
//! not write stay.
//!
//! Location: `$FUGUE_REMOTES_FILE`, else `$XDG_CONFIG_HOME/fugue/remotes.json`, else on Windows
//! `%APPDATA%\Fugue\remotes.json`, else `~/.config/fugue/remotes.json` (macOS and Linux; the
//! Swift CLI's `RemoteHostCommand.configPath`).

use crate::state_dirs::{Platform, PlatformEnv};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemotesEntry {
    pub name: String,
    pub url: String,
    #[serde(default)]
    pub token: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct RemotesFile {
    #[serde(default)]
    hosts: Vec<RemotesEntry>,
}

/// Where the file is for `env`; `None` when `FUGUE_REMOTES_FILE=none` or there is no home.
pub fn remotes_file_path_for(env: &PlatformEnv) -> Option<PathBuf> {
    let var = |k: &str| env.vars.get(k).map(|v| v.trim().to_string()).filter(|v| !v.is_empty());
    if let Some(explicit) = var("FUGUE_REMOTES_FILE") {
        return (explicit != "none").then(|| PathBuf::from(explicit));
    }
    if let Some(xdg) = var("XDG_CONFIG_HOME") {
        return Some(PathBuf::from(xdg).join("fugue").join("remotes.json"));
    }
    match env.platform {
        Platform::Windows => var("APPDATA")
            .map(PathBuf::from)
            .or_else(|| var("USERPROFILE").map(|p| PathBuf::from(p).join("AppData").join("Roaming")))
            .map(|d| d.join("Fugue").join("remotes.json")),
        Platform::MacOS | Platform::Linux => {
            var("HOME").map(|h| PathBuf::from(h).join(".config").join("fugue").join("remotes.json"))
        }
    }
}

/// The file's location for this process.
pub fn remotes_file_path() -> Option<PathBuf> {
    remotes_file_path_for(&PlatformEnv::current())
}

/// The file's entries; empty when it does not exist, an error when it cannot be read.
pub fn read_entries(path: &Path) -> anyhow::Result<Vec<RemotesEntry>> {
    match std::fs::read(path) {
        Ok(bytes) => Ok(serde_json::from_slice::<RemotesFile>(&bytes)
            .map_err(|e| anyhow::anyhow!("cannot read {}: {e}", path.display()))?
            .hosts),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(e) => Err(anyhow::anyhow!("cannot read {}: {e}", path.display())),
    }
}

/// Writes the registry's hosts (`mirrored`, tagged `source: server`) into the file. Entries the
/// server did not write stay, except those for an address the registry holds (it imported them);
/// a registry host whose name such an entry already uses is left out (the entry wins for the
/// CLIs that read this file). A file that cannot be parsed is left alone.
pub fn write_mirror(
    path: &Path,
    mirrored: &[RemotesEntry],
    registry_addresses: &[String],
) -> anyhow::Result<()> {
    let existing = match read_entries(path) {
        Ok(entries) => entries,
        Err(e) if path.exists() => return Err(e),
        Err(_) => Vec::new(),
    };
    if existing.is_empty() && mirrored.is_empty() && !path.exists() {
        return Ok(());
    }
    let normalized = |url: &str| {
        super::address::parse(url, None)
            .map(|p| p.normalized)
            .unwrap_or_else(|_| url.to_string())
    };
    let mut kept: Vec<RemotesEntry> = existing
        .into_iter()
        .filter(|e| e.source.as_deref() != Some("server"))
        .filter(|e| !registry_addresses.contains(&normalized(&e.url)))
        .collect();
    let taken: std::collections::HashSet<String> = kept.iter().map(|e| e.name.clone()).collect();
    for entry in mirrored {
        if !taken.contains(&entry.name) {
            let mut e = entry.clone();
            e.source = Some("server".into());
            kept.push(e);
        }
    }
    kept.sort_by(|a, b| a.name.cmp(&b.name));
    let bytes = serde_json::to_vec_pretty(&RemotesFile { hosts: kept })?;
    if let Some(dir) = path.parent().filter(|d| !d.as_os_str().is_empty()) {
        if !dir.exists() {
            std::fs::create_dir_all(dir)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
            }
        }
    }
    fugue_conversations::private_file::write_private_file(path, &bytes)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn env(platform: Platform, vars: &[(&str, &str)]) -> PlatformEnv {
        PlatformEnv {
            platform,
            uid: 501,
            vars: vars.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect::<HashMap<_, _>>(),
            temp_dir: PathBuf::from("/var/tmp"),
        }
    }

    #[test]
    fn the_file_is_where_each_platforms_cli_looks() {
        let mac = env(Platform::MacOS, &[("HOME", "/Users/me")]);
        assert_eq!(remotes_file_path_for(&mac), Some(PathBuf::from("/Users/me/.config/fugue/remotes.json")));
        let linux = env(Platform::Linux, &[("HOME", "/home/me"), ("XDG_CONFIG_HOME", "/home/me/cfg")]);
        assert_eq!(remotes_file_path_for(&linux), Some(PathBuf::from("/home/me/cfg/fugue/remotes.json")));
        let win = env(Platform::Windows, &[("APPDATA", r"C:\Users\me\AppData\Roaming")]);
        assert_eq!(
            remotes_file_path_for(&win),
            Some(PathBuf::from(r"C:\Users\me\AppData\Roaming").join("Fugue").join("remotes.json"))
        );
        let explicit = env(Platform::Linux, &[("HOME", "/home/me"), ("FUGUE_REMOTES_FILE", "/x/r.json")]);
        assert_eq!(remotes_file_path_for(&explicit), Some(PathBuf::from("/x/r.json")));
        let off = env(Platform::MacOS, &[("HOME", "/Users/me"), ("FUGUE_REMOTES_FILE", "none")]);
        assert_eq!(remotes_file_path_for(&off), None);
        assert_eq!(remotes_file_path_for(&env(Platform::Linux, &[])), None);
    }
}
