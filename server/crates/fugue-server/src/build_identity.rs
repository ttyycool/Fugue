//! Which build this running server is, so the apps around it can tell the server an update put
//! on disk from the one still running.
//!
//! On macOS the server ships inside `Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS`.
//! An update replaces that bundle while this process keeps the code it started with, so what the
//! bundle's `Info.plist` says is read once, at startup, and reported from memory afterwards:
//!
//! - `build`: `CFBundleVersion`, the app's build number (for display and ordering);
//! - `revision`: `FugueServerRevision`, written by `scripts/build.sh` from the server binary cargo
//!   produced. It changes only when the server's code does, so an update that touched only the
//!   Terminal or Fugue Agents leaves it alone and needs no server restart;
//! - `executable`: where this process runs from, so a client can tell its own install's server
//!   from another install's (a QA or debug build sharing the runtime directory).
//!
//! A client compares these with the same keys in the `Info.plist` now on disk. Outside an app
//! bundle, build and revision stay absent. The Windows daemon reports a
//! separate executable digest so it never impersonates a bundle or holder.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use serde_json::{json, Value};

/// In `server.version` / `server.info` `features`: this server reports `build`, `revision` and
/// `executable` (absent values mean "not known", not "older than the feature").
pub const FEATURE: &str = "build_identity.v1";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct BuildIdentity {
    pub build: Option<String>,
    pub revision: Option<String>,
    pub executable: Option<String>,
}

impl BuildIdentity {
    /// Read from the process's own executable and the bundle around it.
    pub fn capture() -> Self {
        let executable = std::env::current_exe().ok().map(|path| std::fs::canonicalize(&path).unwrap_or(path));
        let plist = executable.as_deref().and_then(enclosing_info_plist).and_then(|path| std::fs::read_to_string(path).ok());
        BuildIdentity {
            build: plist.as_deref().and_then(|text| plist_string(text, "CFBundleVersion")),
            revision: plist.as_deref().and_then(|text| plist_string(text, "FugueServerRevision")),
            executable: executable.map(|path| path.to_string_lossy().into_owned()),
        }
    }

    /// `fugue-server 0.1.0 (build 776, rev 1a2b3c4d5e6f)`: the version line with what is known.
    pub fn version_line(&self, version: &str) -> String {
        let mut parts = Vec::new();
        if let Some(build) = &self.build {
            parts.push(format!("build {build}"));
        }
        if let Some(revision) = &self.revision {
            parts.push(format!("rev {revision}"));
        }
        if parts.is_empty() {
            format!("fugue-server {version}")
        } else {
            format!("fugue-server {version} ({})", parts.join(", "))
        }
    }

    /// Adds `build`, `revision` and `executable` to a JSON object (null when unknown).
    pub fn write_into(&self, object: &mut Value) {
        if let Some(map) = object.as_object_mut() {
            map.insert("build".into(), json!(self.build));
            map.insert("revision".into(), json!(self.revision));
            map.insert("executable".into(), json!(self.executable));
            #[cfg(windows)]
            if let Some(image) = DAEMON_IMAGE.get() {
                map.insert("executable_sha256".into(), json!(image));
            }
        }
    }
}

#[cfg(windows)]
static DAEMON_IMAGE: OnceLock<String> = OnceLock::new();

/// Read the original file handle once, never the replacement at its old path.
/// The CLI, tray helper and holder processes do not need this comparison.
#[cfg(windows)]
pub fn capture_daemon_image(mut file: std::fs::File) {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    if std::io::copy(&mut file, &mut hash).is_ok() {
        let _ = DAEMON_IMAGE.set(format!("{:x}", hash.finalize()));
    }
}

/// This process's identity, captured on the first call. `main` calls it before anything else can
/// replace the bundle on disk.
pub fn current() -> &'static BuildIdentity {
    static IDENTITY: OnceLock<BuildIdentity> = OnceLock::new();
    IDENTITY.get_or_init(BuildIdentity::capture)
}

/// `…/Something.app/Contents/Info.plist` for an executable at `…/Something.app/Contents/MacOS/x`.
fn enclosing_info_plist(executable: &Path) -> Option<PathBuf> {
    let macos = executable.parent()?;
    if macos.file_name()? != "MacOS" {
        return None;
    }
    let contents = macos.parent()?;
    if contents.file_name()? != "Contents" {
        return None;
    }
    let plist = contents.join("Info.plist");
    plist.is_file().then_some(plist)
}

/// The string value of `key` in an XML property list: the `<string>` right after its `<key>`.
/// Binary property lists and other value types give `None`; the build script writes XML.
fn plist_string(text: &str, key: &str) -> Option<String> {
    let marker = format!("<key>{key}</key>");
    let rest = &text[text.find(&marker)? + marker.len()..];
    let rest = rest.trim_start();
    let rest = rest.strip_prefix("<string>")?;
    let value = &rest[..rest.find("</string>")?];
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    Some(value.replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const PLIST: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>local.fugue.terminal.server-helper</string>
	<key>CFBundleVersion</key>
	<string>777</string>
	<key>LSUIElement</key>
	<true/>
	<key>FugueServerRevision</key>
	<string>1a2b3c4d5e6f</string>
	<key>Empty</key>
	<string></string>
</dict>
</plist>"#;

    #[test]
    fn reads_string_values_by_key() {
        assert_eq!(plist_string(PLIST, "CFBundleVersion").as_deref(), Some("777"));
        assert_eq!(plist_string(PLIST, "FugueServerRevision").as_deref(), Some("1a2b3c4d5e6f"));
    }

    #[test]
    fn other_types_missing_keys_and_empty_strings_are_unknown() {
        assert_eq!(plist_string(PLIST, "LSUIElement"), None);
        assert_eq!(plist_string(PLIST, "Missing"), None);
        assert_eq!(plist_string(PLIST, "Empty"), None);
        assert_eq!(plist_string("bplist00\u{1}\u{2}", "CFBundleVersion"), None);
    }

    #[test]
    fn finds_the_bundle_plist_only_from_contents_macos() {
        let dir = std::env::temp_dir().join(format!("fugue-build-identity-{}", std::process::id()));
        let macos = dir.join("Fugue Server.app/Contents/MacOS");
        std::fs::create_dir_all(&macos).unwrap();
        let plist = dir.join("Fugue Server.app/Contents/Info.plist");
        std::fs::write(&plist, PLIST).unwrap();
        assert_eq!(enclosing_info_plist(&macos.join("fugue-server")), Some(plist));
        // A bare binary (cargo's target directory, Linux, Windows) has no bundle around it.
        assert_eq!(enclosing_info_plist(&dir.join("fugue-server")), None);
        assert_eq!(enclosing_info_plist(&dir.join("Fugue Server.app/Contents/Helpers/fugue-server")), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn version_line_names_what_is_known() {
        let bare = BuildIdentity::default();
        assert_eq!(bare.version_line("0.1.0"), "fugue-server 0.1.0");
        let full = BuildIdentity { build: Some("777".into()), revision: Some("1a2b3c".into()), executable: None };
        assert_eq!(full.version_line("0.1.0"), "fugue-server 0.1.0 (build 777, rev 1a2b3c)");
    }

    #[test]
    fn writes_nulls_for_what_is_unknown() {
        let mut object = json!({ "version": "0.1.0" });
        BuildIdentity { build: Some("777".into()), revision: None, executable: None }.write_into(&mut object);
        assert_eq!(object, json!({ "version": "0.1.0", "build": "777", "revision": null, "executable": null }));
    }
}
