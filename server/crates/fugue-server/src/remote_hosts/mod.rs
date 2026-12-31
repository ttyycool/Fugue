//! The remote hosts this machine's clients connect to (contract C2): one list, kept by the
//! server, that the Terminal app, Fugue Agents and the `fugue --host NAME` CLI share.
//!
//! Stored in the persistent directory as `remote-hosts.json` (mode 0600 on Unix, replaced
//! atomically): `{"version": 1, "revision", "hosts": [...], "imported_sources": [...]}`.
//!
//! RPCs (`remote_hosts.v1`):
//! - `remote_hosts.list {}` → `{revision, hosts: [host]}`
//! - `remote_hosts.add {name?, address, token?, allow_peer_control?}` → `{created, host}`; an
//!   address already saved updates that host instead (as the Terminal's add dialog does)
//! - `remote_hosts.update {id, name?, address?, token?, allow_peer_control?}` → `{host}`
//! - `remote_hosts.remove {id}` → `{removed, id}`
//! - `remote_hosts.import {source, hosts: [...], prefer_ids?}` → `{source, already_imported,
//!   imported, merged, skipped}`: a client's own saved hosts, taken once per `source`
//!   (`terminal`, `deck`); see [`RemoteHostRegistry::import`]
//! - `remote_hosts.resolve {name}` → `{host}`: by `cli_name`, name or id (the CLI's `--host`)
//!
//! Event `remote_hosts.changed {revision, hosts}` after every change, without tokens.
//!
//! A host: `{id, name, address, kind, relay_tunnel_id?, cli_name, has_token, token?,
//! allow_peer_control, created_at_ms, updated_at_ms}`. `token` is only given to clients on the
//! local socket (the Terminal app, Deck, the CLI on this machine), never over `/v1/ws` (remote,
//! mobile and relay clients) nor through the `control` method (`fugue --host` from elsewhere).

pub use fugue_core::address;
pub mod remotes_file;
#[cfg(test)]
mod tests;

use crate::state::ServerState;
use address::{AddressKind, ParsedAddress};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

pub const FEATURE: &str = "remote_hosts.v1";
pub const CHANGED_EVENT: &str = "remote_hosts.changed";
pub const FILE_NAME: &str = "remote-hosts.json";
/// The `imported_sources` entry for `remotes.json`.
pub const REMOTES_FILE_SOURCE: &str = "remotes_json";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RemoteHost {
    pub id: String,
    pub name: String,
    pub address: String,
    pub kind: AddressKind,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub relay_tunnel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub token: Option<String>,
    #[serde(default)]
    pub allow_peer_control: bool,
    pub created_at_ms: i64,
    pub updated_at_ms: i64,
    /// Where the host came from: `client` (added through the RPCs), or the import source.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<String>,
}

impl RemoteHost {
    /// The host as a client sees it; `token` only for `local` clients.
    pub fn to_json(&self, cli_name: &str, local: bool) -> Value {
        let mut v = json!({
            "id": self.id,
            "name": self.name,
            "address": self.address,
            "kind": self.kind.as_str(),
            "cli_name": cli_name,
            "has_token": self.token.as_deref().is_some_and(|t| !t.is_empty()),
            "allow_peer_control": self.allow_peer_control,
            "created_at_ms": self.created_at_ms,
            "updated_at_ms": self.updated_at_ms,
        });
        if let Some(relay) = &self.relay_tunnel_id {
            v["relay_tunnel_id"] = json!(relay);
        }
        if local {
            v["token"] = json!(self.token.clone().unwrap_or_default());
        }
        v
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct Store {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    revision: u64,
    #[serde(default)]
    hosts: Vec<RemoteHost>,
    #[serde(default)]
    imported_sources: Vec<String>,
}

/// A host as a client sends it (`add`, `import`): the Terminal's record (`label`, `address`)
/// and Deck's (`name`, `url`, `allowPeerControl`) are both accepted.
#[derive(Debug, Clone, Default)]
pub struct HostInput {
    pub id: Option<String>,
    pub name: Option<String>,
    pub address: String,
    pub token: Option<String>,
    pub allow_peer_control: Option<bool>,
}

impl HostInput {
    pub fn from_json(v: &Value) -> Self {
        let s = |keys: &[&str]| {
            keys.iter()
                .find_map(|k| v.get(*k).and_then(Value::as_str))
                .map(str::trim)
                .map(String::from)
        };
        Self {
            id: s(&["id"]).filter(|x| !x.is_empty()),
            name: s(&["name", "label"]).filter(|x| !x.is_empty()),
            address: s(&["address", "url"]).unwrap_or_default(),
            token: s(&["token"]),
            allow_peer_control: v
                .get("allow_peer_control")
                .or_else(|| v.get("allowPeerControl"))
                .and_then(Value::as_bool),
        }
    }
}

#[derive(Debug, Default, PartialEq)]
pub struct ImportReport {
    pub already_imported: bool,
    pub imported: usize,
    pub merged: usize,
    pub skipped: Vec<(String, String)>,
}

pub struct RemoteHostRegistry {
    path: PathBuf,
    remotes_file: Option<PathBuf>,
    home: Option<String>,
    store: Mutex<Store>,
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

fn home_dir() -> Option<String> {
    std::env::var("HOME")
        .ok()
        .or_else(|| std::env::var("USERPROFILE").ok())
        .filter(|h| !h.is_empty())
}

fn valid_uuid(raw: &str) -> bool {
    uuid::Uuid::parse_str(raw).is_ok()
}

fn new_id() -> String {
    uuid::Uuid::new_v4().to_string().to_uppercase()
}

/// `cli_name` for each host in order: its name's slug, `-2`, `-3`… when taken.
fn cli_names(hosts: &[RemoteHost]) -> Vec<String> {
    let mut used = std::collections::HashSet::new();
    hosts
        .iter()
        .map(|h| {
            let base = address::cli_name(&h.name);
            let mut name = base.clone();
            let mut n = 2;
            while used.contains(&name) {
                name = format!("{base}-{n}");
                n += 1;
            }
            used.insert(name.clone());
            name
        })
        .collect()
}

impl RemoteHostRegistry {
    /// Loads `remote-hosts.json` from `state_dir`, then takes `remotes_file` (when given) once.
    pub fn open(state_dir: &Path, remotes_file: Option<PathBuf>) -> Self {
        let path = state_dir.join(FILE_NAME);
        let store = match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice::<Store>(&bytes) {
                Ok(store) => store,
                Err(err) => {
                    // Kept aside rather than overwritten: it may hold the only copy of the tokens.
                    let aside = state_dir.join(format!("{FILE_NAME}.unreadable-{}", now_ms()));
                    tracing::warn!(file = %path.display(), error = %err, aside = %aside.display(), "remote hosts file unreadable; starting empty");
                    let _ = std::fs::rename(&path, &aside);
                    Store::default()
                }
            },
            Err(_) => Store::default(),
        };
        let registry = Self { path, remotes_file, home: home_dir(), store: Mutex::new(store) };
        registry.import_remotes_file();
        registry
    }

    /// The `remotes.json` this registry imports and mirrors to.
    pub fn remotes_file(&self) -> Option<&Path> {
        self.remotes_file.as_deref()
    }

    fn import_remotes_file(&self) {
        let Some(file) = self.remotes_file.clone() else { return };
        if self.store.lock().imported_sources.iter().any(|s| s == REMOTES_FILE_SOURCE) {
            return;
        }
        let entries = match remotes_file::read_entries(&file) {
            Ok(entries) => entries,
            Err(err) => {
                tracing::warn!(error = %err, "remote hosts: remotes.json not imported");
                return;
            }
        };
        let inputs = entries
            .into_iter()
            .map(|e| HostInput {
                id: None,
                name: Some(e.name),
                address: e.url,
                token: Some(e.token),
                allow_peer_control: None,
            })
            .collect();
        match self.import(REMOTES_FILE_SOURCE, inputs, false) {
            Ok(report) if report.imported > 0 => {
                tracing::info!(imported = report.imported, file = %file.display(), "remote hosts imported from remotes.json")
            }
            Ok(_) => {}
            Err(err) => tracing::warn!(error = %err, "remote hosts: remotes.json import failed"),
        }
    }

    fn parse(&self, raw: &str) -> Result<ParsedAddress, address::AddressError> {
        address::parse(raw, self.home.as_deref())
    }

    pub fn revision(&self) -> u64 {
        self.store.lock().revision
    }

    /// Every host with its `cli_name`, in the saved order.
    pub fn list(&self) -> Vec<(RemoteHost, String)> {
        let store = self.store.lock();
        let names = cli_names(&store.hosts);
        store.hosts.iter().cloned().zip(names).collect()
    }

    pub fn list_json(&self, local: bool) -> Value {
        let revision = self.revision();
        let hosts: Vec<Value> = self.list().iter().map(|(h, n)| h.to_json(n, local)).collect();
        json!({ "revision": revision, "hosts": hosts })
    }

    fn host_json(&self, id: &str, local: bool) -> Value {
        self.list()
            .into_iter()
            .find(|(h, _)| h.id.eq_ignore_ascii_case(id))
            .map(|(h, n)| h.to_json(&n, local))
            .unwrap_or(Value::Null)
    }

    /// Saves the store (after a change) and mirrors it into `remotes.json`.
    fn commit(&self, store: &mut Store) -> anyhow::Result<()> {
        store.version = 1;
        store.revision += 1;
        let bytes = serde_json::to_vec_pretty(&*store)?;
        fugue_conversations::private_file::write_private_file(&self.path, &bytes)?;
        if let Some(file) = &self.remotes_file {
            let names = cli_names(&store.hosts);
            let mirrored: Vec<remotes_file::RemotesEntry> = store
                .hosts
                .iter()
                .zip(names)
                .filter(|(h, _)| h.kind.is_web())
                .map(|(h, name)| remotes_file::RemotesEntry {
                    name,
                    url: h.address.clone(),
                    token: h.token.clone().unwrap_or_default(),
                    source: None,
                })
                .collect();
            let addresses: Vec<String> = store.hosts.iter().map(|h| h.address.clone()).collect();
            if let Err(err) = remotes_file::write_mirror(file, &mirrored, &addresses) {
                tracing::warn!(error = %err, file = %file.display(), "remote hosts: remotes.json not updated");
            }
        }
        Ok(())
    }

    /// Adds a host; an address already saved updates that host's name and token instead.
    /// Returns the host's id and whether it is new.
    pub fn add(&self, input: HostInput) -> anyhow::Result<(String, bool)> {
        let parsed = self.parse(&input.address)?;
        let token = input
            .token
            .clone()
            .filter(|t| !t.is_empty())
            .or_else(|| parsed.extracted_token.clone());
        let mut store = self.store.lock();
        let now = now_ms();
        if let Some(existing) = store.hosts.iter_mut().find(|h| h.address == parsed.normalized) {
            if let Some(name) = input.name.clone() {
                existing.name = name;
            }
            if token.is_some() {
                existing.token = token;
            }
            if let Some(allow) = input.allow_peer_control {
                existing.allow_peer_control = allow;
            }
            existing.updated_at_ms = now;
            let id = existing.id.clone();
            self.commit(&mut store)?;
            return Ok((id, false));
        }
        let id = match input.id.filter(|i| valid_uuid(i)) {
            Some(i) if !store.hosts.iter().any(|h| h.id.eq_ignore_ascii_case(&i)) => i,
            _ => new_id(),
        };
        store.hosts.push(RemoteHost {
            id: id.clone(),
            name: input.name.unwrap_or_else(|| parsed.display_host.clone()),
            address: parsed.normalized,
            kind: parsed.kind,
            relay_tunnel_id: parsed.relay_tunnel_id,
            token,
            allow_peer_control: input.allow_peer_control.unwrap_or(false),
            created_at_ms: now,
            updated_at_ms: now,
            origin: Some("client".into()),
        });
        self.commit(&mut store)?;
        Ok((id, true))
    }

    /// Changes a host. `token: Some("")` clears it; `None` keeps it, except that a `remote`
    /// client moving the host to another address without giving a token drops the old one
    /// (it would otherwise be sent to an address of that client's choosing).
    pub fn update(
        &self,
        id: &str,
        name: Option<String>,
        address: Option<String>,
        token: Option<String>,
        allow_peer_control: Option<bool>,
        local: bool,
    ) -> anyhow::Result<()> {
        let parsed = address.as_deref().map(|a| self.parse(a)).transpose()?;
        let mut store = self.store.lock();
        let index = store
            .hosts
            .iter()
            .position(|h| h.id.eq_ignore_ascii_case(id))
            .ok_or_else(|| anyhow::anyhow!("not_found: no saved remote host {id}"))?;
        if let Some(p) = &parsed {
            if store.hosts.iter().enumerate().any(|(i, h)| i != index && h.address == p.normalized) {
                anyhow::bail!("duplicate_host: that remote host is already saved");
            }
        }
        if let Some(n) = &name {
            if n.trim().is_empty() {
                anyhow::bail!("bad_request: a host needs a name");
            }
        }
        let host = &mut store.hosts[index];
        if let Some(n) = name {
            host.name = n.trim().to_string();
        }
        let mut new_token = token.map(|t| t.trim().to_string());
        if let Some(p) = parsed {
            let moved = p.normalized != host.address;
            if new_token.as_deref().is_none_or(str::is_empty) && p.extracted_token.is_some() {
                new_token = p.extracted_token.clone();
            } else if moved && new_token.is_none() && !local {
                new_token = Some(String::new());
            }
            host.address = p.normalized;
            host.kind = p.kind;
            host.relay_tunnel_id = p.relay_tunnel_id;
        }
        if let Some(t) = new_token {
            host.token = (!t.is_empty()).then_some(t);
        }
        if let Some(allow) = allow_peer_control {
            host.allow_peer_control = allow;
        }
        host.updated_at_ms = now_ms();
        self.commit(&mut store)
    }

    pub fn remove(&self, id: &str) -> anyhow::Result<bool> {
        let mut store = self.store.lock();
        let before = store.hosts.len();
        store.hosts.retain(|h| !h.id.eq_ignore_ascii_case(id));
        if store.hosts.len() == before {
            return Ok(false);
        }
        self.commit(&mut store)?;
        Ok(true)
    }

    /// Takes a client's own saved hosts, once per `source`. Hosts are matched by normalized
    /// address: a match gains the token it lacked and `allow_peer_control` when the import has
    /// it. A host imported from `remotes.json` (an id no client knows) takes the client's id and
    /// name; with `prefer_ids` (the Terminal app, whose open windows refer to its ids) so does a
    /// host another client imported, but never one a client added itself.
    pub fn import(&self, source: &str, hosts: Vec<HostInput>, prefer_ids: bool) -> anyhow::Result<ImportReport> {
        let source = source.trim();
        if source.is_empty() {
            anyhow::bail!("bad_request: source required");
        }
        let mut store = self.store.lock();
        let mut report = ImportReport::default();
        if store.imported_sources.iter().any(|s| s == source) {
            report.already_imported = true;
            return Ok(report);
        }
        let now = now_ms();
        for input in hosts {
            let parsed = match self.parse(&input.address) {
                Ok(p) => p,
                Err(err) => {
                    report.skipped.push((input.address.clone(), err.to_string()));
                    continue;
                }
            };
            let token = input
                .token
                .clone()
                .filter(|t| !t.is_empty())
                .or_else(|| parsed.extracted_token.clone());
            let incoming_id = input.id.clone().filter(|i| valid_uuid(i));
            let id_free = |store: &Store, id: &str| !store.hosts.iter().any(|h| h.id.eq_ignore_ascii_case(id));
            if let Some(index) = store.hosts.iter().position(|h| h.address == parsed.normalized) {
                let origin = store.hosts[index].origin.as_deref();
                let adoptable = origin == Some(REMOTES_FILE_SOURCE)
                    || (prefer_ids && origin.is_some_and(|o| o != "client"));
                let adopt_id = adoptable && incoming_id.as_deref().is_some_and(|i| id_free(&store, i));
                let host = &mut store.hosts[index];
                if adopt_id {
                    host.id = incoming_id.clone().unwrap_or_default();
                    host.origin = Some(source.to_string());
                    if let Some(name) = input.name.clone() {
                        host.name = name;
                    }
                }
                if host.token.as_deref().is_none_or(str::is_empty) && token.is_some() {
                    host.token = token;
                }
                if input.allow_peer_control == Some(true) {
                    host.allow_peer_control = true;
                }
                host.updated_at_ms = now;
                report.merged += 1;
                continue;
            }
            let id = match incoming_id {
                Some(i) if id_free(&store, &i) => i,
                _ => new_id(),
            };
            store.hosts.push(RemoteHost {
                id,
                name: input.name.unwrap_or_else(|| parsed.display_host.clone()),
                address: parsed.normalized,
                kind: parsed.kind,
                relay_tunnel_id: parsed.relay_tunnel_id,
                token,
                allow_peer_control: input.allow_peer_control.unwrap_or(false),
                created_at_ms: now,
                updated_at_ms: now,
                origin: Some(source.to_string()),
            });
            report.imported += 1;
        }
        store.imported_sources.push(source.to_string());
        self.commit(&mut store)?;
        Ok(report)
    }

    /// The host `fugue --host NAME` means: by `cli_name`, then name (any case), then id.
    pub fn resolve(&self, name: &str) -> Option<(RemoteHost, String)> {
        let all = self.list();
        let wanted = name.trim();
        all.iter()
            .find(|(_, n)| n == wanted)
            .or_else(|| all.iter().find(|(h, _)| h.name.eq_ignore_ascii_case(wanted)))
            .or_else(|| all.iter().find(|(h, _)| h.id.eq_ignore_ascii_case(wanted)))
            .cloned()
    }
}

/// The `remotes.json` a server with this persistent directory mirrors: `FUGUE_REMOTES_FILE`
/// when set (`none` turns it off); otherwise only the default persistent directory's server
/// (the one the user runs) touches the user's file, never a test's or a `--state-dir` one's.
pub fn remotes_file_for_state_dir(state_dir: &Path) -> Option<PathBuf> {
    let explicit = std::env::var("FUGUE_REMOTES_FILE").ok().filter(|v| !v.trim().is_empty());
    if explicit.is_some() {
        return remotes_file::remotes_file_path();
    }
    if crate::state_dirs::same_dir(state_dir, &crate::state_dirs::default_persistent_dir()) {
        return remotes_file::remotes_file_path();
    }
    None
}

impl ServerState {
    /// This server's remote host list, loaded on first use.
    pub fn remote_hosts(&self) -> &RemoteHostRegistry {
        self.remote_hosts.get_or_init(|| {
            RemoteHostRegistry::open(&self.state_dir, remotes_file_for_state_dir(&self.state_dir))
        })
    }
}

pub fn handles(method: &str) -> bool {
    method.starts_with("remote_hosts.")
}

fn broadcast_change(state: &ServerState) {
    if let Some(mesh) = state.mesh.get() { mesh.sync_hosts(); }
    let payload = state.remote_hosts().list_json(false);
    state.emit_event(CHANGED_EVENT, None, None, None, payload);
}

fn str_param(params: &Value, key: &str) -> Option<String> {
    params.get(key).and_then(Value::as_str).map(String::from)
}

/// Answers a `remote_hosts.*` method. `local`: the request came over this machine's socket (or
/// named pipe); only then do answers carry tokens.
pub fn dispatch(state: &ServerState, method: &str, params: &Value, local: bool) -> anyhow::Result<Value> {
    let registry = state.remote_hosts();
    match method {
        "remote_hosts.list" => {
            let mut result = registry.list_json(local);
            if params["unrouted_only"] == true {
                if let Some(mesh) = state.mesh.get() {
                    mesh.filter_routed(&mut result);
                }
            }
            Ok(result)
        }
        "remote_hosts.add" => {
            let input = HostInput::from_json(params);
            if input.address.is_empty() {
                anyhow::bail!("bad_request: address required");
            }
            let (id, created) = registry.add(input)?;
            broadcast_change(state);
            Ok(json!({ "created": created, "host": registry.host_json(&id, local) }))
        }
        "remote_hosts.update" => {
            let id = str_param(params, "id").ok_or_else(|| anyhow::anyhow!("bad_request: id required"))?;
            registry.update(
                &id,
                str_param(params, "name").or_else(|| str_param(params, "label")),
                str_param(params, "address").or_else(|| str_param(params, "url")),
                str_param(params, "token"),
                params.get("allow_peer_control").and_then(Value::as_bool),
                local,
            )?;
            broadcast_change(state);
            Ok(json!({ "host": registry.host_json(&id, local) }))
        }
        "remote_hosts.remove" => {
            let id = str_param(params, "id").ok_or_else(|| anyhow::anyhow!("bad_request: id required"))?;
            let removed = registry.remove(&id)?;
            if removed {
                broadcast_change(state);
            }
            Ok(json!({ "removed": removed, "id": id }))
        }
        "remote_hosts.import" => {
            let source = str_param(params, "source").unwrap_or_default();
            let hosts: Vec<HostInput> = params
                .get("hosts")
                .and_then(Value::as_array)
                .map(|a| a.iter().map(HostInput::from_json).collect())
                .unwrap_or_default();
            let prefer_ids = params.get("prefer_ids").and_then(Value::as_bool).unwrap_or(false);
            let report = registry.import(&source, hosts, prefer_ids)?;
            if !report.already_imported {
                broadcast_change(state);
            }
            Ok(json!({
                "source": source,
                "already_imported": report.already_imported,
                "imported": report.imported,
                "merged": report.merged,
                "skipped": report.skipped.iter().map(|(a, e)| json!({ "address": a, "error": e })).collect::<Vec<_>>(),
            }))
        }
        "remote_hosts.resolve" => {
            let name = str_param(params, "name").ok_or_else(|| anyhow::anyhow!("bad_request: name required"))?;
            let (host, cli_name) = registry
                .resolve(&name)
                .ok_or_else(|| anyhow::anyhow!("not_found: no saved remote host named '{name}'"))?;
            Ok(json!({ "host": host.to_json(&cli_name, local) }))
        }
        other => Err(anyhow::anyhow!("method_not_found: {other}")),
    }
}
