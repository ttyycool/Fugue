use crate::{
    manifest::{inspect_manifest, load_manifest},
    PluginManifest, StdioJsonRpcHost,
};
use anyhow::{ensure, Result};
use serde_json::Value;
use std::{fs, path::PathBuf};

pub struct PluginRegistry {
    root: PathBuf,
    data_root: PathBuf,
}

impl PluginRegistry {
    pub fn new(plugins_dir: PathBuf, data_root: PathBuf) -> Self {
        Self { root: plugins_dir, data_root }
    }

    pub fn discover_with_contribution(&self, point: &str) -> Vec<PluginManifest> {
        let mut found = Vec::new();
        for entry in fs::read_dir(&self.root).into_iter().flatten().flatten() {
            let Some(id) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            match inspect_manifest(&self.root, &id) {
                Ok(m) => {
                    if m.contributes.keys().any(|p| p != point) {
                        tracing::warn!(plugin_id = id, "Ignoring unrelated plugin contributions");
                    }
                    if m.contributes.get(point).is_some_and(Value::is_object) {
                        found.push(m);
                    }
                }
                Err(_) => tracing::warn!("Incompatible plugin skipped"),
            }
        }
        found.sort_by(|a, b| a.id.cmp(&b.id));
        found
    }

    pub fn resolve_enabled(&self, id: &str, point: &str) -> Result<StdioJsonRpcHost> {
        let manifest = load_manifest(&self.root, id)?;
        ensure!(manifest.contributes.get(point).is_some_and(Value::is_object), "Missing contribution");
        Ok(StdioJsonRpcHost::new(manifest, self.data_root.clone()))
    }
}
