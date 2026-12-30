use crate::config::{RemoteHostKind, RemoteHostRecord};
use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use fugue_protocol::{
    terminals_survive_restart, BlockSnapshot, Frame, FrameKind, RpcRequest, RpcResponse,
    ServerEvent, ServerStateSnapshot, SessionSnapshot,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::net::TcpListener;
#[cfg(unix)]
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, oneshot};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::HeaderValue;
use tokio_tungstenite::tungstenite::Message;
use url::Url;
use uuid::Uuid;

/// Dedicated global Tokio runtime shared by all Fugue server/remote connections.
pub fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("fugue-gpui-net")
            .build()
            .expect("failed to build Tokio runtime")
    })
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedRemoteAddress {
    pub kind: RemoteHostKind,
    pub normalized_address: String,
    pub display_host: String,
    pub ssh_target: Option<String>,
    pub ssh_port: Option<u16>,
    pub ws_url: Option<String>,
    pub extracted_token: Option<String>,
}

impl ParsedRemoteAddress {
    /// Mirrors macOS `ParsedRemoteHostAddress.parse`:
    /// - `ssh://user@host[:port]` or shorthand `user@host`
    /// - bare host:port (HTTP)
    /// - `http(s)://host[:port]` / `ws(s)://host[:port]`
    /// - `http://192.0.2.22:17777/mobile?token=...` (auto-extracts token & normalizes)
    pub fn parse(raw: &str) -> Result<Self> {
        Self::parse_input(raw).map_err(anyhow::Error::msg)
    }

    // UI errors are localization keys, never a URL or a parser diagnostic
    // containing part of a pairing link.
    pub(crate) fn parse_input(raw: &str) -> std::result::Result<Self, &'static str> {
        const WEB: &str = "Enter a valid HTTP or HTTPS address, such as http://10.0.0.5:17777.";
        const SSH: &str = "Enter a valid SSH address, such as ssh://user@host.";
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Err("Enter an HTTP, HTTPS, or SSH host address.");
        }
        if trimmed.chars().any(|c| c.is_whitespace()) {
            return Err("Host address cannot contain spaces.");
        }
        let lower = trimmed.to_ascii_lowercase();
        // RemoteHostAddress.swift and the server treat a bare host and
        // port as HTTP. An incomplete hostname is not an SSH login.
        if !trimmed.contains("://") && !trimmed.contains('@') {
            const HINT: &str = "Enter host:port, an HTTP or HTTPS URL, or an ssh:// login.";
            let (host, port) = trimmed.rsplit_once(':').ok_or(HINT)?;
            if host.is_empty()
                || host.starts_with('-')
                || host.contains(['/', '\\', '?', '#'])
                || !port.bytes().all(|b| b.is_ascii_digit())
                || !port.parse::<u16>().is_ok_and(|p| p > 0)
            {
                return Err(HINT);
            }
            return Self::parse_input(&format!("http://{trimmed}"));
        }
        if lower.starts_with("http://")
            || lower.starts_with("https://")
            || lower.starts_with("ws://")
            || lower.starts_with("wss://")
        {
            let parsed = Url::parse(trimmed).map_err(|_| WEB)?;
            if !parsed.username().is_empty() || parsed.password().is_some() || parsed.port() == Some(0) {
                return Err(WEB);
            }
            let host = parsed
                .host_str()
                .filter(|h| !h.is_empty())
                .ok_or("Missing host name in URL.")?
                .to_string();
            let is_secure = lower.starts_with("https://") || lower.starts_with("wss://");
            let extracted_token = parsed
                .query_pairs()
                .find(|(k, _)| k == "token")
                .map(|(_, v)| v.to_string());
            let port_suffix = parsed.port().map(|p| format!(":{p}")).unwrap_or_default();
            let norm_scheme = if is_secure { "https" } else { "http" };
            let ws_scheme = if is_secure { "wss" } else { "ws" };
            // A mobile link may have a reverse proxy prefix before its relay tunnel.
            // Never send a tunnel's credentials to the root when the id is malformed.
            let parts: Vec<_> = parsed.path().split('/').filter(|p| !p.is_empty()).collect();
            let mut display_host = format!("{host}{port_suffix}");
            let prefix = if let Some(i) = parts.iter().position(|p| *p == "t") {
                let id = parts.get(i + 1).copied().unwrap_or_default();
                if !(8..=64).contains(&id.len())
                    || !id
                        .bytes()
                        .all(|v| v.is_ascii_alphanumeric() || v == b'-' || v == b'_')
                {
                    return Err("Invalid relay tunnel identifier.");
                }
                display_host = id.to_owned();
                format!("/{}", parts[..=i + 1].join("/"))
            } else {
                String::new()
            };
            let normalized = format!("{norm_scheme}://{host}{port_suffix}{prefix}");
            let ws_url = format!("{ws_scheme}://{host}{port_suffix}{prefix}/v1/ws");
            return Ok(Self {
                kind: if is_secure {
                    RemoteHostKind::Https
                } else {
                    RemoteHostKind::Http
                },
                normalized_address: normalized,
                display_host,
                ssh_target: None,
                ssh_port: None,
                ws_url: Some(ws_url),
                extracted_token,
            });
        }

        // SSH address: explicit `ssh://user@host[:port]` or shorthand `user@host`
        if trimmed.contains("://") && !lower.starts_with("ssh://") {
            return Err("Enter an HTTP, HTTPS, or SSH host address.");
        }
        let ssh_str = if lower.starts_with("ssh://") {
            trimmed.to_string()
        } else {
            format!("ssh://{trimmed}")
        };
        let parsed = Url::parse(&ssh_str).map_err(|_| SSH)?;
        let host = parsed
            .host_str()
            .filter(|h| !h.is_empty())
            .ok_or(SSH)?
            .to_string();
        let target = if !parsed.username().is_empty() {
            format!("{}@{}", parsed.username(), host)
        } else {
            host.clone()
        };
        if target.starts_with('-')
            || host.starts_with('-')
            || parsed.port() == Some(0)
            || parsed.password().is_some()
            || parsed.query().is_some()
            || parsed.fragment().is_some()
            || !matches!(parsed.path(), "" | "/")
        {
            return Err(SSH);
        }
        let port = parsed.port();
        let normalized = match port {
            Some(p) => format!("ssh://{target}:{p}"),
            None => format!("ssh://{target}"),
        };
        Ok(Self {
            kind: RemoteHostKind::Ssh,
            normalized_address: normalized,
            display_host: host,
            ssh_target: Some(target),
            ssh_port: port,
            ws_url: None,
            extracted_token: None,
        })
    }
}

#[test]
fn remote_address_distinguishes_a_bare_web_port_from_an_ssh_login() {
    for raw in ["studio:17777", "192.0.2.30:33952", "[::1]:17777", "PC:80"] {
        let parsed = ParsedRemoteAddress::parse(raw).unwrap();
        assert_eq!(parsed, ParsedRemoteAddress::parse(&format!("http://{raw}")).unwrap());
        assert_eq!(parsed.kind, RemoteHostKind::Http);
        assert_eq!(parsed.ssh_target, None);
        assert!(parsed.ws_url.as_deref().unwrap().ends_with("/v1/ws"));
        assert_eq!(ParsedRemoteAddress::parse(&parsed.normalized_address).unwrap(), parsed);
    }
    for raw in ["host", "host:", "host:0", "host:65536", ":17777", "bad/path:22",
                "bad?x:22", "http://host:0", "https://user@host", "ssh://host:0"] {
        assert!(ParsedRemoteAddress::parse(raw).is_err(), "{raw}");
    }
    for raw in ["me@studio:2222", "ssh://me@studio:2222", "ssh://studio:2222"] {
        let parsed = ParsedRemoteAddress::parse(raw).unwrap();
        assert_eq!(parsed.kind, RemoteHostKind::Ssh);
        assert_eq!(parsed.ssh_port, Some(2222));
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct ServerInfoSummary {
    pub remote_registry: bool,
    pub feishu_routes: bool,
    pub version: String,
    pub server_pid: u32,
    pub executable: String,
    pub executable_sha256: String,
    pub started_at_ms: i64,
    pub runtime_dir: String,
    pub session_count: usize,
    pub block_count: usize,
    pub http_base_url: String,
    pub mobile_url: String,
    pub server_socket: String,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) enum StopNotice {
    #[default]
    Silent,
    Stop,
    Handoff,
}

#[derive(Debug, Clone)]
pub enum ClientNotification {
    Event(ServerEvent),
    Disconnected(String),
}

pub(crate) mod home_dirs;
mod problem;
pub(crate) use problem::connection_problem;
mod pty;
mod relays;
mod quota;
pub(crate) use pty::{Reports, Update as PtyUpdate};

/// Independent windows sharing one server need their own notification queues.
/// PTY data stays on the original per-stream handler and is never duplicated.
#[derive(Default)]
struct Notifications {
    relay_enabled: AtomicBool,
    submit_prompt: AtomicBool,
    side_questions: AtomicBool,
    side_chats: AtomicBool,
    agent_meta: AtomicBool,
    command_revision: AtomicU64,
    quota: quota::Accounts,
    relay_prepare: AtomicBool,
    relays: Mutex<HashMap<String, relays::History>>,
    listeners: Mutex<Vec<mpsc::UnboundedSender<ClientNotification>>>,
    stop: Mutex<StopNotice>,
}

impl Notifications {
    fn subscribe(&self) -> mpsc::UnboundedReceiver<ClientNotification> {
        let (tx, rx) = mpsc::unbounded_channel();
        let mut listeners = self.listeners.lock().unwrap();
        listeners.retain(|s| !s.is_closed());
        listeners.push(tx);
        rx
    }

    fn publish(&self, event: ClientNotification) {
        if let ClientNotification::Event(event) = &event {
            if event.event == "settings.changed" && event.payload["area"] == "agent_commands" {
                self.command_revision.fetch_add(1, Ordering::Release);
            }
            if event.event == fugue_protocol::AGENT_QUOTA_CHANGED_EVENT {
                self.quota.push(&event.payload);
            }
            if let Some(id) = event.session_id.as_ref() {
                if event.event == "relay.noted" {
                    if let Some(history) = self.relays.lock().unwrap().get_mut(id) {
                        history.add(&event.payload);
                    }
                } else if event.event == "session.closed" {
                    self.relays.lock().unwrap().remove(id);
                }
            }
        }
        // Capture the reason on the reader thread. The workspace may observe
        // EOF before its event queue runs, even if it never had a subscriber.
        if let ClientNotification::Event(ev) = &event {
            if ev.event == "server.stopping" {
                let mut stop = self.stop.lock().unwrap();
                // A late handoff event cannot undo an explicit disconnect.
                *stop = if *stop != StopNotice::Stop && ev.payload["keep_terminals"] == true {
                    StopNotice::Handoff
                } else {
                    StopNotice::Stop
                };
            }
        }
        let mut listeners = self.listeners.lock().unwrap();
        listeners.retain(|s| s.send(event.clone()).is_ok());
        if matches!(event, ClientNotification::Disconnected(_)) {
            listeners.clear();
        }
    }
}

/// Multi-transport client speaking Fugue's 12-byte binary frame protocol over:
/// - Local Windows Named Pipe (`\\.\pipe\fugue-{user}-server`) / Unix UDS
/// - Remote WebSocket (`ws://` / `wss://` with Bearer token)
/// - Remote SSH tunnel (`ssh://user@host`, forwarding remote `fugue-server` HTTP/WS port locally)
pub struct FugueClient {
    pub host_id: Option<Uuid>,
    pub host_name: Option<String>,
    pub(crate) homes: home_dirs::HomeDirs,
    notifications: Arc<Notifications>,
    tx: mpsc::UnboundedSender<Frame>,
    pending: Arc<Mutex<HashMap<String, oneshot::Sender<RpcResponse>>>>,
    pty_handlers: pty::Handlers,
    next_rpc_id: AtomicU64,
    next_stream_id: AtomicU32,
    connected: Arc<AtomicBool>,
    pinging: AtomicBool,
    focus_order: AtomicBool,
    transcript: AtomicBool,
    host_folders: AtomicBool,
    vt_images: AtomicBool,
    settings_features: tokio::sync::OnceCell<Vec<String>>,
    last_info_survives: AtomicBool,
    stop_io: tokio::sync::watch::Sender<()>,
    ssh_tunnel: Mutex<Option<Child>>,
}

impl FugueClient {
    /// Try connecting to a local `fugue-server` instance (Named Pipe on Windows, UDS on Unix).
    pub fn connect_local() -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        #[cfg(target_os = "windows")]
        {
            runtime().block_on(Self::connect_windows_pipe(&local_endpoint()))
        }
        #[cfg(unix)]
        {
            let sock = default_unix_socket_path();
            runtime().block_on(Self::connect_unix_socket(sock))
        }
    }

    /// Connect to a remote `RemoteHostRecord` via WebSocket or SSH tunnel.
    pub fn connect_remote(
        host: &RemoteHostRecord,
    ) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        let parsed = ParsedRemoteAddress::parse(&host.address)?;
        let host_id = Some(host.id);
        let host_name = Some(host.display_name());
        match parsed.kind {
            RemoteHostKind::Http | RemoteHostKind::Https => {
                let ws_url = parsed
                    .ws_url
                    .ok_or_else(|| anyhow!("Invalid WebSocket URL"))?;
                let token = host
                    .token
                    .clone()
                    .filter(|t| !t.trim().is_empty())
                    .or(parsed.extracted_token);
                runtime().block_on(Self::connect_websocket(
                    ws_url, token, host_id, host_name, None,
                ))
            }
            RemoteHostKind::Ssh => {
                let target = parsed
                    .ssh_target
                    .ok_or_else(|| anyhow!("Invalid SSH target"))?;
                Self::connect_ssh(&target, parsed.ssh_port, host_id, host_name)
            }
        }
    }

    /// SSH tunnel flow (works identically on Windows OpenSSH & macOS OpenSSH):
    /// 1. Probe remote `fugue-server` HTTP port & token via `ssh -o BatchMode=yes` (auto-starting
    ///    `~/.local/bin/fugue-server` if installed on the remote host).
    /// 2. Open a managed local TCP forward `ssh -N -L 127.0.0.1:<local_port>:127.0.0.1:<remote_port>`.
    /// 3. Connect our WebSocket binary frame client through the encrypted SSH tunnel!
    fn connect_ssh(
        target: &str,
        port: Option<u16>,
        host_id: Option<Uuid>,
        host_name: Option<String>,
    ) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        let probe_script = r#"
STATE="${XDG_STATE_HOME:-$HOME/.local/state}/fugue"
if [ ! -f "$STATE/server.http" ] && [ -x "$HOME/.local/bin/fugue-server" ]; then
  nohup "$HOME/.local/bin/fugue-server" --state-dir "$STATE" --http-bind 127.0.0.1:17777 >/dev/null 2>&1 &
  sleep 1
fi
HTTP="$(cat "$STATE/server.http" 2>/dev/null || true)"
TOKEN="$(cat "$STATE/server.token" 2>/dev/null || true)"
printf "HTTP=%s\nTOKEN=%s\n" "$HTTP" "$TOKEN"
"#;
        let mut probe = Command::new("ssh");
        probe.args([
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=10",
            "-o",
            "StrictHostKeyChecking=accept-new",
        ]);
        if let Some(p) = port {
            probe.args(["-p", &p.to_string()]);
        }
        probe.arg(target).arg(probe_script);
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            probe.creation_flags(CREATE_NO_WINDOW);
        }
        let out = probe
            .output()
            .context("Failed to run `ssh`. Ensure OpenSSH client is installed.")?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            bail!(
                "SSH connection to {target} failed: {}",
                if err.is_empty() {
                    "check SSH keys or host reachability".to_string()
                } else {
                    err
                }
            );
        }
        let stdout = String::from_utf8_lossy(&out.stdout);
        let mut remote_http = String::new();
        let mut remote_token = String::new();
        for line in stdout.lines() {
            if let Some(v) = line.strip_prefix("HTTP=") {
                remote_http = v.trim().to_string();
            } else if let Some(v) = line.strip_prefix("TOKEN=") {
                remote_token = v.trim().to_string();
            }
        }
        let remote_port = remote_http
            .rsplit(':')
            .next()
            .and_then(|p| p.trim_end_matches('/').parse::<u16>().ok())
            .unwrap_or(17777);

        let local_port = {
            let listener = TcpListener::bind("127.0.0.1:0")?;
            listener.local_addr()?.port()
        };

        let mut tunnel = Command::new("ssh");
        tunnel.args([
            "-N",
            "-o",
            "BatchMode=yes",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "ServerAliveInterval=15",
            "-o",
            "ServerAliveCountMax=3",
            "-L",
            &format!("127.0.0.1:{local_port}:127.0.0.1:{remote_port}"),
        ]);
        if let Some(p) = port {
            tunnel.args(["-p", &p.to_string()]);
        }
        tunnel
            .arg(target)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            tunnel.creation_flags(CREATE_NO_WINDOW);
        }
        let mut child = tunnel.spawn().context("Failed to spawn SSH tunnel")?;

        // Wait up to 6s for the local tunnel port to start accepting connections.
        let deadline = std::time::Instant::now() + Duration::from_secs(6);
        let mut ready = false;
        while std::time::Instant::now() < deadline {
            if let Ok(Some(status)) = child.try_wait() {
                bail!("SSH tunnel exited early ({status}). Is fugue-server running on {target}?");
            }
            if std::net::TcpStream::connect(("127.0.0.1", local_port)).is_ok() {
                ready = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(80));
        }
        if !ready {
            let _ = child.kill();
            bail!("Timed out waiting for SSH tunnel to {target}:{remote_port}.");
        }

        let ws_url = format!("ws://127.0.0.1:{local_port}/v1/ws");
        let token = if remote_token.is_empty() {
            None
        } else {
            Some(remote_token)
        };
        let res = runtime().block_on(Self::connect_websocket(
            ws_url,
            token,
            host_id,
            host_name,
            Some(child),
        ));
        res
    }

    #[cfg(target_os = "windows")]
    pub(crate) async fn connect_windows_pipe(
        pipe_name: &str,
    ) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        use tokio::net::windows::named_pipe::ClientOptions;
        use windows_sys::Win32::Foundation::ERROR_PIPE_BUSY;
        // A new listener is created after each accept. Two windows connecting in
        // the same tick can briefly see an existing pipe with no free instance.
        let mut delay = 8;
        let deadline = tokio::time::Instant::now() + Duration::from_millis(600);
        let pipe = loop {
            match ClientOptions::new().open(pipe_name) {
                Ok(pipe) => break pipe,
                Err(err)
                    if err.raw_os_error() == Some(ERROR_PIPE_BUSY as i32)
                        && tokio::time::Instant::now() < deadline =>
                {
                    tokio::time::sleep(Duration::from_millis(delay)).await;
                    delay = (delay * 2).min(64);
                }
                Err(err) => {
                    return Err(err)
                        .with_context(|| format!("Failed to open Fugue server pipe {pipe_name}"))
                }
            }
        };
        Ok(Self::from_async_stream(pipe, None, None))
    }

    #[cfg(unix)]
    async fn connect_unix_socket(
        path: PathBuf,
    ) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        let stream = tokio::net::UnixStream::connect(&path)
            .await
            .with_context(|| format!("Failed to connect to {}", path.display()))?;
        Ok(Self::from_async_stream(stream, None, None))
    }

    pub(crate) fn from_async_stream<S>(
        stream: S,
        host_id: Option<Uuid>,
        host_name: Option<String>,
    ) -> (Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)
    where
        S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
    {
        let (mut reader, mut writer) = tokio::io::split(stream);
        let (tx, mut rx) = mpsc::unbounded_channel::<Frame>();
        let notif_tx = Arc::new(Notifications::default());
        let notif_rx = notif_tx.subscribe();
        let pending: Arc<Mutex<HashMap<String, oneshot::Sender<RpcResponse>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let pty_handlers: pty::Handlers = Arc::new(Mutex::new(HashMap::new()));
        let connected = Arc::new(AtomicBool::new(true));

        // A split stream stays open until both halves are dropped. Wake the
        // peer task even if it is waiting on a silent pipe or a blocked write.
        let (stop_io, mut read_stop) = tokio::sync::watch::channel(());
        let mut write_stop = read_stop.clone();
        let writer_done = stop_io.clone();
        let client = Arc::new(Self {
            host_id,
            host_name,
            homes: if host_id.is_some() { Default::default() } else { home_dirs::HomeDirs::local() },
            tx,
            notifications: notif_tx.clone(),
            pending: pending.clone(),
            pty_handlers: pty_handlers.clone(),
            next_rpc_id: AtomicU64::new(1),
            next_stream_id: AtomicU32::new(1),
            connected: connected.clone(),
            pinging: AtomicBool::new(false),
            focus_order: AtomicBool::new(false),
            transcript: AtomicBool::new(false),
            host_folders: AtomicBool::new(false),
            vt_images: AtomicBool::new(false),
            settings_features: Default::default(),
            last_info_survives: AtomicBool::new(false),
            stop_io: stop_io.clone(),
            ssh_tunnel: Mutex::new(None),
        });

        // Writer task
        runtime().spawn(async move {
            let send = async {
                while let Some(frame) = rx.recv().await {
                    if frame.write_to(&mut writer).await.is_err() {
                        break;
                    }
                }
            };
            tokio::select! {
                _ = write_stop.changed() => {},
                _ = send => { let _ = writer_done.send(()); },
            }
        });

        // Reader task
        let pending_r = pending;
        let pty_r = pty_handlers;
        let connected_r = connected;
        runtime().spawn(async move {
            let receive = async {
                loop {
                    match Frame::read_from(&mut reader).await {
                        Ok(Some(frame)) => {
                            Self::dispatch_incoming(frame, &pending_r, &pty_r, &notif_tx);
                        }
                        Ok(None) => break "Connection closed by server".to_string(),
                        Err(err) => break format!("Connection error: {err}"),
                    }
                }
            };
            let reason = tokio::select! {
                _ = read_stop.changed() => "Connection closed".to_string(),
                reason = receive => reason,
            };
            connected_r.store(false, Ordering::SeqCst);
            let _ = stop_io.send(());
            pending_r.lock().unwrap().clear();
            pty::detach_all(&pty_r);
            notif_tx.publish(ClientNotification::Disconnected(reason));
        });

        (client, notif_rx)
    }

    async fn connect_websocket(
        ws_url: String,
        token: Option<String>,
        host_id: Option<Uuid>,
        host_name: Option<String>,
        ssh_child: Option<Child>,
    ) -> Result<(Arc<Self>, mpsc::UnboundedReceiver<ClientNotification>)> {
        let mut req = ws_url
            .clone()
            .into_client_request()
            .context("Invalid WebSocket request URL")?;
        if let Some(tok) = token.filter(|t| !t.trim().is_empty()) {
            let hv = HeaderValue::from_str(&format!("Bearer {}", tok.trim()))
                .context("Invalid Bearer token header")?;
            req.headers_mut().insert("Authorization", hv);
        }

        let connect_fut = tokio_tungstenite::connect_async(req);
        let (ws_stream, _) = tokio::time::timeout(Duration::from_secs(8), connect_fut)
            .await
            .context("WebSocket connection timed out")?
            .context("WebSocket connection failed")?;

        let (mut ws_sink, mut ws_reader) = ws_stream.split();
        let (tx, mut rx) = mpsc::unbounded_channel::<Frame>();
        let notif_tx = Arc::new(Notifications::default());
        let notif_rx = notif_tx.subscribe();
        let pending: Arc<Mutex<HashMap<String, oneshot::Sender<RpcResponse>>>> =
            Arc::new(Mutex::new(HashMap::new()));
        let pty_handlers: pty::Handlers = Arc::new(Mutex::new(HashMap::new()));
        let connected = Arc::new(AtomicBool::new(true));

        // A split stream stays open until both halves are dropped. Wake the
        // peer task even if it is waiting on a silent pipe or a blocked write.
        let (stop_io, mut read_stop) = tokio::sync::watch::channel(());
        let mut write_stop = read_stop.clone();
        let writer_done = stop_io.clone();
        let client = Arc::new(Self {
            host_id,
            host_name,
            homes: if host_id.is_some() { Default::default() } else { home_dirs::HomeDirs::local() },
            tx,
            notifications: notif_tx.clone(),
            pending: pending.clone(),
            pty_handlers: pty_handlers.clone(),
            next_rpc_id: AtomicU64::new(1),
            next_stream_id: AtomicU32::new(1),
            connected: connected.clone(),
            pinging: AtomicBool::new(false),
            focus_order: AtomicBool::new(false),
            transcript: AtomicBool::new(false),
            host_folders: AtomicBool::new(false),
            vt_images: AtomicBool::new(false),
            settings_features: Default::default(),
            last_info_survives: AtomicBool::new(false),
            stop_io: stop_io.clone(),
            ssh_tunnel: Mutex::new(ssh_child),
        });

        // Writer task
        runtime().spawn(async move {
            let send = async {
                while let Some(frame) = rx.recv().await {
                    if let Ok(encoded) = frame.encode() {
                        if ws_sink.send(Message::Binary(encoded)).await.is_err() {
                            break;
                        }
                    }
                }
            };
            tokio::select! {
                _ = write_stop.changed() => {},
                _ = send => { let _ = writer_done.send(()); },
            }
            let _ = tokio::time::timeout(Duration::from_millis(500), ws_sink.close()).await;
        });

        // Reader task
        let pending_r = pending;
        let pty_r = pty_handlers;
        let connected_r = connected;
        runtime().spawn(async move {
            let receive = async {
                loop {
                    match ws_reader.next().await {
                        Some(Ok(Message::Binary(data))) => match Frame::decode(&data) {
                            Ok(frame) => {
                                Self::dispatch_incoming(frame, &pending_r, &pty_r, &notif_tx);
                            }
                            Err(err) => break format!("Malformed frame: {err}"),
                        },
                        Some(Ok(Message::Close(_))) | None => {
                            break "Connection closed by remote server".to_string();
                        }
                        Some(Ok(_)) => continue,
                        Some(Err(err)) => break format!("WebSocket read error: {err}"),
                    }
                }
            };
            let reason = tokio::select! {
                _ = read_stop.changed() => "Connection closed".to_string(),
                reason = receive => reason,
            };
            connected_r.store(false, Ordering::SeqCst);
            let _ = stop_io.send(());
            pending_r.lock().unwrap().clear();
            pty::detach_all(&pty_r);
            notif_tx.publish(ClientNotification::Disconnected(reason));
        });

        // Verify auth & protocol handshake immediately via async `server.info` (avoid nested block_on!)
        let info = client.call_rpc_async("server.info", json!({})).await?;
        client.homes.record(&info);
        Ok((client, notif_rx))
    }

    fn dispatch_incoming(
        frame: Frame,
        pending: &Arc<Mutex<HashMap<String, oneshot::Sender<RpcResponse>>>>,
        pty_handlers: &pty::Handlers,
        notif_tx: &Notifications,
    ) {
        match frame.kind {
            FrameKind::RpcResponse => {
                if let Ok(resp) = serde_json::from_slice::<RpcResponse>(&frame.payload) {
                    if let Some(waiter) = pending.lock().unwrap().remove(&resp.id) {
                        let _ = waiter.send(resp);
                    }
                }
            }
            FrameKind::SnapshotBegin
            | FrameKind::SnapshotChunk
            | FrameKind::SnapshotReady
            | FrameKind::BlockMeta
            | FrameKind::PtyOutput => {
                let sub = pty_handlers.lock().unwrap().get(&frame.stream_id).cloned();
                if let Some(sub) = sub {
                    sub.receive(frame);
                }
            }
            FrameKind::Event => {
                if let Ok(ev) = serde_json::from_slice::<ServerEvent>(&frame.payload) {
                    notif_tx.publish(ClientNotification::Event(ev));
                }
            }
            _ => {}
        }
    }

    pub(crate) fn subscribe_events(&self) -> mpsc::UnboundedReceiver<ClientNotification> {
        self.notifications.subscribe()
    }

    pub fn is_connected(&self) -> bool {
        self.connected.load(Ordering::SeqCst)
    }

    pub async fn ping(&self) -> bool {
        if self.pinging.swap(true, Ordering::SeqCst) {
            return true;
        }
        let ok = self.call_rpc_async("server.ping", json!({})).await.is_ok();
        self.pinging.store(false, Ordering::SeqCst);
        ok
    }
    pub async fn call_rpc_async(&self, method: &str, params: Value) -> Result<Value> {
        let registered = method == "agent.launch" && params["command_id"].is_string();
        let auth = method == "feishu.cli" && params["subcommand"] == "auth";
        let follow_up = method == "block.side_question" && params["op"] == "ask";
        let (id, rx) = self.send_request(method, params)?;
        if method == "block.side_question" {
            return self.response_with_timeout(method, id, rx, if follow_up { 40 } else { 15 }).await;
        }
        if registered {
            return self.response_with_timeout(method, id, rx, 90).await;
        }
        if auth {
            return self.response_with_timeout(method, id, rx, 60).await;
        }
        self.response(method, id, rx).await
    }

    /// Keep session edits in UI order, but never wait for a remote host on
    /// the thread that also handles terminal keystrokes and repaint.
    pub(crate) fn queue_session_edit(
        self: &Arc<Self>,
        method: &'static str,
        params: Value,
        on_error: impl FnOnce(String) + Send + 'static,
    ) {
        debug_assert!(matches!(method, "window.note_focus" | "session.set_label" | "session.reorder" | "window.rename" | "window.close" | "block.rename" | "block.close" | "block.zoom" | "session.destroy"));
        let request = self.send_request(method, params);
        let client = self.clone();
        runtime().spawn(async move {
            let result = match request {
                Ok((id, rx)) => client.response(method, id, rx).await,
                Err(e) => Err(e),
            };
            if let Err(e) = result {
                on_error(e.to_string());
            }
        });
    }

    // Enqueue on the calling thread so a later split or close cannot overtake
    // a float/dock change. Only waiting for the reply uses the async runtime.
    pub fn queue_layout(self: &Arc<Self>, params: Value) {
        let client = self.clone();
        let method = "window.set_floating";
        let request = self.send_request(method, params);
        runtime().spawn(async move {
            let result = match request {
                Ok((id, rx)) => client.response(method, id, rx).await,
                Err(e) => Err(e),
            };
            if let Err(e) = result {
                tracing::warn!("Failed to save floating layout: {e}");
            }
        });
    }

    fn send_request(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(String, oneshot::Receiver<RpcResponse>)> {
        if !self.is_connected() {
            bail!("Not connected to Fugue server");
        }
        let id = self.next_rpc_id.fetch_add(1, Ordering::Relaxed).to_string();
        let req = RpcRequest {
            id: id.clone(),
            method: method.to_string(),
            params,
        };
        let payload = serde_json::to_vec(&req)?;
        let (tx, rx) = oneshot::channel();
        {
            let mut pending = self.pending.lock().unwrap();
            if !self.is_connected() {
                bail!("Server connection closed");
            }
            pending.insert(id.clone(), tx);
        }

        if self
            .tx
            .send(Frame::new(FrameKind::RpcRequest, 0, Bytes::from(payload)))
            .is_err()
        {
            self.pending.lock().unwrap().remove(&id);
            bail!("Server connection closed");
        }

        Ok((id, rx))
    }

    async fn response(
        &self,
        method: &str,
        id: String,
        rx: oneshot::Receiver<RpcResponse>,
    ) -> Result<Value> {
        let timeout = match method {
            "agent.commands.check" => 120,
            "agent.commands.models" => 90,
            "server.permissions" => 5,
            "server.ping" | "server.permissions.request" => 10,
            "feishu.schedule.run" | "feishu.pane.bind" | "feishu.pane.sync" | "feishu.pane.unbind" => 60,
            "feishu.registration.begin"
            | "feishu.registration.poll"
            | "feishu.permissions.audit" => 25,
            "agent.catalog" | "feishu.card_footer.test" => 30,
            "feishu.cli" | "feishu.groups.bind" | "feishu.groups.unbind" | "feishu.groups.create_and_bind" => 20,
            "agent.integrations.status"
            | "agent.integrations.install"
            | "agent.integrations.uninstall"
            | "feishu.schedule.add"
            | "feishu.schedule.update"
            | "relay.prepare"
            | "block.submit_prompt" => 20,
            _ => 8,
        };
        self.response_with_timeout(method, id, rx, timeout).await
    }

    async fn response_with_timeout(
        &self, method: &str, id: String, rx: oneshot::Receiver<RpcResponse>, timeout: u64,
    ) -> Result<Value> {
        let resp = tokio::time::timeout(Duration::from_secs(timeout), rx)
            .await
            .map_err(|elapsed| {
                self.pending.lock().unwrap().remove(&id);
                anyhow::Error::new(elapsed).context(format!("RPC `{method}` timed out"))
            })?
            .map_err(|_| anyhow!("RPC `{method}` canceled"))?;

        if !resp.ok {
            bail!(
                "{}",
                resp.error
                    .unwrap_or_else(|| format!("RPC `{method}` failed"))
            );
        }
        let value = resp.result.unwrap_or(Value::Null);
        if method == "server.info" {
            // Settings and Diagnostics can refresh this after the initial handshake.
            self.last_info_survives.store(terminals_survive_restart(&value), Ordering::Release);
            let supports = |name: &str| value["features"].as_array()
                .is_some_and(|items| items.iter().any(|f| f == name));
            self.host_folders.store(supports("fs.dirs"), Ordering::Release);
            self.notifications.relay_enabled.store(supports("relay.v1"), Ordering::Release);
            self.notifications.relay_prepare.store(supports("relay.prepare"), Ordering::Release);
            self.notifications.submit_prompt.store(supports("block.submit_prompt"), Ordering::Release);
            self.notifications.side_questions.store(supports("side_question.v1"), Ordering::Release);
            self.notifications.side_chats.store(supports("side_chats.v1"), Ordering::Release);
            self.notifications.quota.supported.store(supports(fugue_protocol::AGENT_QUOTA_FEATURE), Ordering::Release);
            self.notifications.agent_meta.store(supports(fugue_protocol::AGENT_META_FEATURE), Ordering::Release);
        }
        Ok(value)
    }

    pub fn call_rpc(&self, method: &str, params: Value) -> Result<Value> {
        runtime().block_on(self.call_rpc_async(method, params))
    }

    // As in ServerSettingsStore, read the advertised version once per connection.
    // Failed handshakes remain retryable on the next settings refresh.
    pub(crate) async fn settings_features(&self) -> Result<&[String]> {
        let features = self.settings_features.get_or_try_init(|| async {
            let version = self.call_rpc_async("server.version", json!({})).await?;
            Ok::<_, anyhow::Error>(version["features"].as_array().into_iter().flatten()
                .filter_map(Value::as_str).map(str::to_owned).collect())
        }).await?;
        Ok(features.as_slice())
    }

    pub(crate) fn supports_relay_prepare(&self) -> bool {
        self.notifications.relay_prepare.load(Ordering::Acquire)
    }

    pub(crate) fn command_revision(&self) -> u64 {
        self.notifications.command_revision.load(Ordering::Acquire)
    }

    pub(crate) fn supports_agent_meta(&self) -> bool {
        self.notifications.agent_meta.load(Ordering::Acquire)
    }

    pub(crate) fn side_question_support(&self) -> (bool, bool) {
        (self.notifications.side_questions.load(Ordering::Acquire),
         self.notifications.side_chats.load(Ordering::Acquire))
    }

    pub(crate) fn supports_submit_prompt(&self) -> bool {
        self.notifications.submit_prompt.load(Ordering::Acquire)
    }

    pub(crate) fn supports_host_folders(&self) -> bool {
        self.host_folders.load(Ordering::Acquire)
    }

    pub(crate) fn supports_focus_order(&self) -> bool {
        self.focus_order.load(Ordering::Relaxed)
    }

    pub(crate) fn supports_transcript(&self) -> bool {
        self.transcript.load(Ordering::Relaxed)
    }

    pub fn fetch_info(&self) -> Result<ServerInfoSummary> {
        let v = self.call_rpc("server.info", json!({}))?;
        self.homes.record(&v);
        let enabled = v["features"].as_array()
            .is_some_and(|items| items.iter().any(|f| f == "focus_order.v1"));
        self.focus_order.store(enabled, Ordering::Relaxed);
        self.vt_images.store(v["features"].as_array().is_some_and(|items| {
            items.iter().any(|f| f == fugue_protocol::vt_images::FEATURE)
        }), Ordering::Relaxed);
        self.transcript.store(v["features"].as_array().is_some_and(|features| {
            features.iter().any(|f| f == "history_search.v1" || f == "deck_transcript.v1")
        }), Ordering::Relaxed);
        let supports = |feature: &str| v["features"].as_array()
            .is_some_and(|items| items.iter().any(|f| f == feature));
        Ok(ServerInfoSummary {
            feishu_routes: supports("feishu_routes.v1"),
            remote_registry: v["features"]
                .as_array()
                .is_some_and(|items| items.iter().any(|f| f == "remote_hosts.v1")),
            version: v["version"].as_str().unwrap_or("0.1.0").to_string(),
            server_pid: v["server_pid"].as_u64().unwrap_or(0) as u32,
            executable: v["executable"].as_str().unwrap_or_default().to_owned(),
            executable_sha256: v["executable_sha256"].as_str().unwrap_or_default().to_owned(),
            started_at_ms: v["started_at_ms"].as_i64().unwrap_or_default(),
            runtime_dir: v["runtime_dir"].as_str().unwrap_or_default().to_owned(),
            session_count: v["session_count"].as_u64().unwrap_or(0) as usize,
            block_count: v["block_count"].as_u64().unwrap_or(0) as usize,
            http_base_url: v["http_base_url"].as_str().unwrap_or("").to_string(),
            mobile_url: v["mobile_url"].as_str().unwrap_or("").to_string(),
            server_socket: v["server_socket"].as_str().unwrap_or("").to_string(),
        })
    }

    pub fn fetch_state(&self) -> Result<ServerStateSnapshot> {
        let v = self.call_rpc("server.state", json!({}))?;
        Ok(serde_json::from_value(v)?)
    }

    pub(crate) fn launch_rpc(&self, method: &str, mut params: Value) -> Result<Value> {
        if let Some(command) = crate::terminal::launch::configured(self.host_id.is_none())? {
            params["command"] = json!(command);
        }
        self.call_rpc(method, params)
    }

    pub fn create_session(
        &self,
        label: Option<&str>,
        cwd: Option<&str>,
        cols: u16,
        rows: u16,
    ) -> Result<SessionSnapshot> {
        let mut params = json!({ "cols": cols, "rows": rows });
        if let Some(l) = label.filter(|s| !s.trim().is_empty()) {
            params["label"] = json!(l);
        }
        if let Some(c) = cwd.filter(|s| !s.trim().is_empty()) {
            params["cwd"] = json!(c);
        }
        let v = self.launch_rpc("session.create", params)?;
        Ok(serde_json::from_value(v)?)
    }

    pub fn destroy_session(&self, session_id: &str) {
        let _ = self.call_rpc("session.destroy", json!({ "session_id": session_id }));
    }

    pub fn new_window(
        &self,
        session_id: &str,
        cwd: Option<&str>,
        cols: u16,
        rows: u16,
    ) -> Result<BlockSnapshot> {
        let mut params = json!({
            "session_id": session_id,
            "cols": cols,
            "rows": rows,
            "focus": true,
        });
        if let Some(c) = cwd.filter(|s| !s.trim().is_empty()) {
            params["cwd"] = json!(c);
            // A folder can disappear between completion and Enter. Never
            // silently open the remote shell in home instead.
            if self.host_id.is_some() && self.supports_host_folders() {
                params["require_cwd"] = json!(true);
            }
        }
        let v = self.launch_rpc("window.new", params)?;
        Ok(serde_json::from_value(v)?)
    }

    pub fn split_block(
        &self,
        block_id: &str,
        direction: &str,
        divider: uuid::Uuid,
    ) -> Result<BlockSnapshot> {
        self.split_block_at(block_id, direction, divider, None)
    }

    pub(crate) fn split_block_at(
        &self,
        block_id: &str,
        direction: &str,
        divider: uuid::Uuid,
        cwd: Option<&str>,
    ) -> Result<BlockSnapshot> {
        let mut params = json!({
            "block_id": block_id,
            "direction": direction,
            "split_id": divider.to_string().to_uppercase(),
            "focus": true,
        });
        if let Some(path) = cwd.filter(|s| !s.is_empty()) {
            params["cwd"] = json!(path);
        }
        let v = self.launch_rpc("block.split", params)?;
        Ok(serde_json::from_value(v)?)
    }

    pub fn close_window(self: &Arc<Self>, window_id: &str) {
        self.queue_session_edit("window.close", json!({ "window_id": window_id }), |error| {
            tracing::warn!("Failed to close server window: {error}");
        });
    }

    pub fn close_block(self: &Arc<Self>, block_id: &str) {
        // Queue on the UI thread directly after unsubscribe. Waiting here
        // would freeze every other terminal for the full RPC timeout.
        self.queue_session_edit("block.close", json!({ "block_id": block_id }), |error| {
            tracing::warn!("Failed to close terminal block: {error}");
        });
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn capture_vt(&self, block_id: &str) -> Result<String> {
        let v = self.call_rpc(
            "block.capture",
            json!({ "block_id": block_id, "format": "vt" }),
        )?;
        Ok(v["output"].as_str().unwrap_or("").to_string())
    }

    pub fn send_pty_input(&self, stream_id: u32, data: &[u8]) -> bool {
        if data.is_empty() || !self.is_connected() {
            return false;
        }
        self.tx
            .send(Frame::new(
                FrameKind::PtyInput,
                stream_id,
                Bytes::copy_from_slice(data),
            ))
            .is_ok()
    }

    pub(crate) fn last_info_survives(&self) -> bool {
        self.last_info_survives.load(Ordering::Acquire)
    }

    pub(crate) fn stop_notice(&self) -> StopNotice {
        *self.notifications.stop.lock().unwrap()
    }

    pub fn disconnect(&self) {
        *self.notifications.stop.lock().unwrap() = StopNotice::Stop;
        self.connected.store(false, Ordering::SeqCst);
        let _ = self.stop_io.send(());
        self.pending.lock().unwrap().clear();
        pty::detach_all(&self.pty_handlers);
        if let Some(mut child) = self.ssh_tunnel.lock().unwrap().take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for FugueClient {
    fn drop(&mut self) {
        self.disconnect();
    }
}

#[cfg(unix)]
fn default_unix_socket_path() -> PathBuf {
    if let Ok(dir) = std::env::var("FUGUE_STATE_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir).join("server.sock");
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(home) = dirs::home_dir() {
            return home
                .join("Library")
                .join("Application Support")
                .join("Fugue")
                .join("server.sock");
        }
    }
    dirs::state_dir()
        .or_else(|| dirs::home_dir().map(|h| h.join(".local").join("state")))
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join("fugue")
        .join("server.sock")
}

pub fn local_endpoint() -> String {
    #[cfg(windows)]
    {
        local_pipe(&std::env::var("USERNAME").unwrap_or_else(|_| "user".into()))
    }
    #[cfg(unix)]
    {
        format!("unix://{}", default_unix_socket_path().display())
    }
}

// Keep the default endpoint in sync with fugue-server::default_ipc_paths.
#[cfg(any(windows, test))]
fn local_pipe(user: &str) -> String {
    let user: String = user
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    format!(r"\\.\pipe\fugue-{user}-server")
}

#[test]
fn windows_pipe_is_scoped_to_the_server_user() {
    assert_eq!(local_pipe("A.b -2"), r"\\.\pipe\fugue-A_b_-2-server");
}

/// Explicit opt-in, read-only probe for a local Windows server.
#[cfg(all(windows, test))]
#[test]
#[ignore = "requires a running local fugue-server"]
fn live_local_server_handshake() -> anyhow::Result<()> {
    let (client, _events) = FugueClient::connect_local()?;
    let info = client.fetch_info()?;
    let state = client.fetch_state()?;
    assert_ne!(info.server_pid, 0);
    println!(
        "Local server {} PID {}, {} sessions",
        info.version,
        info.server_pid,
        state.sessions.len()
    );
    Ok(())
}

#[test]
fn command_revision_is_scoped_to_the_connection_and_area() {
    let local = Notifications::default();
    let other = Notifications::default();
    for area in ["agent_commands", "agent_integrations"] {
        local.publish(ClientNotification::Event(ServerEvent {
            seq: 5, event: "settings.changed".into(), session_id: None,
            window_id: None, block_id: None, payload: json!({"area": area}),
        }));
    }
    assert_eq!(local.command_revision.load(Ordering::Acquire), 1);
    assert_eq!(other.command_revision.load(Ordering::Acquire), 0);
}

#[test]
fn stopping_is_recorded_before_eof_even_without_a_subscriber() {
    for (payload, expected) in [
        (json!({"block_count":1}), StopNotice::Stop),
        (json!({"restart":true,"keep_terminals":false}), StopNotice::Stop),
        (json!({"restart":true,"keep_terminals":true}), StopNotice::Handoff),
    ] {
        let notifications = Notifications::default();
        assert_eq!(*notifications.stop.lock().unwrap(), StopNotice::Silent);
        notifications.publish(ClientNotification::Event(ServerEvent {
            seq: 5,
            event: "server.stopping".to_string(),
            session_id: None,
            window_id: None,
            block_id: None,
            payload,
        }));
        notifications.publish(ClientNotification::Disconnected("EOF".to_string()));
        assert_eq!(*notifications.stop.lock().unwrap(), expected);
    }
}

#[test]
fn a_late_handoff_cannot_override_a_stop() {
    let notifications = Notifications::default();
    *notifications.stop.lock().unwrap() = StopNotice::Stop;
    notifications.publish(ClientNotification::Event(ServerEvent {
        seq: 6,
        event: "server.stopping".to_string(),
        session_id: None,
        window_id: None,
        block_id: None,
        payload: json!({"keep_terminals":true}),
    }));
    assert_eq!(*notifications.stop.lock().unwrap(), StopNotice::Stop);
}

#[test]
fn independent_window_queues_survive_a_closed_receiver() {
    let events = Notifications::default();
    let first = events.subscribe();
    let mut second = events.subscribe();
    let mut third = events.subscribe();
    drop(first);
    events.publish(ClientNotification::Disconnected("finished".to_string()));
    for rx in [&mut second, &mut third] {
        assert!(matches!(rx.try_recv(), Ok(ClientNotification::Disconnected(s)) if s == "finished"));
        assert!(rx.is_closed());
    }
}

#[test]
fn disconnect_releases_both_halves_and_pending_rpc() {
    use tokio::io::AsyncReadExt;
    runtime().block_on(async {
        for explicit in [true, false] {
            let (stream, mut peer) = tokio::io::duplex(4);
            let (client, mut events) = FugueClient::from_async_stream(stream, None, None);
            let (_, pending) = client.send_request("server.info", json!({})).unwrap();
            // Let the writer block with a partial frame and the reader await input.
            peer.read_u8().await.unwrap();
            if explicit {
                client.disconnect();
            }
            let held = explicit.then(|| client.clone());
            drop(client);
            tokio::time::timeout(Duration::from_secs(2), async {
                assert!(pending.await.is_err());
                assert!(matches!(
                    events.recv().await,
                    Some(ClientNotification::Disconnected(_))
                ));
                peer.read_to_end(&mut Vec::new()).await.unwrap();
            })
            .await
            .expect("a silent peer must see EOF even with a retained client");
            drop(held);
        }
    });
}

#[test]
fn peer_eof_cancels_pending_rpc() {
    runtime().block_on(async {
        let (stream, peer) = tokio::io::duplex(1024);
        let (client, _) = FugueClient::from_async_stream(stream, None, None);
        let (_, pending) = client.send_request("server.info", json!({})).unwrap();
        drop(peer);
        assert!(tokio::time::timeout(Duration::from_secs(2), pending)
            .await
            .unwrap()
            .is_err());
        assert!(!client.is_connected());
    });
}

#[cfg(all(windows, test))]
#[test]
fn busy_pipe_waits_for_next_listener() -> anyhow::Result<()> {
    use tokio::net::windows::named_pipe::{ClientOptions, ServerOptions};
    runtime().block_on(async {
        let name = local_pipe(&Uuid::new_v4().to_string());
        let first = ServerOptions::new()
            .first_pipe_instance(true)
            .create(&name)?;
        let _occupied = ClientOptions::new().open(&name)?;
        first.connect().await?;
        let connect = FugueClient::connect_windows_pipe(&name);
        let listener = async {
            tokio::time::sleep(Duration::from_millis(20)).await;
            let next = ServerOptions::new().create(&name)?;
            next.connect().await?;
            Ok::<_, anyhow::Error>(next)
        };
        let ((client, _), _server) = tokio::time::timeout(Duration::from_secs(2), async {
            tokio::try_join!(connect, listener)
        })
        .await??;
        client.disconnect();
        Ok(())
    })
}

#[test]
fn relay_tunnel_round_trip() {
    let a = ParsedRemoteAddress::parse(
        "https://relay.example:9443/edge/t/test_A-123/mobile?token=example",
    )
    .unwrap();
    let b = ParsedRemoteAddress::parse("wss://relay.example:9443/edge/t/test_B-123/v1/ws").unwrap();
    assert_eq!(
        a.normalized_address,
        "https://relay.example:9443/edge/t/test_A-123"
    );
    assert_eq!(a.extracted_token.as_deref(), Some("example"));
    assert_ne!(a.normalized_address, b.normalized_address);
    let saved = ParsedRemoteAddress::parse(&a.normalized_address).unwrap();
    assert_eq!(
        saved.ws_url.as_deref(),
        Some("wss://relay.example:9443/edge/t/test_A-123/v1/ws")
    );
    assert!(saved.extracted_token.is_none());
    assert!(ParsedRemoteAddress::parse("https://relay.example/t/short/mobile").is_err());
    assert_eq!(
        ParsedRemoteAddress::parse("http://localhost:17777/mobile?token=dummy")
            .unwrap()
            .ws_url
            .as_deref(),
        Some("ws://localhost:17777/v1/ws")
    );
}

#[cfg(all(windows, test))]
#[test]
#[ignore = "requires FUGUE_TEST_SERVER pointing at a built local server"]
fn isolated_host_settings_roundtrip() -> anyhow::Result<()> {
    use crate::host_settings::HostSettings;
    use serde_json::json;
    use std::os::windows::process::CommandExt;
    struct Disposable(Child);
    impl Drop for Disposable {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let exe =
        std::env::var_os("FUGUE_TEST_SERVER").ok_or_else(|| anyhow!("set FUGUE_TEST_SERVER"))?;
    let dir = tempfile::tempdir()?;
    let pipe = local_pipe(&Uuid::new_v4().to_string());
    let mut command = Command::new(exe);
    for (k, _) in std::env::vars_os() {
        if k.to_string_lossy()
            .to_ascii_uppercase()
            .starts_with("FUGUE_")
        {
            command.env_remove(k);
        }
    }
    let mut server = Disposable(
        command
            // This fixture kills its disposable daemon on drop. PTY holders
            // otherwise survive it and wait for a restart that never comes.
            .env("FUGUE_PTY_HOLDERS", "0")
            .arg("--state-dir")
            .arg(dir.path())
            .args(["--socket", &pipe, "--http-bind", "none"])
            .creation_flags(0x08000000)
            .spawn()?,
    );
    runtime().block_on(async {
        let start = std::time::Instant::now();
        let (client, _rx) = loop {
            if let Ok(v) = FugueClient::connect_windows_pipe(&pipe).await {
                break v;
            }
            anyhow::ensure!(
                server.0.try_wait()?.is_none() && start.elapsed() < Duration::from_secs(8),
                "scratch server unavailable"
            );
            tokio::time::sleep(Duration::from_millis(80)).await;
        };
        let probe = client.clone();
        tokio::task::spawn_blocking(move || {
            crate::workspace_view::probe_tray_sessions(&probe);
            crate::workspace_view::probe_named_session(&probe)?;
            crate::workspace_view::probe_server_move(probe)
        })
            .await??;
        // Check partial updates on a disabled bot in the disposable server only.
        for patch in [
            json!({"enabled":false,"show_tools":false,"bridge":{"group_mention_free":false}}),
            json!({"bridge":{"group_session_layout":"flat","card_footer_extension_refresh_seconds":45},"receive_id":"oc_fixture","receive_id_type":"chat_id"}),
        ] {
            client.call_rpc_async("feishu.update_config", json!({"patch":patch})).await?;
        }
        let config = client.call_rpc_async("feishu.get_config", json!({})).await?;
        assert_eq!(config["enabled"], false);
        assert_eq!(config["show_tools"], false);
        assert_eq!(config["receive_id"], "oc_fixture");
        assert_eq!(config["bridge"]["group_mention_free"], false);
        assert_eq!(config["bridge"]["group_session_layout"], "flat");
        assert_eq!(config["bridge"]["card_footer_extension_refresh_seconds"], 45);
        let get = || HostSettings::load(&client, "server.get_config", json!({}));
        let initial = get().await?;
        let mut d = initial.config.clone();
        d.node_name = "isolated-workstation".into();
        d.relay_enabled = false;
        d.relay_url = " https://relay.example:9443/ ".into();
        d.relay_auth_token = " test-only ".into();
        let patch = initial.patch(&d).map_err(|msg| anyhow!(msg))?;
        HostSettings::load(&client, "server.set_config", patch).await?;
        let saved = get().await?;
        assert_eq!(saved.config.node_name, "isolated-workstation");
        assert_eq!(saved.config.relay_url, "https://relay.example:9443");
        assert_eq!(saved.config.relay_auth_token, "test-only");
        assert!(!saved.effective.relay_enabled);
        anyhow::ensure!(
            saved.effective.auth_token == initial.effective.auth_token,
            "server token changed unexpectedly"
        );
        let record = RemoteHostRecord {
            id: Uuid::new_v4(),
            label: "Isolated".into(),
            kind: RemoteHostKind::Https,
            address: "https://relay.example/t/demo-1234".into(),
            token: Some("demo".into()),
        };
        let initial = RegistrySnapshot::fetch(&client).await?;
        client
            .call_rpc_async("remote_hosts.add", RegistrySnapshot::params(&record))
            .await?;
        let added = RegistrySnapshot::fetch(&client).await?;
        assert!(added.revision > initial.revision);
        assert!(added.hosts.contains(&record));
        client
            .call_rpc_async(
                "remote_hosts.update",
                json!({"id":record.id,"name":"Updated"}),
            )
            .await?;
        let updated = RegistrySnapshot::fetch(&client).await?;
        let updated = updated.hosts.iter().find(|h| h.id == record.id).unwrap();
        assert_eq!(updated.label, "Updated");
        assert!(updated.token == record.token);
        client
            .call_rpc_async("remote_hosts.remove", json!({"id":record.id}))
            .await?;
        assert!(!RegistrySnapshot::fetch(&client)
            .await?
            .hosts
            .iter()
            .any(|h| h.id == record.id));
        client.disconnect();
        Ok(())
    })
}

#[derive(Default)]
pub struct RegistrySnapshot {
    pub revision: u64,
    // This permission belongs to the server. Never serialize it in Terminal preferences.
    pub peer_control: std::collections::HashSet<Uuid>,
    pub hosts: Vec<RemoteHostRecord>,
}
impl RegistrySnapshot {
    pub fn decode(list: Value) -> Result<Self> {
        let mut peer_control = std::collections::HashSet::new();
        let hosts = list["hosts"]
            .as_array()
            .ok_or_else(|| anyhow!("Missing remote host list"))?
            .iter()
            .filter_map(|v| {
                let id = Uuid::parse_str(v["id"].as_str()?).ok()?;
                let address = v["address"].as_str()?;
                if address.starts_with('/') || address.starts_with('~') || v["kind"] == "unixSocket"
                {
                    return None;
                }
                let parsed = ParsedRemoteAddress::parse(address).ok()?;
                if v["allow_peer_control"].as_bool() == Some(true) {
                    peer_control.insert(id);
                }
                Some(RemoteHostRecord {
                    id,
                    label: v["name"].as_str().unwrap_or_default().to_owned(),
                    kind: parsed.kind,
                    address: parsed.normalized_address,
                    token: v["token"]
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned),
                })
            })
            .collect();
        Ok(Self {
            hosts,
            peer_control,
            revision: list["revision"].as_u64().unwrap_or_default(),
        })
    }
    pub fn params(record: &RemoteHostRecord) -> Value {
        let mut params = json!({"address":record.address,"id":record.id});
        if !record.label.trim().is_empty() {
            params["name"] = json!(record.label.trim())
        }
        if let Some(t) = record.token.as_ref().filter(|s| !s.is_empty()) {
            params["token"] = json!(t)
        }
        params
    }
    pub async fn fetch(client: &FugueClient) -> Result<Self> {
        anyhow::ensure!(
            client.host_id.is_none(),
            "Remote host lists are only read from the local server"
        );
        Self::decode(
            client
                .call_rpc_async("remote_hosts.list", json!({}))
                .await?,
        )
    }
}
