//! The Codex/TRAE app-server, hosted by fugue-server (feature [`FEATURE`]).
//!
//! The server starts and supervises `codex app-server` / `traex app-server` itself (one per
//! provider and data directory, on a loopback WebSocket guarded by a capability token, restarted
//! when it crashes, stopped with the server), and every Codex/TRAE CLI that Fugue starts in a
//! terminal runs on it: the server adds `--remote <endpoint> --remote-auth-token-env
//! FUGUE_APP_SERVER_TOKEN -C <cwd>` to the command (see [`rewrite`]). The endpoint is the
//! server's own proxy ([`proxy`]): it forwards each CLI connection to the app-server and sees
//! every JSON-RPC message, so it knows the thread the CLI runs and everything that happens in it
//! (`fugue_agents::app_server::AppServerTracker`). From that it drives the block's activity
//! (phase, blocked kind and message, to-dos, conversation title), serves the thread to clients
//! (`app_server.block`, the Feishu cards' Track A) and acts on the thread for them: a prompt from
//! Deck or Feishu goes in as `turn/start` (or `turn/steer` while a turn runs), an approval or a
//! question is answered with the JSON-RPC response the app-server waits for, an interrupt is
//! `turn/interrupt`, all sent on the CLI's own connection so its terminal UI shows them live.
//!
//! Each block's environment carries `FUGUE_APP_SERVER_TOKEN` (the token the proxy knows the
//! block by) and `FUGUE_CODEX_APP_SERVER` / `FUGUE_TRAEX_APP_SERVER` (the endpoints), so a Codex
//! typed by hand can opt in with `codex --remote "$FUGUE_CODEX_APP_SERVER"
//! --remote-auth-token-env FUGUE_APP_SERVER_TOKEN`. Without it, it is read from its screen and
//! rollout as before.
//!
//! Cross-platform: Rust and tokio only; the app-server's watchdog wrapper (`/bin/sh`, so the
//! app-server dies with a crashed server) is Unix only. Both desktop platforms
//! use a shared, detached host for long-running app-servers by default.

mod history;
#[cfg(any(unix, windows))]
mod keeper_types;
#[cfg(unix)]
pub mod keeper;
#[cfg(windows)]
#[path = "keeper_windows.rs"]
pub mod keeper;
#[cfg(unix)]
pub mod upgrade;
pub mod proxy;
pub mod rewrite;
pub mod rpc;
pub mod supervisor;
pub mod transcript;

#[cfg(test)]
mod tests;

use crate::state::ServerState;
use fugue_agents::app_server::AppServerTracker;
use parking_lot::Mutex;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Weak};

/// Advertised in `server.version`'s `features`.
pub const FEATURE: &str = "codex_app_server.v1";
/// The variable a block's CLI reads its token from (`--remote-auth-token-env`).
pub const TOKEN_ENV: &str = "FUGUE_APP_SERVER_TOKEN";
/// How long one activity report holds; the server refreshes it while the CLI is connected.
pub const LEASE_MS: i64 = 30_000;
/// How often the report of a connected CLI is refreshed.
pub const LEASE_REFRESH_MS: u64 = 10_000;
/// `FUGUE_CODEX_APP_SERVER=0` switches all hosted app-servers off; `=1` opts both TRAE and Codex
/// into hosting.
pub const DISABLE_ENV: &str = "FUGUE_CODEX_APP_SERVER";
/// `FUGUE_CODEX_HOSTED_APP_SERVER=1` opts Codex into the hosted app-server (`--remote`); `=0`
/// forces Codex into direct terminal mode even if `codex_hosted_app_server` is true in config.
pub const CODEX_HOSTED_ENV: &str = "FUGUE_CODEX_HOSTED_APP_SERVER";

fn env_bool(name: &str) -> Option<bool> {
    let raw = std::env::var(name).ok()?;
    match raw.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => Some(true),
        "0" | "false" | "no" | "off" => Some(false),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Provider {
    Codex,
    Traex,
}

impl Provider {
    pub fn id(self) -> &'static str {
        match self {
            Provider::Codex => "codex",
            Provider::Traex => "traex",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "codex" => Some(Provider::Codex),
            "traex" | "trae" | "traecli" => Some(Provider::Traex),
            _ => None,
        }
    }

    /// The provider of a program name or path (`codex`, `/x/traex`, `codex.exe`).
    pub fn from_program(program: &str) -> Option<Self> {
        let base = program.rsplit(['/', '\\']).next().unwrap_or(program).to_ascii_lowercase();
        let base = base
            .strip_suffix(".exe")
            .or_else(|| base.strip_suffix(".cmd"))
            .or_else(|| base.strip_suffix(".bat"))
            .unwrap_or(&base);
        match base {
            "codex" => Some(Provider::Codex),
            "traex" | "traecli" => Some(Provider::Traex),
            _ => None,
        }
    }

    /// Executable names, in the order they are looked for.
    pub fn executables(self) -> &'static [&'static str] {
        match self {
            Provider::Codex => &["codex"],
            Provider::Traex => &["traex", "traecli"],
        }
    }

    /// The block variable holding this provider's endpoint.
    pub fn url_env(self) -> &'static str {
        match self {
            Provider::Codex => "FUGUE_CODEX_APP_SERVER",
            Provider::Traex => "FUGUE_TRAEX_APP_SERVER",
        }
    }

    /// The variable naming the provider's data directory, when the CLI has one.
    pub fn home_env(self) -> Option<&'static str> {
        match self {
            Provider::Codex => Some("CODEX_HOME"),
            Provider::Traex => None,
        }
    }

    pub const ALL: [Provider; 2] = [Provider::Codex, Provider::Traex];
}

/// One hosted app-server: a provider and the data directory it runs with (None: the server's
/// own environment decides).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct EndpointKey {
    pub provider: Provider,
    pub home: Option<PathBuf>,
}

/// Who a token belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenSubject {
    Block(String),
    /// A client attaching by hand (`app_server.endpoint`).
    Client,
}

pub struct AppServerHub {
    state: Weak<ServerState>,
    runtime: Option<tokio::runtime::Handle>,
    secret: String,
    /// Token files and saved ports (`<runtime dir>/app-server`).
    pub(crate) dir: PathBuf,
    endpoints: Mutex<HashMap<EndpointKey, Arc<supervisor::Endpoint>>>,
    /// The CLI connection each block runs (the newest).
    links: Mutex<HashMap<String, Arc<proxy::Connection>>>,
    next_conn: AtomicU64,
    /// Tests: what to run instead of the provider's CLI.
    launch_override: Mutex<HashMap<Provider, supervisor::Launch>>,
    /// App-servers run under keepers that outlive this server (`keeper.rs`) when set; under the
    /// watchdog that ends them with it otherwise.
    #[cfg(any(unix, windows))]
    keeper: Mutex<Option<keeper::KeeperConfig>>,
    /// Endpoints served again only for the terminals that still use them: an earlier server
    /// hosted them, new sessions of their provider no longer are (`enabled_for`), and the CLIs
    /// the handed-over terminals run still point at them (`retire_unused`).
    kept_for_terminals: Mutex<std::collections::HashSet<EndpointKey>>,
    /// True once the server stops or hands its terminals off (`stop_retiring`): from then on no
    /// endpoint is retired, whatever the terminals look like while they are let go. Held through
    /// a whole `retire_unused`, so a stop that begins meanwhile waits for it to finish.
    retiring_stopped: Mutex<bool>,
}

impl AppServerHub {
    pub fn new(state: &Arc<ServerState>) -> Self {
        let dir = state.runtime_dir.join("app-server");
        let _ = std::fs::create_dir_all(&dir);
        Self {
            state: Arc::downgrade(state),
            runtime: tokio::runtime::Handle::try_current().ok(),
            secret: token_secret(&dir),
            dir,
            endpoints: Mutex::new(HashMap::new()),
            links: Mutex::new(HashMap::new()),
            next_conn: AtomicU64::new(1),
            launch_override: Mutex::new(HashMap::new()),
            kept_for_terminals: Mutex::new(std::collections::HashSet::new()),
            retiring_stopped: Mutex::new(false),
            #[cfg(any(unix, windows))]
            keeper: Mutex::new(keeper::KeeperConfig::for_tests_from_environment()),
        }
    }

    pub(crate) fn state(&self) -> Option<Arc<ServerState>> {
        self.state.upgrade()
    }

    pub(crate) fn runtime(&self) -> Option<&tokio::runtime::Handle> {
        self.runtime.as_ref()
    }

    /// Hosting on: not switched off in the server's configuration or environment, and a runtime
    /// to run it on.
    pub fn enabled(&self) -> bool {
        if self.runtime.is_none() {
            return false;
        }
        if let Some(flag) = env_bool(DISABLE_ENV) {
            return flag;
        }
        self.state().is_some_and(|s| s.server_config().codex_app_server)
    }

    /// Whether `provider` attaches to the hosted app-server (`--remote`).
    /// TRAE stays hosted whenever [`enabled`] is true; Codex defaults to direct terminal mode so
    /// the interactive shell supplies functions/proxies, and opts back into hosting via
    /// `FUGUE_CODEX_HOSTED_APP_SERVER=1`, `FUGUE_CODEX_APP_SERVER=1`, or
    /// `server-config.json`'s `codex_hosted_app_server: true`.
    pub fn enabled_for(&self, provider: Provider) -> bool {
        if !self.enabled() {
            return false;
        }
        match provider {
            Provider::Traex => true,
            Provider::Codex => {
                if let Some(flag) = env_bool(CODEX_HOSTED_ENV) {
                    return flag;
                }
                if env_bool(DISABLE_ENV) == Some(true) {
                    return true;
                }
                self.state().is_some_and(|s| s.server_config().codex_hosted_app_server)
            }
        }
    }

    fn mac(&self, subject: &str) -> String {
        let mut h = Sha256::new();
        h.update(self.secret.as_bytes());
        h.update(b":");
        h.update(subject.as_bytes());
        h.finalize().iter().take(16).map(|b| format!("{b:02x}")).collect()
    }

    /// The token a block's CLI presents (`FUGUE_APP_SERVER_TOKEN`).
    pub fn token_for(&self, subject: &TokenSubject) -> String {
        let name = match subject {
            TokenSubject::Block(id) => id.as_str(),
            TokenSubject::Client => "client",
        };
        format!("fgas1.{name}.{}", self.mac(name))
    }

    /// Who presented `token`, when it is one of this server's.
    pub fn verify_token(&self, token: &str) -> Option<TokenSubject> {
        let rest = token.trim().strip_prefix("fgas1.")?;
        let (name, mac) = rest.rsplit_once('.')?;
        if name.is_empty() || mac.len() != 32 || self.mac(name) != mac {
            return None;
        }
        Some(if name == "client" { TokenSubject::Client } else { TokenSubject::Block(name.to_string()) })
    }

    /// The endpoint of `key`, its proxy listening (the app-server itself starts with the first
    /// CLI that connects).
    pub fn endpoint(self: &Arc<Self>, key: EndpointKey) -> anyhow::Result<Arc<supervisor::Endpoint>> {
        if let Some(ep) = self.endpoints.lock().get(&key) {
            return Ok(Arc::clone(ep));
        }
        let runtime = self.runtime.clone().ok_or_else(|| anyhow::anyhow!("no async runtime"))?;
        let ep = supervisor::Endpoint::bind(self, key.clone(), &runtime)?;
        let mut map = self.endpoints.lock();
        Ok(Arc::clone(map.entry(key).or_insert(ep)))
    }

    /// Serves `key`'s endpoint only for the terminals that still use it (`retire_unused`).
    pub(crate) fn keep_for_terminals(&self, key: EndpointKey) {
        self.kept_for_terminals.lock().insert(key);
    }

    /// Whether some endpoint is served only for the terminals that still use it.
    pub fn keeps_endpoints_for_terminals(&self) -> bool {
        !self.kept_for_terminals.lock().is_empty()
    }

    /// The server stops or hands its terminals off: no endpoint is retired any more (the next
    /// server may serve them on). Waits for a `retire_unused` in progress.
    pub fn stop_retiring(&self) {
        *self.retiring_stopped.lock() = true;
    }

    /// Whether `stop_retiring` was called.
    pub fn retiring_stopped(&self) -> bool {
        *self.retiring_stopped.lock()
    }

    /// Stops the endpoints kept for terminals (`keep_for_terminals`) that nothing is connected to
    /// (a block's CLI or a client, counted per endpoint) and `in_use(key, url)` says no terminal
    /// depends on any more (their app-servers end with them); an endpoint whose provider is
    /// hosted for new sessions again is an ordinary one from then on. Stops nothing once the
    /// server stops (`stop_retiring`). The number stopped.
    pub fn retire_unused(&self, in_use: impl Fn(&EndpointKey, &str) -> bool) -> usize {
        let stopping = self.retiring_stopped.lock();
        if *stopping {
            return 0;
        }
        let keys: Vec<EndpointKey> = self.kept_for_terminals.lock().iter().cloned().collect();
        let mut stopped = 0;
        for key in keys {
            let endpoint = self.endpoints.lock().get(&key).cloned();
            let Some(endpoint) = endpoint.filter(|_| !self.enabled_for(key.provider)) else {
                self.kept_for_terminals.lock().remove(&key);
                continue;
            };
            if endpoint.connections.load(Ordering::Acquire) > 0 || in_use(&key, &endpoint.url()) {
                continue;
            }
            endpoint.stop(false);
            self.endpoints.lock().remove(&key);
            self.kept_for_terminals.lock().remove(&key);
            stopped += 1;
        }
        stopped
    }

    pub fn endpoints(&self) -> Vec<Arc<supervisor::Endpoint>> {
        self.endpoints.lock().values().cloned().collect()
    }

    /// The endpoint's URL for a block's CLI (`ws://127.0.0.1:PORT`).
    pub fn url_for(self: &Arc<Self>, provider: Provider, home: Option<PathBuf>) -> Option<String> {
        if !self.enabled_for(provider) {
            return None;
        }
        self.endpoint(EndpointKey { provider, home }).ok().map(|ep| ep.url())
    }

    pub(crate) fn launch_for(&self, provider: Provider) -> Option<supervisor::Launch> {
        self.launch_override.lock().get(&provider).cloned()
    }

    /// Tests: run `launch` instead of the provider's CLI.
    #[doc(hidden)]
    pub fn set_launch_override(&self, provider: Provider, launch: Option<supervisor::Launch>) {
        let mut map = self.launch_override.lock();
        match launch {
            Some(l) => map.insert(provider, l),
            None => map.remove(&provider),
        };
    }

    pub(crate) fn next_connection_id(&self) -> u64 {
        self.next_conn.fetch_add(1, Ordering::Relaxed)
    }

    /// The CLI connection of a block, while one is open.
    pub fn connection(&self, block_id: &str) -> Option<Arc<proxy::Connection>> {
        self.links.lock().get(block_id).cloned().filter(|c| !c.is_closed())
    }

    /// Whether the block's CLI runs on the hosted app-server with a thread the server knows.
    pub fn is_attached(&self, block_id: &str) -> bool {
        self.connection(block_id).is_some_and(|c| c.tracker.lock().thread_id().is_some())
    }

    /// The conversation title the app-server gave the block's thread.
    pub fn thread_name(&self, block_id: &str) -> Option<String> {
        self.connection(block_id).and_then(|c| c.tracker.lock().thread_name().map(String::from))
    }

    /// A copy of the block's tracker, while its CLI is attached.
    pub fn tracker(&self, block_id: &str) -> Option<AppServerTracker> {
        self.connection(block_id).map(|c| c.tracker.lock().clone())
    }

    pub(crate) fn link(&self, conn: &Arc<proxy::Connection>) {
        if let Some(block) = &conn.block_id {
            self.links.lock().insert(block.clone(), Arc::clone(conn));
        }
    }

    pub(crate) fn unlink(&self, conn: &Arc<proxy::Connection>) {
        let Some(block) = &conn.block_id else { return };
        let mut links = self.links.lock();
        if links.get(block).is_some_and(|c| Arc::ptr_eq(c, conn)) {
            links.remove(block);
        }
    }

    /// Applies a connection's thread to its block: the activity report, the to-do list, the
    /// title; then tells clients (`app_server.changed`). `closing`: the CLI went away, the report
    /// is let go at once.
    pub(crate) fn apply(&self, conn: &proxy::Connection, closing: bool) {
        let Some(block_id) = conn.block_id.as_deref() else { return };
        let Some(state) = self.state() else { return };
        let Some(block) = state.get_block(block_id) else { return };
        let (report, todos, name, revision, phase, thread) = {
            let t = conn.tracker.lock();
            let lease = if closing { fugue_agents::machine::APP_SERVER_LEASE_MIN_MS } else { LEASE_MS };
            (t.report(lease), t.todos(), t.thread_name().map(String::from), t.revision(), t.phase(), t.thread_id().map(String::from))
        };
        let Some(report) = report else { return };
        let todos = {
            let mut last = conn.applied_todos.lock();
            if *last != todos {
                *last = todos.clone();
                todos
            } else {
                None
            }
        };
        block.apply_app_server(&state, report, todos);
        block.set_app_server_title(&state, conn.provider.id(), if closing { None } else { thread.clone() }, name);
        let mut last_rev = conn.announced_revision.lock();
        if *last_rev != revision || closing {
            *last_rev = revision;
            let snap = block.snapshot();
            state.emit_event(
                "app_server.changed",
                Some(snap.session_id.clone()),
                Some(snap.window_id.clone()),
                Some(block_id.to_string()),
                json!({
                    "block_id": block_id,
                    "provider": conn.provider.id(),
                    "thread_id": thread,
                    "phase": phase,
                    "revision": revision,
                    "attached": !closing,
                }),
            );
        }
    }

    /// The server is stopping: every hosted app-server ends (`keep_running` false), or, run by a
    /// keeper, runs on for the next server (`keep_running` true: a restart that keeps the
    /// terminals). The proxies stop listening either way.
    pub fn shutdown(&self, keep_running: bool) {
        self.stop_retiring();
        for ep in self.endpoints() {
            ep.stop(keep_running);
        }
    }

    /// Run the app-servers under keepers from now on (`keeper.rs`), or under the watchdog (None).
    #[cfg(any(unix, windows))]
    pub fn set_keeper(&self, config: Option<keeper::KeeperConfig>) {
        *self.keeper.lock() = config;
    }

    #[cfg(any(unix, windows))]
    pub(crate) fn keeper_config(&self) -> Option<keeper::KeeperConfig> {
        self.keeper.lock().clone()
    }

    /// The endpoints keepers left records for in this runtime directory (an earlier server's
    /// app-servers, to adopt).
    #[cfg(any(unix, windows))]
    pub fn kept_endpoint_keys(&self) -> Vec<EndpointKey> {
        let Ok(entries) = std::fs::read_dir(&self.dir) else { return Vec::new() };
        let mut keys: Vec<EndpointKey> = entries
            .flatten()
            .filter(|e| e.file_name().to_string_lossy().ends_with(".keeper.json"))
            .filter_map(|e| keeper::read_record(&e.path()))
            .filter_map(|r| Some(EndpointKey { provider: Provider::parse(&r.provider)?, home: r.home.map(PathBuf::from) }))
            .collect();
        keys.dedup();
        keys
    }

    pub fn status_json(&self) -> Value {
        let endpoints: Vec<Value> = self.endpoints().iter().map(|ep| ep.status_json()).collect();
        let blocks: Vec<Value> = self
            .links
            .lock()
            .iter()
            .filter(|(_, c)| !c.is_closed())
            .map(|(id, c)| {
                let t = c.tracker.lock();
                json!({
                    "block_id": id,
                    "provider": c.provider.id(),
                    "thread_id": t.thread_id(),
                    "phase": t.phase(),
                    "connection": c.id,
                })
            })
            .collect();
        json!({
            "enabled": self.enabled(),
            "providers": {
                "codex": self.enabled_for(Provider::Codex),
                "traex": self.enabled_for(Provider::Traex),
            },
            "endpoints": endpoints,
            "blocks": blocks,
        })
    }
}

/// The key block tokens are made with: the one in `<dir>/token-secret` (0600) when there is one,
/// else a new one saved there. Kept across server runs (the runtime directory lives until a
/// reboot, as the terminals do) so a terminal a previous server handed over, or left running in
/// its holder when it crashed, still presents a token this server knows, and its CLI reconnects
/// to the same block.
fn token_secret(dir: &std::path::Path) -> String {
    let path = dir.join("token-secret");
    if let Ok(saved) = std::fs::read_to_string(&path) {
        let saved = saved.trim();
        if saved.len() == 64 && saved.chars().all(|c| c.is_ascii_hexdigit()) {
            return saved.to_string();
        }
    }
    let secret = uuid::Uuid::new_v4().simple().to_string() + &uuid::Uuid::new_v4().simple().to_string();
    let tmp = dir.join(format!("token-secret.tmp-{}", std::process::id()));
    let written = {
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        options.open(&tmp).and_then(|mut f| std::io::Write::write_all(&mut f, secret.as_bytes()))
    };
    if written.is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    }
    secret
}

/// Whether a command-line argument names the endpoint at `url` (`ws://127.0.0.1:PORT`): the URL
/// itself, or `--remote=<url>`, a trailing slash allowed. Never another port that starts with
/// the same digits.
pub(crate) fn names_url(arg: &str, url: &str) -> bool {
    let named = arg.strip_prefix("--remote=").unwrap_or(arg);
    named.strip_suffix('/').unwrap_or(named) == url
}

/// Before a block's process starts: its app-server variables, and the command attached to the
/// hosted app-server when it starts Codex or TRAE's terminal UI.
pub fn prepare_block(
    state: &Arc<ServerState>,
    block_id: &str,
    cwd: &std::path::Path,
    command: Option<Vec<String>>,
    env: &mut HashMap<String, String>,
) -> Option<Vec<String>> {
    let hub = state.app_server();
    if !hub.enabled() {
        return command;
    }
    env.insert(TOKEN_ENV.to_string(), hub.token_for(&TokenSubject::Block(block_id.to_string())));
    for provider in Provider::ALL {
        if let Some(url) = hub.url_for(provider, None) {
            env.insert(provider.url_env().to_string(), url);
        }
    }
    let argv = command?;
    let Some(provider) = argv.first().and_then(|p| Provider::from_program(p)) else { return Some(argv) };
    let Some(url) = env.get(provider.url_env()).cloned() else { return Some(argv) };
    Some(rewrite::attach_argv(&argv, &url, Some(&cwd.to_string_lossy())).unwrap_or(argv))
}
