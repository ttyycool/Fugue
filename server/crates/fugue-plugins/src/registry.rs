use crate::{
    manifest::{inspect_manifest, load_manifest},
    PluginManifest, StdioJsonRpcHost,
};
use anyhow::{ensure, Result};
use serde_json::Value;
use std::{fs, path::PathBuf};

pub struct PluginRegistry {
    gates: std::sync::Mutex<std::collections::HashMap<String, std::sync::Arc<tokio::sync::Mutex<()>>>>,
    root: PathBuf,
    data_root: PathBuf,
}

impl PluginRegistry {
    pub fn new(plugins_dir: PathBuf, data_root: PathBuf) -> Self {
        Self { gates: Default::default(), root: plugins_dir, data_root }
    }

    pub fn discover_with_contribution(&self, point: &str) -> Vec<PluginManifest> {
        let mut found = Vec::new();
        for entry in fs::read_dir(&self.root).into_iter().flatten().flatten() {
            let Some(id) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            match inspect_manifest(&self.root, &id) {
                Ok(m) => {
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
        let gate = self.gates.lock().unwrap().entry(id.into()).or_default().clone();
        Ok(StdioJsonRpcHost::new(manifest, self.data_root.clone(), gate))
    }
}
