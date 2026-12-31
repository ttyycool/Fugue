//! Automatic discovery over authenticated saved hosts. Only local IPC may configure it. Learned paths contain
//! node names and IDs, never reusable credentials or dialable remote addresses.
mod crypto;
mod directory;
mod gateway;
pub(crate) mod link;
mod route;
mod stream;
#[cfg(test)]
mod tests;

use crate::ServerState;
use anyhow::{bail, ensure, Context, Result};
use parking_lot::Mutex;
use route::{Packet, Table};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeMap, HashMap},
    net::{Ipv4Addr, TcpListener},
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::sync::{mpsc, watch, Semaphore};
use uuid::Uuid;

const CONNECT: Duration = Duration::from_secs(8);
const MAX_LINKS: usize = 64;
const MAX_STREAMS: usize = 128;
const MAX_HOPS: usize = 64;
const MAX_PACKET: usize = 60 * 1024;
const FEATURE: &str = "fugue-mesh/1";
const FILE: &str = "mesh-v1.json";

#[derive(Clone, Serialize, Deserialize)]
struct Config {
    id: Uuid,
    name: String,
    enabled: bool,
    port: u16,
    // Rebuild from the live host registry, including token edits and removals.
    // Do not keep a second copy of any credential on disk.
    #[serde(skip)]
    links: BTreeMap<String, [u8; 32]>,
}

impl Default for Config {
    fn default() -> Self {
        let id = Uuid::new_v4();
        Self {
            id,
            name: format!("Fugue-{}", &id.simple().to_string()[..8]),
            enabled: true,
            port: 0,
            links: BTreeMap::new(),
        }
    }
}

pub(crate) struct Mesh {
    state: Weak<ServerState>,
    id: Uuid,
    config: Mutex<Config>,
    changed: watch::Sender<u64>,
    topology: watch::Sender<u64>,
    table: Mutex<Table>,
    directory: Mutex<directory::Directory>,
    sessions: Mutex<HashMap<(Uuid, Uuid), mpsc::Sender<Packet>>>,
    connecting: Arc<Semaphore>,
    gateway: Mutex<Option<tokio::task::JoinHandle<()>>>,
    dialers: Mutex<HashMap<String, tokio::task::JoinHandle<()>>>,
}

impl Drop for Mesh {
    fn drop(&mut self) {
        for (_, task) in self.dialers.get_mut().drain() {
            task.abort();
        }
        if let Some(task) = self.gateway.get_mut().take() {
            task.abort()
        }
    }
}

impl ServerState {
    pub fn start_mesh(self: &Arc<Self>) -> Result<()> {
        if self.mesh.get().is_some() {
            return Ok(());
        }
        let mut config: Config = match std::fs::read(self.state_dir.join(FILE)) {
            Ok(data) => serde_json::from_slice(&data)?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Config::default(),
            Err(e) => return Err(e.into()),
        };
        let name = self.server_config().node_name;
        if valid_name(&name) {
            config.name = name;
        }
        let listener = if config.enabled && self.auth_token().is_some() {
            let socket = Mesh::listen(config.port)?;
            if config.port == 0 {
                config.port = socket.local_addr()?.port();
                save(self, &config)?;
            }
            Some(socket)
        } else {
            None
        };
        let mesh = Arc::new(Mesh {
            state: Arc::downgrade(self),
            id: config.id,
            config: Mutex::new(config),
            changed: watch::channel(0).0,
            topology: watch::channel(0).0,
            table: Mutex::new(Table::default()),
            directory: Mutex::default(),
            sessions: Mutex::new(HashMap::new()),
            connecting: Arc::new(Semaphore::new(32)),
            gateway: Mutex::new(None),
            dialers: Mutex::new(HashMap::new()),
        });
        if self.mesh.set(mesh.clone()).is_err() {
            return Ok(());
        }
        if let Some(listener) = listener {
            mesh.launch(listener)?;
            mesh.sync_hosts();
        }
        Ok(())
    }
}

fn save(state: &ServerState, config: &Config) -> Result<()> {
    fugue_conversations::private_file::write_private_file(
        &state.state_dir.join(FILE),
        &serde_json::to_vec_pretty(config)?,
    )?;
    Ok(())
}

pub(crate) fn dispatch(
    state: &Arc<ServerState>,
    method: &str,
    params: &Value,
    local: bool,
) -> Result<Value> {
    ensure!(local, "mesh management requires local IPC");
    state.start_mesh()?;
    let mesh = state.mesh.get().context("mesh unavailable")?;
    let mut guard = mesh.config.lock();
    let mut next = guard.clone();
    let mut listener = None;
    match method {
        "mesh.list" => {
            drop(guard);
            mesh.refresh_directory();
            return Ok(mesh.describe(&mesh.config.lock()));
        }
        "mesh.enable" => {
            ensure!(
                state.auth_token().is_some(),
                "configure a server token first"
            );
            if let Some(name) = params["name"].as_str() {
                ensure!(valid_name(name), "invalid node name");
                next.name = name.to_owned();
            }
            if mesh
                .gateway
                .lock()
                .as_ref()
                .is_none_or(|task| task.is_finished())
            {
                let socket = Mesh::listen(next.port)?;
                next.port = socket.local_addr()?.port();
                listener = Some(socket);
            }
            next.enabled = true;
        }
        "mesh.disable" => next.enabled = false,
        _ => bail!("unknown mesh command"),
    }
    save(state, &next)?;
    *guard = next.clone();
    mesh.changed.send_modify(|v| *v += 1);
    mesh.topology.send_modify(|v| *v += 1);
    if let Some(listener) = listener {
        mesh.launch(listener)?;
    } else if !next.enabled {
        if let Some(task) = mesh.gateway.lock().take() {
            task.abort()
        }
        mesh.table.lock().clear();
        mesh.sessions.lock().clear();
    }
    drop(guard);
    mesh.sync_hosts();
    Ok(mesh.describe(&mesh.config.lock()))
}

fn link_url(raw: &str) -> Result<String> {
    ensure!(
        !raw.contains(['?', '#', '@']),
        "use a host address without credentials"
    );
    let addr = fugue_core::address::parse(raw, None)
        .map_err(|_| anyhow::anyhow!("invalid mesh address"))?;
    let url = addr.ws_url.context("mesh requires HTTP(S) or WS(S)")?;
    Ok(format!(
        "{}/v1/mesh",
        url.strip_suffix("/v1/ws").context("invalid mesh address")?
    ))
}
fn valid_name(name: &str) -> bool {
    !name.trim().is_empty() && name.len() <= 64 && !name.chars().any(char::is_control)
}
impl Mesh {
    pub(crate) fn sync_hosts(self: &Arc<Self>) {
        let Some(state) = self.state.upgrade() else {
            return;
        };
        let mut cfg = self.config.lock();
        self.directory.lock().clear();
        let mut links = BTreeMap::new();
        if cfg.enabled && state.auth_token().is_some() {
            for (host, _) in state.remote_hosts().list() {
                let Some(token) = host.token.as_deref().filter(|t| !t.trim().is_empty()) else {
                    continue;
                };
                let Ok(url) = link_url(&host.address) else {
                    continue;
                };
                // Never redial a virtual route through the local gateway.
                if url.starts_with(&format!("ws://127.0.0.1:{}/", cfg.port)) {
                    continue;
                }
                links.insert(url, crypto::key(token, b"link"));
                if links.len() >= MAX_LINKS {
                    break;
                }
            }
        }
        let old = std::mem::replace(&mut cfg.links, links);
        self.dialers.lock().retain(|url, task| {
            let keep = cfg.links.get(url) == old.get(url) && !task.is_finished();
            if !keep {
                task.abort();
            }
            keep
        });
        for (addr, key) in &cfg.links {
            if !self.dialers.lock().contains_key(addr) {
                link::dial(self, addr.clone(), *key);
            }
        }
    }

    pub(crate) fn token_changed(&self) {
        self.directory.lock().clear();
        self.sessions.lock().clear();
        self.changed.send_modify(|v| *v += 1);
    }

    fn listen(port: u16) -> Result<TcpListener> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port))
            .context("mesh loopback port unavailable")?;
        listener.set_nonblocking(true)?;
        Ok(listener)
    }
    fn launch(self: &Arc<Self>, listener: TcpListener) -> Result<()> {
        let tcp = tokio::net::TcpListener::from_std(listener)?;
        let app = gateway::router(Arc::downgrade(self));
        *self.gateway.lock() = Some(tokio::spawn(async move {
            let _ = axum::serve(tcp, app).await;
        }));
        Ok(())
    }
    fn token(&self) -> Option<String> {
        self.state.upgrade()?.auth_token()
    }
    fn enabled(&self) -> bool {
        self.config.lock().enabled && self.token().is_some()
    }
    fn describe(&self, cfg: &Config) -> Value {
        let table = self.table.lock();
        let nodes = table
            .routes()
            .map(|(id, r)| {
                json!({"id":id,"name":r.name,"hops":r.path.len(),"path":r.path,
                "direct_address":table.address(id),
                "address":format!("http://127.0.0.1:{}/t/{}",cfg.port,id.simple())})
            })
            .collect::<Vec<_>>();
        let links = cfg
            .links
            .keys()
            .map(|url| {
                json!({
                    "address":url.trim_end_matches("/v1/mesh"),
                    "connected":table.connected(url)
                })
            })
            .collect::<Vec<_>>();
        let candidates = self.directory.lock().visible(&nodes, &table);
        json!({"enabled":cfg.enabled,"id":cfg.id,"name":cfg.name,"nodes":nodes,"links":links,
            "candidates":candidates})
    }
}
