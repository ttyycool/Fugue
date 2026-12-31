use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::{Map, Value};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::LazyLock,
};

#[derive(Clone, Deserialize)]
pub struct PluginManifest {
    pub manifest_version: u32,
    pub protocol_version: u32,
    pub id: String,
    pub name: String,
    pub version: String,
    #[serde(default)]
    pub description: String,
    pub runtime: RuntimeConfig,
    pub contributes: Map<String, Value>,
    #[serde(skip)]
    pub directory: PathBuf,
    #[serde(skip)]
    pub entrypoint: PathBuf,
}

#[derive(Clone, Deserialize)]
pub enum TransportKind {
    #[serde(rename = "stdio-jsonrpc")]
    StdioJsonRpc,
    #[serde(other)]
    Incompatible,
}

#[derive(Clone, Deserialize, PartialEq, Eq)]
pub enum Lifecycle {
    #[serde(rename = "on_demand")]
    OnDemand,
    #[serde(rename = "resident")]
    Resident,
    #[serde(other)]
    Incompatible,
}

#[derive(Clone, Deserialize)]
pub struct RuntimeConfig {
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub transport: TransportKind,
    pub lifecycle: Lifecycle,
    #[serde(default = "default_idle")]
    pub idle_timeout_seconds: u64,
}

fn default_idle() -> u64 {
    300
}

pub fn validate_plugin_id(id: &str) -> bool {
    let alnum = |c: u8| c.is_ascii_lowercase() || c.is_ascii_digit();
    id.len() <= 64
        && id.bytes().next().is_some_and(alnum)
        && id.bytes().all(|c| alnum(c) || matches!(c, b'-' | b'_'))
        && !["builtin", "default", "system"].iter().any(|p| id.starts_with(p))
}

#[cfg(unix)]
fn check_permissions(meta: &fs::Metadata) -> Result<()> {
    use std::os::unix::fs::PermissionsExt;
    ensure!(meta.permissions().mode() & 0o022 == 0, "Unsafe plugin permissions");
    Ok(())
}

fn read_manifest(root: &Path, id: &str) -> Result<PluginManifest> {
    ensure!(validate_plugin_id(id), "Invalid plugin ID");
    let dir = root.join(id);
    let directory = fs::symlink_metadata(&dir)?;
    ensure!(directory.is_dir(), "Invalid plugin directory");
    #[cfg(unix)]
    {
        check_permissions(&root.metadata()?)?;
        check_permissions(&directory)?;
    }
    let file = dir.join("plugin.json");
    let meta = fs::symlink_metadata(&file)?;
    ensure!(meta.is_file() && meta.len() <= 256 * 1024, "Invalid plugin manifest");
    #[cfg(unix)]
    check_permissions(&meta)?;
    let mut manifest: PluginManifest = serde_json::from_slice(&fs::read(file)?)?;
    manifest.directory = dir.canonicalize()?;
    ensure!(manifest.id == id && manifest.directory.file_name() == Some(id.as_ref()), "Plugin ID mismatch");
    Ok(manifest)
}

impl PluginManifest {
    pub fn compatible(&self) -> bool {
        matches!(self.runtime.transport, TransportKind::StdioJsonRpc)
            && matches!(
                (&self.runtime.lifecycle, self.protocol_version),
                (Lifecycle::OnDemand, 1 | 2) | (Lifecycle::Resident, 2)
            )
    }
}

pub fn load_manifest(root: &Path, id: &str) -> Result<PluginManifest> {
    let manifest = inspect_manifest(root, id)?;
    ensure!(manifest.compatible(), "Incompatible runtime");
    Ok(manifest)
}

pub(crate) fn inspect_manifest(root: &Path, id: &str) -> Result<PluginManifest> {
    let mut manifest = read_manifest(root, id)?;
    ensure!(
        matches!(manifest.protocol_version, 1 | 2) && manifest.manifest_version == 1,
        "Incompatible plugin version"
    );
    ensure!(
        !manifest.name.trim().is_empty()
            && manifest.name.chars().count() <= 80
            && !manifest.name.chars().any(char::is_control),
        "Invalid plugin name"
    );
    static VERSION: LazyLock<regex::Regex> = LazyLock::new(|| {
        let part = r"(?:0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)";
        regex::Regex::new(&format!(r"^(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){{2}}(?:-{part}(?:\.{part})*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$")).unwrap()
    });
    ensure!(manifest.version.len() <= 64 && VERSION.is_match(&manifest.version), "Invalid plugin version");
    let runtime = &mut manifest.runtime;
    runtime.idle_timeout_seconds = runtime.idle_timeout_seconds.clamp(30, 1800);
    let command = &runtime.command;
    ensure!(
        !command.is_empty()
            && !command.contains(['\\', ':'])
            && !command.chars().any(char::is_control)
            && Path::new(command).is_relative()
            && !command.split('/').any(|s| s == ".."),
        "Invalid plugin command"
    );
    let declared = manifest.directory.join(command);
    let path = declared.canonicalize().context("Missing plugin command")?;
    ensure!(path.starts_with(&manifest.directory) && path.is_file(), "Invalid plugin entry point");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        // Check both the directory containing a link and the resolved path.
        // A writable parent allows replacing even a read-only executable.
        for entry in [&declared, &path] {
            for parent in entry.ancestors().skip(1).take_while(|p| *p != manifest.directory) {
                check_permissions(&parent.metadata()?)?;
            }
        }
        let meta = path.metadata()?;
        check_permissions(&meta)?;
        ensure!(meta.permissions().mode() & 0o111 != 0, "Plugin command is not executable");
    }
    manifest.entrypoint = path;
    Ok(manifest)
}
