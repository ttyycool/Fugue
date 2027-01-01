//! The server's one configuration at run time: `server-config.json` (see `config.rs`), the
//! command-line overrides of this run, and applying either live (`server.set_config`).

use crate::config::PersistedServerConfig;
use crate::state::{ServerState, SERVER_VERSION};

/// In `server.version` / `server.info` `features`: `server.set_config` takes `tunnel_secret`
/// with `tunnel_id` (a tunnel identity handed over by the program that ran the tunnel before).
pub const TUNNEL_IDENTITY_FEATURE: &str = "relay.tunnel_identity";
use crate::transport::build_http_router;
use fugue_feishu::RelayTarget;
use serde_json::{json, Value};
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::task::JoinHandle;
use tracing::{info, warn};

/// `--preview-port <port|auto|none>` (`FUGUE_PREVIEW_PORT`): the preview origin's listener
/// (`fugue_web::web_terminal::preview`), on the HTTP listener's interface.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PreviewPort {
    /// The HTTP port + 1 when the HTTP port is a fixed one (17777 -> 17778), else (or when that
    /// one is taken) any free port.
    #[default]
    Auto,
    Fixed(u16),
    Off,
}

impl std::str::FromStr for PreviewPort {
    type Err = anyhow::Error;
    fn from_str(raw: &str) -> anyhow::Result<Self> {
        match raw.trim() {
            "auto" | "" => Ok(Self::Auto),
            "none" | "off" => Ok(Self::Off),
            port => Ok(Self::Fixed(port.parse().map_err(|_| anyhow::anyhow!("invalid preview port: {port}"))?)),
        }
    }
}

impl PreviewPort {
    /// The ports to try in turn, for an HTTP listener asked for `http_port`.
    fn candidates(self, http_port: u16) -> Vec<u16> {
        match self {
            Self::Off => Vec::new(),
            Self::Fixed(port) => vec![port],
            Self::Auto => match http_port.checked_add(1).filter(|_| http_port != 0) {
                Some(next) => vec![next, 0],
                None => vec![0],
            },
        }
    }
}

/// Settings given on the command line or in the environment for this run. They win over the
/// file and are never written to it.
#[derive(Debug, Clone, Default)]
pub struct CliOverrides {
    /// `--http-bind <addr|none>`: an exact address, or no HTTP listener at all.
    pub http_bind: Option<Option<SocketAddr>>,
    /// `--preview-port <port|auto|none>`; `None` is `auto`.
    pub preview_port: Option<PreviewPort>,
    pub auth_token: Option<String>,
    /// `--relay <url|none>` / `FUGUE_RELAY_URL`.
    pub relay: Option<Option<String>>,
    pub relay_auth_token: Option<String>,
    pub tunnel_id: Option<String>,
    pub node_name: Option<String>,
}

impl CliOverrides {
    fn names(&self) -> Vec<&'static str> {
        let mut out = Vec::new();
        if self.http_bind.is_some() {
            // Keep the original flag for older clients. Both settings are
            // read-only while an exact address (or "none") is in force.
            out.extend(["http_bind", "http_port", "allow_lan"]);
        }
        if self.auth_token.is_some() {
            out.push("auth_token");
        }
        if self.relay.is_some() {
            out.push("relay_url");
        }
        if self.relay_auth_token.is_some() {
            out.push("relay_auth_token");
        }
        if self.tunnel_id.is_some() {
            out.push("tunnel_id");
        }
        if self.node_name.is_some() {
            out.push("node_name");
        }
        if self.preview_port.is_some() {
            out.push("preview_port");
        }
        out
    }
}

#[derive(Debug, Clone)]
pub struct ServerConfigState {
    /// What `server-config.json` holds. Without a file: listen on a free loopback port, no relay
    /// (how the Mac app has always started its server).
    pub saved: PersistedServerConfig,
    pub cli: CliOverrides,
}

impl Default for ServerConfigState {
    fn default() -> Self {
        Self {
            saved: PersistedServerConfig {
                http_port: 0,
                allow_lan: false,
                ..PersistedServerConfig::default()
            },
            cli: CliOverrides::default(),
        }
    }
}

impl ServerConfigState {
    /// Publish a patch only after validation and persistence have succeeded.
    /// Otherwise a later, unrelated edit could save part of a rejected patch.
    fn commit(&mut self, mut next: PersistedServerConfig, dir: &std::path::Path) -> std::io::Result<()> {
        if self.cli.auth_token.is_none() && next.auth_token.trim().is_empty() {
            next.ensure_token();
        }
        next.save(dir)?;
        self.saved = next;
        Ok(())
    }

    /// The configuration in force: the file with this run's overrides on top.
    pub fn effective(&self) -> PersistedServerConfig {
        let mut cfg = self.saved.clone();
        if let Some(bind) = self.cli.http_bind {
            // Project the override into the reported values. http_bind()
            // keeps the exact address and the saved defaults stay untouched.
            cfg.http_port = bind.map_or(0, |addr| addr.port());
            cfg.allow_lan = bind.is_some_and(|addr| !addr.ip().is_loopback());
        }
        if let Some(token) = &self.cli.auth_token {
            cfg.auth_token = token.clone();
        }
        if let Some(relay) = &self.cli.relay {
            cfg.relay_enabled = relay.is_some();
            cfg.relay_url = relay.clone().unwrap_or_default();
        }
        if let Some(token) = &self.cli.relay_auth_token {
            cfg.relay_auth_token = token.clone();
        }
        if let Some(id) = &self.cli.tunnel_id {
            cfg.tunnel_id = id.clone();
        }
        if let Some(name) = &self.cli.node_name {
            cfg.node_name = name.clone();
        }
        cfg
    }

    pub fn http_bind(&self) -> Option<SocketAddr> {
        match self.cli.http_bind {
            Some(bind) => bind,
            None => Some(self.effective().bind_addr()),
        }
    }
}

/// The HTTP listener serving `/v1/ws`, `/mobile` and the web terminal, and the preview origin's
/// listener beside it.
#[derive(Default)]
pub struct HttpListener {
    requested: Option<SocketAddr>,
    local_addr: Option<SocketAddr>,
    task: Option<JoinHandle<()>>,
    error: Option<String>,
    preview_addr: Option<SocketAddr>,
    preview_task: Option<JoinHandle<()>>,
}

fn non_empty(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

impl ServerState {
    /// Loads the configuration at startup, adopting a relay older versions kept in the Feishu
    /// settings, and applies it. The HTTP listener is started by `start_http_listener`.
    pub fn init_server_config(self: &Arc<Self>, cli: CliOverrides) -> anyhow::Result<()> {
        let file = PersistedServerConfig::load_if_exists(&self.state_dir);
        let mut persist = false;
        let mut saved = match file {
            Some(cfg) => cfg,
            None => ServerConfigState::default().saved,
        };
        if saved.auth_token.trim().is_empty() {
            if let Ok(tok) = std::fs::read_to_string(self.state_dir.join("server.token")) {
                if let Some(tok) = non_empty(&tok) {
                    saved.auth_token = tok;
                    persist = true;
                }
            }
        }
        if let Some((enabled, host, port)) = self.feishu().take_legacy_relay() {
            if saved.adopt_legacy_relay(enabled, &host, port) {
                info!(relay = %saved.relay_url, enabled, "moved the relay from the Feishu settings into server-config.json");
                persist = true;
            }
        }
        *self.server_config.write() = ServerConfigState { saved, cli };
        self.apply_server_config(persist)
    }

    pub fn server_config(&self) -> PersistedServerConfig {
        self.server_config.read().saved.clone()
    }

    /// The screen readers' switches in force (read by the activity pump every pass).
    pub fn activity_screen_config(&self) -> fugue_agents::screen::ScreenConfig {
        self.server_config.read().saved.activity.clone()
    }

    /// Changes the saved configuration (the fields present in `patch`), saves it and applies it.
    /// `regenerate_token: true` replaces the server's token.
    pub fn update_server_config(self: &Arc<Self>, patch: &Value) -> anyhow::Result<Value> {
        let mut app_server_changed = false;
        {
            let mut st = self.server_config.write();
            let mut cfg = st.saved.clone();
            if let Some(port) = patch.get("http_port").and_then(Value::as_u64) {
                cfg.http_port = u16::try_from(port).map_err(|_| anyhow::anyhow!("http_port out of range"))?;
            }
            if let Some(v) = patch.get("allow_lan").and_then(Value::as_bool) {
                cfg.allow_lan = v;
            }
            if let Some(v) = patch.get("auth_token").and_then(Value::as_str) {
                cfg.auth_token = v.trim().to_string();
            }
            if patch.get("regenerate_token").and_then(Value::as_bool) == Some(true) {
                cfg.auth_token.clear();
            }
            if let Some(v) = patch.get("relay_enabled").and_then(Value::as_bool) {
                cfg.relay_enabled = v;
            }
            if let Some(v) = patch.get("relay_url").and_then(Value::as_str) {
                if let Some(url) = non_empty(v) {
                    fugue_web::relay_client::parse_relay_endpoint(&url)?;
                }
                cfg.relay_url = v.trim().to_string();
            }
            if let Some(v) = patch.get("relay_auth_token").and_then(Value::as_str) {
                cfg.relay_auth_token = v.trim().to_string();
            }
            // `tunnel_secret` with `tunnel_id`: the identity of a tunnel another program ran
            // for this machine (the Terminal app, before the server took the tunnel over), so
            // the relay keeps giving this machine the same public address. Write-only: no
            // reply carries it.
            if let Some(secret) = patch.get("tunnel_secret").and_then(Value::as_str) {
                let id = patch
                    .get("tunnel_id")
                    .and_then(Value::as_str)
                    .ok_or_else(|| anyhow::anyhow!("tunnel_secret needs tunnel_id"))?;
                cfg.tunnel_id = self.feishu().adopt_tunnel_identity(id, secret)?;
            } else if let Some(v) = patch.get("tunnel_id").and_then(Value::as_str) {
                cfg.tunnel_id = v.trim().to_string();
            }
            if let Some(v) = patch.get("node_name").and_then(Value::as_str) {
                cfg.node_name = v.trim().to_string();
            }
            if let Some(v) = patch.get("codex_app_server").and_then(Value::as_bool) {
                if cfg.codex_app_server != v {
                    app_server_changed = true;
                }
                cfg.codex_app_server = v;
            }
            if let Some(v) = patch.get("codex_hosted_app_server").and_then(Value::as_bool) {
                if cfg.codex_hosted_app_server != v {
                    app_server_changed = true;
                }
                cfg.codex_hosted_app_server = v;
            }
            // `activity: {enabled?, disabled_detectors?}`: the screen readers' kill switches.
            if let Some(activity) = patch.get("activity").and_then(Value::as_object) {
                if let Some(v) = activity.get("enabled").and_then(Value::as_bool) {
                    cfg.activity.enabled = v;
                }
                if let Some(list) = activity.get("disabled_detectors").and_then(Value::as_array) {
                    cfg.activity.disabled_detectors = list
                        .iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect();
                }
            }
            st.commit(cfg, &self.state_dir)?;
        }
        self.apply_server_config(false)?;
        if app_server_changed {
            self.emit_event("app_server.status_changed", None, None, None, self.app_server().status_json());
        }
        let state = Arc::clone(self);
        tokio::spawn(async move {
            if let Err(err) = state.start_http_listener().await {
                warn!(error = %err, "could not move the HTTP listener to the new address");
            }
        });
        Ok(self.server_config_json())
    }

    /// The relay settings the Feishu settings of older Mac apps still send: a relay host there
    /// sets the server's relay. An empty host changes nothing.
    pub fn adopt_relay_from_feishu_settings(self: &Arc<Self>, enabled: bool, host: &str, port: u16) -> anyhow::Result<()> {
        let Some(host) = non_empty(host) else { return Ok(()) };
        let changed = {
            let mut st = self.server_config.write();
            let mut probe = PersistedServerConfig { relay_url: String::new(), ..st.saved.clone() };
            probe.adopt_legacy_relay(enabled, &host, port);
            let changed = probe.relay_url != st.saved.relay_url || probe.relay_enabled != st.saved.relay_enabled;
            if changed {
                st.commit(probe, &self.state_dir)?;
            }
            changed
        };
        if changed {
            self.apply_server_config(false)?;
        }
        Ok(())
    }

    /// Token, relay and saved file follow the configuration. The server always has a token:
    /// its HTTP port is reachable by every process on this machine, through the relay, and on
    /// the network when `allow_lan` is on; the token is generated once and kept in the file.
    fn apply_server_config(self: &Arc<Self>, mut persist: bool) -> anyhow::Result<()> {
        let effective = {
            let mut st = self.server_config.write();
            if st.cli.auth_token.is_none() && st.saved.auth_token.trim().is_empty() {
                st.saved.ensure_token();
                persist = true;
            }
            if persist {
                st.saved.save(&self.state_dir)?;
            }
            st.effective()
        };
        let token = non_empty(&effective.auth_token);
        if let Some(tok) = &token {
            let _ = fugue_conversations::private_file::write_private_file(
                &self.state_dir.join("server.token"),
                format!("{tok}\n").as_bytes(),
            );
        }
        self.set_auth_token(token);

        let target = match effective.relay_endpoint() {
            Some(url) => match fugue_web::relay_client::parse_relay_endpoint(&url) {
                Ok((host, port)) => Some(RelayTarget {
                    host,
                    port,
                    tunnel_id: non_empty(&effective.tunnel_id),
                    auth_token: non_empty(&effective.relay_auth_token),
                }),
                Err(err) => {
                    warn!(relay = %url, error = %err, "ignoring an invalid relay address");
                    None
                }
            },
            None => None,
        };
        self.refresh_relay_node_meta();
        self.feishu().set_relay_target(target);
        Ok(())
    }

    /// Starts the HTTP listener, or moves it when the configuration asks for another address.
    /// The old one is closed first, so the same port can be taken on another interface; if the
    /// new address cannot be bound, the old one is taken again.
    pub async fn start_http_listener(self: &Arc<Self>) -> anyhow::Result<()> {
        let desired = self.server_config.read().http_bind();
        let mut listener = self.http_listener.lock().await;
        if listener.task.is_some() && listener.requested == desired {
            return Ok(());
        }
        let previous = listener.requested;
        if let Some(task) = listener.task.take() {
            task.abort();
            let _ = task.await;
        }
        if let Some(task) = listener.preview_task.take() {
            task.abort();
            let _ = task.await;
        }
        listener.local_addr = None;
        listener.preview_addr = None;
        listener.requested = desired;
        let Some(addr) = desired else {
            listener.error = None;
            self.set_http_base_url(None);
            self.feishu().set_preview_listener(0);
            return Ok(());
        };
        let bound = match tokio::net::TcpListener::bind(addr).await {
            Ok(l) => Ok(l),
            Err(err) => {
                let message = format!("cannot listen on {addr}: {err}");
                warn!("{message}");
                listener.error = Some(message.clone());
                match previous {
                    Some(prev) if Some(prev) != desired => {
                        listener.requested = Some(prev);
                        tokio::net::TcpListener::bind(prev).await.map_err(|_| anyhow::anyhow!(message))
                    }
                    _ => Err(anyhow::anyhow!(message)),
                }
            }
        };
        let tcp = bound?;
        if listener.requested == desired {
            listener.error = None;
        }
        let local_addr = tcp.local_addr()?;
        let router = build_http_router(Arc::clone(self));
        listener.task = Some(tokio::spawn(async move {
            let _ = axum::serve(tcp, router).await;
        }));
        listener.local_addr = Some(local_addr);

        // The preview origin: on the same interface, never the HTTP port itself.
        let setting = self.server_config.read().cli.preview_port.unwrap_or_default();
        let requested_port = listener.requested.map(|a| a.port()).unwrap_or(0);
        for port in setting.candidates(requested_port) {
            if port != 0 && port == local_addr.port() {
                continue;
            }
            match tokio::net::TcpListener::bind((local_addr.ip(), port)).await {
                Ok(tcp) => {
                    let preview_addr = tcp.local_addr()?;
                    let web_terminal = std::sync::Arc::clone(self.feishu().web_terminal());
                    listener.preview_task = Some(tokio::spawn(fugue_web::web_terminal::preview::serve(tcp, web_terminal)));
                    listener.preview_addr = Some(preview_addr);
                    info!(addr = %preview_addr, "fugue-server preview origin listening");
                    break;
                }
                Err(err) => warn!(port, error = %err, "cannot listen for the preview origin"),
            }
        }
        self.feishu().set_preview_listener(listener.preview_addr.map(|a| a.port()).unwrap_or(0));
        drop(listener);

        let base = format!("http://{local_addr}");
        info!(url = %base, mobile = %format!("{base}/mobile"), "fugue-server HTTP/WS + Mobile PWA + WebTerminal listening");
        let _ = std::fs::write(self.runtime_dir.join("server.http"), format!("{base}\n"));
        self.set_http_base_url(Some(base.clone()));
        self.refresh_relay_node_meta();
        self.feishu().set_http_listener(base, local_addr.port());
        if self.web_nav_push.set(()).is_ok() {
            crate::web_shell_rpc::spawn_nav_push(self);
        }
        Ok(())
    }

    /// What the relay lists for this server (its `/_fugue/nodes`).
    fn refresh_relay_node_meta(&self) {
        let effective = self.server_config.read().effective();
        let local_addr = self.http_listener.try_lock().ok().and_then(|l| l.local_addr);
        let mut direct_urls = Vec::new();
        if let Some(addr) = local_addr.filter(|a| !a.ip().is_loopback()) {
            if addr.ip().is_unspecified() {
                if let Some(lan_ip) = fugue_web::relay_client::detect_primary_lan_ip() {
                    direct_urls.push(format!("http://{lan_ip}:{}", addr.port()));
                }
            } else {
                direct_urls.push(format!("http://{addr}"));
            }
        }
        self.feishu().set_relay_node_meta(fugue_web::relay_client::RelayNodeMeta {
            name: non_empty(&effective.node_name).unwrap_or_else(fugue_web::relay_client::default_node_name),
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            server_version: SERVER_VERSION.to_string(),
            direct_urls,
            auth_required: self.auth_token().is_some(),
            capabilities: vec!["server".to_string(), "web_terminal".to_string(), "web_shell".to_string()],
        });
    }

    /// Where a phone opens this server's pages (`mobile_pairing` in `server.info`). `mobile_url` is
    /// this Mac's own address (`http://127.0.0.1:…`), right for a browser here and useless in a
    /// QR code; this is the address another device can reach, or why there is none.
    pub fn mobile_pairing(&self) -> Value {
        let local_addr = self.http_listener.try_lock().ok().and_then(|l| l.local_addr);
        let feishu = self.feishu();
        let mut pairing = mobile_pairing_json(
            local_addr,
            fugue_web::relay_client::detect_primary_lan_ip,
            &feishu.relay_state(),
            feishu.relay_public_url().as_deref(),
            self.auth_token().as_deref(),
        );
        // The tray reads server.info without fetching the config or its secrets.
        if self.server_config.read().cli.http_bind.is_some() {
            pairing["lan_locked"] = json!(true);
        }
        pairing
    }

    /// `server.get_config`: the saved configuration, what is in force, and how it is going.
    pub fn server_config_json(&self) -> Value {
        let st = self.server_config.read().clone();
        let effective = st.effective();
        let (local_addr, http_error, preview_addr) = match self.http_listener.try_lock() {
            Ok(l) => (l.local_addr, l.error.clone(), l.preview_addr),
            Err(_) => (None, None, None),
        };
        let feishu = self.feishu();
        json!({
            "config": st.saved,
            "effective": effective,
            "overridden": st.cli.names(),
            "path": PersistedServerConfig::config_path(&self.state_dir).to_string_lossy(),
            "exposed_remotely": effective.exposed_remotely(),
            "http": {
                "listening": local_addr.map(|a| a.to_string()),
                "base_url": self.http_base_url(),
                "error": http_error,
            },
            "preview": {
                "listening": preview_addr.map(|a| a.to_string()),
                "relay": feishu.web_terminal().preview().relay().map(|r| json!({ "port": r.port, "https": r.https })),
            },
            "mobile_url": self.mobile_url(),
            "mobile_pairing": self.mobile_pairing(),
            "relay": {
                "state": feishu.relay_state(),
                "public_url": feishu.relay_public_url(),
                "tunnel_id": feishu.status().relay_tunnel_id,
                "error": feishu.relay_error(),
            },
        })
    }
}

/// Wildcards are listen addresses. A browser on this machine needs a
/// destination of the same address family, with the actual listener port.
pub(crate) fn local_mobile_page(base: &str, token: Option<&str>) -> String {
    if let Some(addr) = base.strip_prefix("http://")
        .and_then(|s| s.trim_end_matches('/').parse::<SocketAddr>().ok())
        .filter(|addr| addr.ip().is_unspecified())
    {
        let host = if addr.is_ipv4() { "127.0.0.1" } else { "[::1]" };
        return mobile_page(&format!("http://{host}:{}", addr.port()), token);
    }
    mobile_page(base, token)
}

fn mobile_page(base: &str, token: Option<&str>) -> String {
    let base = base.trim_end_matches('/');
    match token.filter(|t| !t.is_empty()) {
        Some(tok) => {
            let query = form_urlencoded::Serializer::new(String::new()).append_pair("token", tok).finish();
            format!("{base}/mobile?{query}")
        }
        None => format!("{base}/mobile"),
    }
}

/// The mobile page's address for another device, in order of preference:
/// - `relay`: the relay tunnel, when it is connected (reachable wherever the relay is);
/// - `lan`: the HTTP listener, when it listens beyond loopback (`allow_lan`), at this Mac's
///   primary LAN address;
/// - `none`, with `reason`: `loopback_only` (listening on 127.0.0.1 only, the Mac default),
///   `no_lan_address` (listening on every interface, but no LAN address found) or `no_listener`.
///
/// `relay_state` is always given, so a client can say a configured relay is still connecting.
pub(crate) fn mobile_pairing_json(
    local_addr: Option<SocketAddr>,
    lan_ip: impl FnOnce() -> Option<String>,
    relay_state: &str,
    relay_public_url: Option<&str>,
    token: Option<&str>,
) -> Value {
    let relay = relay_public_url.map(str::trim).filter(|u| !u.is_empty());
    if let (Some(relay), "connected") = (relay, relay_state) {
        return json!({ "url": mobile_page(relay, token), "via": "relay", "reason": null, "relay_state": relay_state });
    }
    let (url, reason) = match local_addr {
        None => (None, "no_listener"),
        Some(addr) if addr.ip().is_loopback() => (None, "loopback_only"),
        Some(addr) if addr.ip().is_unspecified() => match lan_ip() {
            Some(ip) if ip.contains(':') => (Some(format!("http://[{ip}]:{}", addr.port())), ""),
            Some(ip) => (Some(format!("http://{ip}:{}", addr.port())), ""),
            None => (None, "no_lan_address"),
        },
        Some(addr) => (Some(format!("http://{addr}")), ""),
    };
    match url {
        Some(base) => json!({ "url": mobile_page(&base, token), "via": "lan", "reason": null, "relay_state": relay_state }),
        None => json!({ "url": null, "via": "none", "reason": reason, "relay_state": relay_state }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bind_overrides_pin_network_controls_without_changing_saved_defaults() {
        let mut state = ServerConfigState::default();
        state.saved.http_port = 17777;
        state.saved.allow_lan = true;
        for (address, port, lan) in [
            (Some("127.0.0.1:18543"), 18543, false),
            (Some("[::1]:12345"), 12345, false),
            (Some("0.0.0.0:33952"), 33952, true),
            (Some("[::]:0"), 0, true),
            (None, 0, false),
        ] {
            let bind = address.map(|s| s.parse().unwrap());
            state.cli.http_bind = Some(bind);
            assert_eq!(state.http_bind(), bind);
            assert_eq!(state.cli.names(), ["http_bind", "http_port", "allow_lan"]);
            let cfg = state.effective();
            assert_eq!((cfg.http_port, cfg.allow_lan), (port, lan));
        }
        state.cli.http_bind = None;
        assert!(state.cli.names().is_empty());
        assert_eq!(state.http_bind(), Some("0.0.0.0:17777".parse().unwrap()));
    }

    #[tokio::test]
    async fn pinned_listener_reports_the_same_lock_to_settings_and_tray() {
        let dir = temp_dir();
        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides {
            http_bind: Some(Some("127.0.0.1:33952".parse().unwrap())),
            ..Default::default()
        }).unwrap();
        let reply = state.server_config_json();
        assert_eq!(reply["effective"]["http_port"], 33952);
        assert_eq!(reply["effective"]["allow_lan"], false);
        assert_eq!(reply["overridden"], json!(["http_bind", "http_port", "allow_lan"]));
        assert_eq!(reply["mobile_pairing"]["lan_locked"], true);
        assert_eq!(state.mobile_pairing()["lan_locked"], true);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn local_open_uses_a_browser_destination_and_pairing_keeps_the_phone_route() {
        for (base, expected) in [
            ("http://0.0.0.0:33952", "http://127.0.0.1:33952/mobile"),
            ("http://[::]:17777/", "http://[::1]:17777/mobile"),
            ("http://10.0.0.7:9100", "http://10.0.0.7:9100/mobile"),
        ] {
            assert_eq!(local_mobile_page(base, None), expected);
            assert_eq!(local_mobile_page(base, Some("")), expected);
        }
        let token = Some("special+/?#&=%");
        let query = "?token=special%2B%2F%3F%23%26%3D%25";
        assert_eq!(local_mobile_page("http://0.0.0.0:33952", token), format!("http://127.0.0.1:33952/mobile{query}"));
        let pairing = mobile_pairing_json(Some("0.0.0.0:33952".parse().unwrap()),
            || Some("192.168.1.8".into()), "off", None, token);
        assert_eq!(pairing["url"], format!("http://192.168.1.8:33952/mobile{query}"));
    }

    #[test]
    fn mobile_pairing_prefers_a_connected_relay_then_the_lan() {
        let loopback: SocketAddr = "127.0.0.1:60077".parse().unwrap();
        let any: SocketAddr = "0.0.0.0:17777".parse().unwrap();
        let relay = Some("http://192.0.2.22:8765/t/mac-1/");
        let tok = Some("abc");

        // The live case: loopback listener, relay connected -> the relay, never 127.0.0.1.
        let p = mobile_pairing_json(Some(loopback), || panic!("no LAN lookup needed"), "connected", relay, tok);
        assert_eq!(p["via"], "relay");
        assert_eq!(p["url"], "http://192.0.2.22:8765/t/mac-1/mobile?token=abc");

        // Relay not connected yet, loopback only: nothing a phone can open, and why.
        let p = mobile_pairing_json(Some(loopback), || Some("192.168.1.5".into()), "connecting", relay, tok);
        assert_eq!(p["via"], "none");
        assert!(p["url"].is_null());
        assert_eq!(p["reason"], "loopback_only");
        assert_eq!(p["relay_state"], "connecting");

        // LAN access on: this Mac's LAN address, with the listener's port.
        let p = mobile_pairing_json(Some(any), || Some("192.168.1.5".into()), "disconnected", None, tok);
        assert_eq!(p["via"], "lan");
        assert_eq!(p["url"], "http://192.168.1.5:17777/mobile?token=abc");
        let p = mobile_pairing_json(Some(any), || None, "disconnected", None, tok);
        assert_eq!(p["reason"], "no_lan_address");

        // A specific LAN address, no token; no listener at all.
        let fixed: SocketAddr = "10.0.0.7:9000".parse().unwrap();
        let p = mobile_pairing_json(Some(fixed), || None, "disconnected", None, None);
        assert_eq!(p["url"], "http://10.0.0.7:9000/mobile");
        let p = mobile_pairing_json(None, || None, "disconnected", None, tok);
        assert_eq!(p["reason"], "no_listener");
    }

    fn temp_dir() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("fugue-server-config-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn free_port() -> u16 {
        std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
    }

    #[tokio::test]
    async fn a_tunnel_identity_handed_over_is_stored_and_never_returned() {
        let dir = temp_dir();
        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides::default()).unwrap();
        let (id, secret) = ("a1b2c3d4e5f6a7b8c9d0e1f2", "0123456789abcdef0123456789abcdef");
        let reply = state
            .update_server_config(&serde_json::json!({
                "relay_enabled": false, "relay_url": "127.0.0.1:9", "tunnel_id": id, "tunnel_secret": secret,
            }))
            .unwrap();
        assert_eq!(reply["config"]["tunnel_id"], id);
        assert!(!reply.to_string().contains(secret), "no reply carries the secret");
        assert!(!state.server_config_json().to_string().contains(secret));
        let stored = || -> Value { serde_json::from_slice(&std::fs::read(dir.join("relay-tunnel.json")).unwrap()).unwrap() };
        assert_eq!(stored(), serde_json::json!({ "tunnel_id": id, "secret": secret }));
        assert_eq!(PersistedServerConfig::load_if_exists(&dir).unwrap().tunnel_id, id);

        // A secret without its ID, an ID the relay would not take, a secret too short: refused,
        // and the stored identity stays.
        for bad in [
            serde_json::json!({ "tunnel_secret": secret }),
            serde_json::json!({ "tunnel_id": "short", "tunnel_secret": secret }),
            serde_json::json!({ "tunnel_id": "has spaces in it 123", "tunnel_secret": secret }),
            serde_json::json!({ "tunnel_id": id, "tunnel_secret": "tooshort" }),
        ] {
            assert!(state.update_server_config(&bad).is_err(), "{bad}");
        }
        assert_eq!(stored(), serde_json::json!({ "tunnel_id": id, "secret": secret }));

        // Another ID alone (Settings) keeps the secret, as before.
        state.update_server_config(&serde_json::json!({ "tunnel_id": "another-tunnel-id" })).unwrap();
        assert_eq!(PersistedServerConfig::load_if_exists(&dir).unwrap().tunnel_id, "another-tunnel-id");
    }

    #[tokio::test]
    async fn rejected_settings_do_not_leak_into_the_next_edit() {
        let dir = temp_dir();
        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides {
            http_bind: Some(None),
            ..Default::default()
        }).unwrap();
        let before = state.server_config();
        let invalid = json!({
            "http_port": 32109, "allow_lan": true, "relay_enabled": true,
            "tunnel_secret": "no-tunnel-id"
        });
        assert!(state.update_server_config(&invalid).is_err());
        assert!(state.server_config() == before);
        assert!(PersistedServerConfig::load_if_exists(&dir).unwrap() == before);
        state.update_server_config(&json!({"node_name": "second edit"})).unwrap();
        let expected = PersistedServerConfig { node_name: "second edit".into(), ..before };
        assert!(state.server_config() == expected);
        assert!(PersistedServerConfig::load_if_exists(&dir).unwrap() == expected);
    }

    #[test]
    fn failed_settings_write_does_not_publish_the_new_configuration() {
        let dir = temp_dir();
        // A file in place of the parent directory fails even for an administrator.
        let blocked = dir.join("not-a-directory");
        std::fs::write(&blocked, b"").unwrap();
        let mut state = ServerConfigState::default();
        let old = state.saved.clone();
        let mut next = old.clone();
        next.allow_lan = true;
        assert!(state.commit(next, &blocked).is_err());
        assert!(state.saved == old);
    }

    #[tokio::test]
    async fn one_configuration_applied_at_startup_and_live() {
        let dir = temp_dir();
        // An older version kept the relay in the Feishu settings.
        std::fs::write(
            dir.join("feishu-config.json"),
            r#"{"web_terminal_relay_enabled":true,"web_terminal_relay_host":"127.0.0.1","web_terminal_relay_port":9}"#,
        )
        .unwrap();

        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides::default()).unwrap();
        let saved = PersistedServerConfig::load_if_exists(&dir).expect("server-config.json written");
        assert_eq!(saved.relay_url, "127.0.0.1:9");
        assert!(saved.relay_enabled);
        assert!(!saved.auth_token.is_empty(), "a server always has a token");
        assert_eq!(state.auth_token().as_deref(), Some(saved.auth_token.as_str()));
        let feishu: Value = serde_json::from_slice(&std::fs::read(dir.join("feishu-config.json")).unwrap()).unwrap();
        assert_eq!(feishu["web_terminal_relay_host"], "", "the Feishu settings no longer hold a relay");
        assert_eq!(state.feishu().relay_target().map(|t| t.port), Some(9));

        // No file before: a loopback listener on a free port.
        state.start_http_listener().await.unwrap();
        assert!(state.http_base_url().unwrap().starts_with("http://127.0.0.1:"));

        // Live changes: relay off, another port.
        let port = free_port();
        let reply = state
            .update_server_config(&serde_json::json!({ "relay_enabled": false, "http_port": port }))
            .unwrap();
        assert_eq!(reply["config"]["http_port"], port);
        assert!(state.feishu().relay_target().is_none());
        let wanted = format!("http://127.0.0.1:{port}");
        for _ in 0..100 {
            if state.http_base_url().as_deref() == Some(wanted.as_str()) {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        assert_eq!(state.http_base_url().as_deref(), Some(wanted.as_str()));
        let resp = reqwest::get(format!("{wanted}/healthz")).await.unwrap();
        assert!(resp.status().is_success());

        // The token survives a restart; overrides of a run are not saved.
        let again = ServerState::new(dir.clone(), None);
        again
            .init_server_config(CliOverrides {
                relay: Some(Some("relay.example:8765".to_string())),
                ..CliOverrides::default()
            })
            .unwrap();
        assert_eq!(again.auth_token(), state.auth_token());
        assert_eq!(again.feishu().relay_target().map(|t| t.host), Some("relay.example".to_string()));
        assert!(!PersistedServerConfig::load_if_exists(&dir).unwrap().relay_enabled);
        assert_eq!(again.server_config_json()["overridden"], serde_json::json!(["relay_url"]));

        let _ = std::fs::remove_dir_all(&dir);
    }

    /// `server.set_config {node_name}` renames this server where the relay lists it: saved, in
    /// force, and in the meta the next tunnel registration sends. Blank means the host name.
    /// A `--node-name` given for this run still wins, and is reported as overridden.
    #[tokio::test]
    async fn node_name_is_editable_and_reaches_the_relay_meta() {
        let dir = temp_dir();
        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides::default()).unwrap();

        let reply = state
            .update_server_config(&serde_json::json!({ "node_name": "  build-box  " }))
            .unwrap();
        assert_eq!(reply["config"]["node_name"], "build-box");
        assert_eq!(reply["effective"]["node_name"], "build-box");
        assert_eq!(PersistedServerConfig::load_if_exists(&dir).unwrap().node_name, "build-box");
        assert_eq!(state.feishu().relay_node_meta().name, "build-box");
        assert!(reply["relay"].get("error").is_some(), "get_config reports the relay's last error");

        let reply = state.update_server_config(&serde_json::json!({ "node_name": "" })).unwrap();
        assert_eq!(reply["config"]["node_name"], "");
        assert_eq!(state.feishu().relay_node_meta().name, fugue_web::relay_client::default_node_name());

        let pinned = ServerState::new(dir.clone(), None);
        pinned
            .init_server_config(CliOverrides { node_name: Some("from-cli".into()), ..CliOverrides::default() })
            .unwrap();
        let reply = pinned.update_server_config(&serde_json::json!({ "node_name": "ignored-for-now" })).unwrap();
        assert_eq!(reply["config"]["node_name"], "ignored-for-now");
        assert_eq!(reply["effective"]["node_name"], "from-cli");
        assert_eq!(reply["overridden"], serde_json::json!(["node_name"]));
        assert_eq!(pinned.feishu().relay_node_meta().name, "from-cli");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The default layout: settings in the persistent directory, what only lives as long as the
    /// server in the runtime directory. A server that comes back after a reboot (an emptied
    /// runtime directory) keeps its token and relay identity.
    #[tokio::test]
    async fn settings_go_to_the_persistent_directory_and_survive_a_cleared_runtime_directory() {
        let root = temp_dir();
        let runtime = root.join("tmp-fugue");
        let persistent = root.join("Application Support/Fugue/server");
        let layout = crate::state_dirs::StateLayout {
            runtime_dir: runtime.clone(),
            persistent_dir: persistent.clone(),
            legacy_dir: Some(runtime.clone()),
        };
        layout.prepare().unwrap();
        let state = ServerState::with_layout(&layout, None);
        state.init_server_config(CliOverrides::default()).unwrap();
        state.start_http_listener().await.unwrap();
        assert!(persistent.join("server-config.json").exists());
        assert!(persistent.join("server.token").exists());
        assert!(runtime.join("server.http").exists(), "server.http is runtime state");
        assert!(!persistent.join("server.http").exists());
        assert!(!runtime.join("server-config.json").exists());
        let info = state.info_json();
        assert_eq!(info["state_dir"], persistent.to_string_lossy().as_ref());
        assert_eq!(info["runtime_dir"], runtime.to_string_lossy().as_ref());
        assert_eq!(
            state.server_config_json()["path"],
            persistent.join("server-config.json").to_string_lossy().as_ref()
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for name in ["server-config.json", "server.token"] {
                let mode = std::fs::metadata(persistent.join(name)).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "{name}");
            }
        }
        let token = state.auth_token();

        // Reboot: the runtime directory is gone.
        std::fs::remove_dir_all(&runtime).unwrap();
        layout.prepare().unwrap();
        let after = ServerState::with_layout(&layout, None);
        after.init_server_config(CliOverrides::default()).unwrap();
        assert_eq!(after.auth_token(), token);
        let _ = std::fs::remove_dir_all(&root);
    }
}
