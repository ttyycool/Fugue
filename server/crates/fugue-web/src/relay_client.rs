use anyhow::{anyhow, Result};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::HashMap;
use std::net::UdpSocket;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, watch};
use tokio_tungstenite::tungstenite::Message;
use tracing::{debug, info, warn};
use uuid::Uuid;

const FRAME_OPEN: u8 = 0x01;
const FRAME_DATA: u8 = 0x02;
const FRAME_EOF: u8 = 0x03;
const FRAME_CLOSE: u8 = 0x04;
/// From the relay, for one HTTP answer its browser reads slower than this machine sends it: read
/// no more of it for now, and go on. Only a tunnel that registered with `"flow": true` gets them.
const FRAME_PAUSE: u8 = 0x05;
const FRAME_RESUME: u8 = 0x06;
/// The payload of a `FRAME_OPEN` for the relay's preview port: the stream goes to the preview
/// listener (`web_terminal::preview`) instead of the web terminal. A relay sends such streams
/// only to a tunnel that registered with `"preview": true`.
const OPEN_PREVIEW: &[u8] = b"preview";

pub type RelayStateCallback = Arc<dyn Fn(String, Option<String>) + Send + Sync>;
/// Why the last attempt to reach the relay failed (`None` once a tunnel is registered).
pub type RelayErrorCallback = Arc<dyn Fn(Option<String>) + Send + Sync>;
/// The relay's preview port, told at each registration (`None`: a relay without one).
pub type RelayPreviewCallback = Arc<dyn Fn(Option<RelayPreviewInfo>) + Send + Sync>;

/// The relay's preview port, from its registration reply (`"preview": {"port", "scheme"}`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RelayPreviewInfo {
    pub port: u16,
    pub https: bool,
}

impl RelayPreviewInfo {
    fn from_reply(reply: &serde_json::Value) -> Option<Self> {
        let preview = reply.get("preview")?;
        let port = u16::try_from(preview.get("port")?.as_u64()?).ok().filter(|p| *p > 0)?;
        let https = preview.get("scheme").and_then(|v| v.as_str()) == Some("https");
        Some(Self { port, https })
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RelayNodeMeta {
    pub name: String,
    pub os: String,
    pub arch: String,
    pub server_version: String,
    pub direct_urls: Vec<String>,
    pub auth_required: bool,
    pub capabilities: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedTunnelIdentity {
    pub tunnel_id: String,
    pub secret: String,
}

pub fn default_node_name() -> String {
    for key in ["FUGUE_NODE_NAME", "COMPUTERNAME", "HOSTNAME"] {
        if let Ok(val) = std::env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
        if rc == 0 {
            let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if let Ok(s) = std::str::from_utf8(&buf[..end]) {
                let trimmed = s.trim().trim_end_matches(".local");
                if !trimmed.is_empty() {
                    return trimmed.to_string();
                }
            }
        }
    }
    format!("fugue-{}", std::env::consts::OS)
}

pub fn detect_primary_lan_ip() -> Option<String> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    // UDP connect does not emit packets; it only queries the OS routing table.
    sock.connect("8.8.8.8:80").ok()?;
    let ip = sock.local_addr().ok()?.ip();
    if ip.is_loopback() || ip.is_unspecified() {
        return None;
    }
    Some(ip.to_string())
}

pub fn parse_relay_endpoint(raw: &str) -> Result<(String, u16)> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(anyhow!("relay endpoint is empty"));
    }
    if trimmed.starts_with("http://")
        || trimmed.starts_with("https://")
        || trimmed.starts_with("ws://")
        || trimmed.starts_with("wss://")
    {
        let normalized = trimmed
            .replacen("ws://", "http://", 1)
            .replacen("wss://", "https://", 1);
        let parsed = reqwest::Url::parse(&normalized)
            .map_err(|e| anyhow!("invalid relay url '{trimmed}': {e}"))?;
        let port = parsed.port_or_known_default().unwrap_or(8765);
        return Ok((normalized, port));
    }
    if let Some((host_part, port_part)) = trimmed.rsplit_once(':') {
        if !host_part.is_empty() && !host_part.contains(':') {
            if let Ok(port) = port_part.parse::<u16>() {
                if port > 0 {
                    return Ok((host_part.to_string(), port));
                }
            }
        }
    }
    Ok((trimmed.to_string(), 8765))
}

fn sanitize_tunnel_id(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(64)
        .collect();
    if cleaned.len() >= 8 {
        Some(cleaned)
    } else {
        None
    }
}

pub fn load_or_create_tunnel_identity(
    state_dir: &Path,
    explicit_tunnel_id: Option<&str>,
) -> PersistedTunnelIdentity {
    let path = state_dir.join("relay-tunnel.json");
    let existing: Option<PersistedTunnelIdentity> = std::fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok());

    let explicit = explicit_tunnel_id.and_then(sanitize_tunnel_id);
    if let Some(mut id) = existing {
        if let Some(ref wanted) = explicit {
            if id.tunnel_id != *wanted {
                id.tunnel_id = wanted.clone();
                if let Ok(bytes) = serde_json::to_vec_pretty(&id) {
                    let _ = fugue_conversations::private_file::write_private_file(&path, &bytes);
                }
            }
        }
        if id.tunnel_id.len() >= 8 && id.secret.len() >= 16 {
            return id;
        }
    }

    let os_prefix = match std::env::consts::OS {
        "windows" => "win",
        "macos" => "mac",
        "linux" => "lin",
        other => other,
    };
    let tunnel_id = explicit.unwrap_or_else(|| {
        format!("{os_prefix}-{}", &Uuid::new_v4().simple().to_string()[..12])
    });
    let secret = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let identity = PersistedTunnelIdentity { tunnel_id, secret };
    if let Ok(bytes) = serde_json::to_vec_pretty(&identity) {
        let _ = fugue_conversations::private_file::write_private_file(&path, &bytes);
    }
    identity
}

/// Takes over the tunnel identity another program used for this machine. Before the server ran
/// the tunnel, the Terminal app did, with an ID and secret of its own; the relay keeps a tunnel
/// ID for whoever first presented its secret, so the server needs both to keep the public
/// address the user already shared. Written to `relay-tunnel.json`, replacing what is there.
pub fn adopt_tunnel_identity(state_dir: &Path, tunnel_id: &str, secret: &str) -> Result<PersistedTunnelIdentity> {
    let wanted = tunnel_id.trim();
    let cleaned = sanitize_tunnel_id(wanted).filter(|id| id == wanted);
    let Some(tunnel_id) = cleaned else {
        return Err(anyhow!("tunnel_id must be 8 to 64 letters, digits, '-' or '_'"));
    };
    let secret = secret.trim();
    if !(16..=256).contains(&secret.len()) || secret.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(anyhow!("tunnel_secret must be 16 to 256 characters without spaces"));
    }
    let identity = PersistedTunnelIdentity { tunnel_id, secret: secret.to_string() };
    let bytes = serde_json::to_vec_pretty(&identity)?;
    fugue_conversations::private_file::write_private_file(&state_dir.join("relay-tunnel.json"), &bytes)?;
    Ok(identity)
}

#[derive(Debug, Clone)]
pub struct RelayConfig {
    pub host: String,
    pub port: u16,
    pub tunnel_id: String,
    pub tunnel_secret: String,
    /// Sent as `Authorization: Bearer …` and `X-Fugue-Relay-Token`: a relay started with
    /// `--auth-token` refuses tunnels without it.
    pub auth_token: Option<String>,
    pub local_http_port: u16,
    /// The preview listener's port (0: none, so no preview streams are asked for).
    pub local_preview_port: u16,
    pub meta: RelayNodeMeta,
}

impl RelayConfig {
    pub fn ws_url(&self) -> String {
        let host = self.host.trim();
        if let Some(rest) = host.strip_prefix("https://") {
            let clean = rest.trim_end_matches('/');
            format!("wss://{clean}/_fugue/tunnel")
        } else if let Some(rest) = host.strip_prefix("http://") {
            let clean = rest.trim_end_matches('/');
            format!("ws://{clean}/_fugue/tunnel")
        } else {
            format!("ws://{host}:{}/_fugue/tunnel", self.port)
        }
    }

    pub fn public_base_url(&self) -> String {
        let host = self.host.trim().trim_end_matches('/');
        if host.starts_with("https://") || host.starts_with("http://") {
            format!("{host}/t/{}", self.tunnel_id)
        } else {
            format!("http://{host}:{}/t/{}", self.port, self.tunnel_id)
        }
    }
}

pub async fn run_relay_loop(
    cfg: RelayConfig,
    on_state: RelayStateCallback,
    on_error: RelayErrorCallback,
    on_preview: RelayPreviewCallback,
) {
    let mut attempt: u32 = 0;
    loop {
        on_state(
            if attempt == 0 {
                "connecting".to_string()
            } else {
                format!("reconnecting ({})", attempt + 1)
            },
            None,
        );
        match connect_relay_once(&cfg, &on_state, &on_preview).await {
            Ok(()) => attempt = 0,
            Err(err) => {
                attempt = attempt.saturating_add(1);
                warn!(attempt, error = %err, "Feishu web-terminal relay disconnected");
                on_error(Some(err.to_string()));
                on_state("reconnecting".to_string(), None);
            }
        }
        let delay = (1u64 << attempt.min(5)).min(30);
        tokio::time::sleep(Duration::from_secs(delay)).await;
    }
}

/// The relay's refusal as one line: `relay refused the tunnel (unauthorized): …` for the
/// `{"type":"error","code":…,"message":…}` reply `fugue_relay.py` sends.
fn registration_refusal(reply: &serde_json::Value, raw: &str) -> String {
    let code = reply.get("code").and_then(|v| v.as_str()).filter(|c| !c.is_empty());
    let message = reply.get("message").and_then(|v| v.as_str()).filter(|m| !m.is_empty());
    match (code, message) {
        (Some(code), Some(message)) => format!("relay refused the tunnel ({code}): {message}"),
        (Some(code), None) => format!("relay refused the tunnel ({code})"),
        (None, Some(message)) => format!("relay refused the tunnel: {message}"),
        (None, None) => format!("relay rejected registration: {raw}"),
    }
}

fn tunnel_request(
    cfg: &RelayConfig,
) -> Result<tokio_tungstenite::tungstenite::handshake::client::Request> {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    use tokio_tungstenite::tungstenite::http::HeaderValue;
    let mut request = cfg.ws_url().into_client_request()?;
    if let Some(token) = cfg.auth_token.as_deref().map(str::trim).filter(|t| !t.is_empty()) {
        let headers = request.headers_mut();
        headers.insert("Authorization", HeaderValue::from_str(&format!("Bearer {token}"))?);
        headers.insert("X-Fugue-Relay-Token", HeaderValue::from_str(token)?);
    }
    Ok(request)
}

fn pack_mux(frame_type: u8, stream_id: u32, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + payload.len());
    out.push(frame_type);
    out.extend_from_slice(&stream_id.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

/// One connection the relay opened: what its browser sends, and whether the answer is to wait.
struct MuxStream {
    to_local: mpsc::Sender<Vec<u8>>,
    paused: watch::Sender<bool>,
}

async fn connect_relay_once(cfg: &RelayConfig, on_state: &RelayStateCallback, on_preview: &RelayPreviewCallback) -> Result<()> {
    let (ws, _) = tokio_tungstenite::connect_async(tunnel_request(cfg)?).await?;
    let (mut sink, mut stream) = ws.split();

    let reg = json!({
        "type": "register",
        "tunnelId": cfg.tunnel_id,
        "secret": cfg.tunnel_secret,
        "version": 1,
        "meta": {
            "name": cfg.meta.name,
            "os": cfg.meta.os,
            "arch": cfg.meta.arch,
            "serverVersion": cfg.meta.server_version,
            "directUrls": cfg.meta.direct_urls,
            "authRequired": cfg.meta.auth_required,
            "capabilities": cfg.meta.capabilities,
        },
        "preview": cfg.local_preview_port > 0,
        "flow": true,
    });
    sink.send(Message::Text(reg.to_string().into())).await?;

    let first = stream
        .next()
        .await
        .ok_or_else(|| anyhow!("relay closed before registration reply"))??;
    let reply_text = match first {
        Message::Text(t) => t.to_string(),
        other => return Err(anyhow!("unexpected relay reply: {other:?}")),
    };
    let reply: serde_json::Value = serde_json::from_str(&reply_text)?;
    if reply.get("type").and_then(|v| v.as_str()) != Some("registered") {
        return Err(anyhow!("{}", registration_refusal(&reply, &reply_text)));
    }

    let preview = RelayPreviewInfo::from_reply(&reply).filter(|_| cfg.local_preview_port > 0);
    on_preview(preview.clone());

    let public_url = cfg.public_base_url();
    info!(tunnel_id = %cfg.tunnel_id, public_url = %public_url, preview = ?preview, "relay tunnel registered");
    on_state("connected".to_string(), Some(public_url));

    let (ws_tx, mut ws_rx) = mpsc::channel::<Message>(256);
    let writer_task = tokio::spawn(async move {
        while let Some(msg) = ws_rx.recv().await {
            if sink.send(msg).await.is_err() {
                break;
            }
        }
    });

    let mut streams: HashMap<u32, MuxStream> = HashMap::new();
    let mut ping_tick = tokio::time::interval(RELAY_PING_EVERY);
    ping_tick.tick().await;
    // Anything from the relay (a pong included) shows the tunnel is alive. A relay that went
    // silent (it restarted, a NAT forgot the connection) is left at once rather than when TCP
    // gives up, which can take many minutes, while every page through it fails.
    let mut last_heard = tokio::time::Instant::now();
    let mut silent = false;

    loop {
        tokio::select! {
            _ = ping_tick.tick() => {
                if last_heard.elapsed() > RELAY_SILENCE_LIMIT {
                    silent = true;
                    break;
                }
                if ws_tx.try_send(Message::Ping(Vec::new().into())).is_err() {
                    break;
                }
            }
            msg = stream.next() => {
                let Some(Ok(msg)) = msg else { break; };
                last_heard = tokio::time::Instant::now();
                match msg {
                    Message::Binary(raw) if raw.len() >= 5 => {
                        let kind = raw[0];
                        let sid = u32::from_be_bytes([raw[1], raw[2], raw[3], raw[4]]);
                        let payload = &raw[5..];
                        match kind {
                            FRAME_OPEN => {
                                let (tx, mut rx) = mpsc::channel::<Vec<u8>>(64);
                                let (paused, mut pause) = watch::channel(false);
                                streams.insert(sid, MuxStream { to_local: tx, paused });
                                let local_port = if payload == OPEN_PREVIEW { cfg.local_preview_port } else { cfg.local_http_port };
                                let out_ws = ws_tx.clone();
                                tokio::spawn(async move {
                                    let connected = match local_port {
                                        0 => None,
                                        port => TcpStream::connect(("127.0.0.1", port)).await.ok(),
                                    };
                                    let Some(tcp) = connected else {
                                        let _ = out_ws.send(Message::Binary(pack_mux(FRAME_CLOSE, sid, &[]).into())).await;
                                        return;
                                    };
                                    let (mut r, mut w) = tcp.into_split();
                                    let c2s = tokio::spawn(async move {
                                        while let Some(chunk) = rx.recv().await {
                                            if chunk.is_empty() {
                                                let _ = w.shutdown().await;
                                                break;
                                            }
                                            if w.write_all(&chunk).await.is_err() {
                                                break;
                                            }
                                        }
                                    });
                                    let mut buf = [0u8; 32768];
                                    loop {
                                        let paused = *pause.borrow_and_update();
                                        let read = tokio::select! {
                                            // The relay closed the stream: its browser left.
                                            changed = pause.changed() => match changed {
                                                Ok(()) => continue,
                                                Err(_) => break,
                                            },
                                            read = r.read(&mut buf), if !paused => read,
                                        };
                                        match read {
                                            Ok(0) => {
                                                let _ = out_ws.send(Message::Binary(pack_mux(FRAME_EOF, sid, &[]).into())).await;
                                                break;
                                            }
                                            Ok(n) => {
                                                if out_ws.send(Message::Binary(pack_mux(FRAME_DATA, sid, &buf[..n]).into())).await.is_err() {
                                                    break;
                                                }
                                            }
                                            Err(_) => break,
                                        }
                                    }
                                    c2s.abort();
                                    let _ = out_ws.send(Message::Binary(pack_mux(FRAME_CLOSE, sid, &[]).into())).await;
                                });
                            }
                            FRAME_DATA => {
                                if let Some(stream) = streams.get(&sid) {
                                    let _ = stream.to_local.try_send(payload.to_vec());
                                }
                            }
                            FRAME_EOF => {
                                if let Some(stream) = streams.get(&sid) {
                                    let _ = stream.to_local.try_send(Vec::new());
                                }
                            }
                            FRAME_PAUSE | FRAME_RESUME => {
                                if let Some(stream) = streams.get(&sid) {
                                    stream.paused.send_replace(kind == FRAME_PAUSE);
                                }
                            }
                            FRAME_CLOSE => {
                                streams.remove(&sid);
                            }
                            other => debug!(kind = other, "ignoring unknown relay mux frame"),
                        }
                    }
                    Message::Close(_) => break,
                    _ => {}
                }
            }
        }
    }

    writer_task.abort();
    if silent {
        anyhow::bail!("the relay stopped answering for {} s", RELAY_SILENCE_LIMIT.as_secs());
    }
    Ok(())
}

/// How often the tunnel pings the relay, and how long it may hear nothing back before it
/// reconnects (three pings unanswered).
const RELAY_PING_EVERY: Duration = Duration::from_secs(25);
const RELAY_SILENCE_LIMIT: Duration = Duration::from_secs(80);

#[cfg(test)]
mod tests {
    use super::*;

    fn config(token: Option<&str>) -> RelayConfig {
        RelayConfig {
            host: "relay.example".to_string(),
            port: 8765,
            tunnel_id: "lin-0123456789ab".to_string(),
            tunnel_secret: "s".repeat(32),
            auth_token: token.map(String::from),
            local_http_port: 17777,
            local_preview_port: 0,
            meta: RelayNodeMeta::default(),
        }
    }

    #[test]
    fn tunnel_request_carries_the_relay_token() {
        let req = tunnel_request(&config(Some("relay-secret"))).unwrap();
        assert_eq!(req.uri().to_string(), "ws://relay.example:8765/_fugue/tunnel");
        assert_eq!(req.headers()["authorization"], "Bearer relay-secret");
        assert_eq!(req.headers()["x-fugue-relay-token"], "relay-secret");

        let open = tunnel_request(&config(None)).unwrap();
        assert!(open.headers().get("authorization").is_none());
    }

    /// A listener that answers every connection with its name.
    async fn named(name: &'static [u8]) -> u16 {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut tcp, _)) = listener.accept().await {
                let mut buf = [0u8; 256];
                let _ = tcp.read(&mut buf).await;
                let _ = tcp.write_all(name).await;
            }
        });
        port
    }

    /// A relay that registers the tunnel (offering a preview port), opens a preview stream (1)
    /// and a web terminal stream (2): the registration it got, and what came back on each
    /// stream (`CLOSE` for a stream closed without data).
    async fn relay_round(local_preview_port: u16) -> (serde_json::Value, HashMap<u32, Vec<u8>>, Option<RelayPreviewInfo>) {
        let relay = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let relay_port = relay.local_addr().unwrap().port();
        let fake = tokio::spawn(async move {
            let (tcp, _) = relay.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
            let Some(Ok(Message::Text(reg))) = ws.next().await else { panic!("no registration") };
            let reg: serde_json::Value = serde_json::from_str(&reg).unwrap();
            let reply = json!({"type": "registered", "tunnelId": reg["tunnelId"], "version": 1, "preview": {"port": 8766, "scheme": "https"}});
            ws.send(Message::Text(reply.to_string().into())).await.unwrap();
            for (sid, open) in [(1u32, OPEN_PREVIEW), (2u32, &b""[..])] {
                ws.send(Message::Binary(pack_mux(FRAME_OPEN, sid, open).into())).await.unwrap();
                ws.send(Message::Binary(pack_mux(FRAME_DATA, sid, b"GET / HTTP/1.1\r\n\r\n").into())).await.unwrap();
            }
            let mut got: HashMap<u32, Vec<u8>> = HashMap::new();
            while got.len() < 2 {
                let Some(Ok(Message::Binary(raw))) = ws.next().await else { continue };
                let sid = u32::from_be_bytes([raw[1], raw[2], raw[3], raw[4]]);
                match raw[0] {
                    FRAME_DATA => got.entry(sid).or_default().extend_from_slice(&raw[5..]),
                    FRAME_CLOSE => {
                        got.entry(sid).or_insert_with(|| b"CLOSE".to_vec());
                    }
                    _ => {}
                }
            }
            (reg, got)
        });
        let mut cfg = config(None);
        cfg.host = "127.0.0.1".to_string();
        cfg.port = relay_port;
        cfg.local_http_port = named(b"web").await;
        cfg.local_preview_port = local_preview_port;
        let told = Arc::new(parking_lot::Mutex::new(None));
        let sink = Arc::clone(&told);
        let on_preview: RelayPreviewCallback = Arc::new(move |info| *sink.lock() = Some(info));
        let on_state: RelayStateCallback = Arc::new(|_, _| {});
        let client = tokio::spawn(async move { connect_relay_once(&cfg, &on_state, &on_preview).await });
        let (reg, got) = tokio::time::timeout(Duration::from_secs(10), fake).await.expect("the relay round").unwrap();
        client.abort();
        let told = told.lock().clone().expect("told at registration");
        (reg, got, told)
    }

    #[tokio::test]
    async fn preview_streams_reach_the_preview_listener_only_when_asked_for() {
        let preview = named(b"preview").await;
        let (reg, got, told) = relay_round(preview).await;
        assert_eq!(reg["preview"], json!(true));
        assert_eq!(got[&1], b"preview".to_vec(), "a preview stream goes to the preview listener");
        assert_eq!(got[&2], b"web".to_vec(), "others to the web terminal");
        assert_eq!(told, Some(RelayPreviewInfo { port: 8766, https: true }));

        // Without a preview listener: none asked for, and a preview stream is closed.
        let (reg, got, told) = relay_round(0).await;
        assert_eq!(reg["preview"], json!(false));
        assert_eq!(got[&1], b"CLOSE".to_vec());
        assert_eq!(got[&2], b"web".to_vec());
        assert_eq!(told, None);
    }

    #[tokio::test]
    async fn an_answer_waits_while_the_relay_asks_for_it_and_ends_with_its_stream() {
        // A local server whose answer never ends.
        let local = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let local_port = local.local_addr().unwrap().port();
        let (left, left_rx) = tokio::sync::oneshot::channel();
        tokio::spawn(async move {
            let (mut tcp, _) = local.accept().await.unwrap();
            while tcp.write_all(&[7u8; 32768]).await.is_ok() {}
            let _ = left.send(());
        });
        let relay = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let mut cfg = config(None);
        cfg.host = "127.0.0.1".to_string();
        cfg.port = relay.local_addr().unwrap().port();
        cfg.local_http_port = local_port;
        let client = tokio::spawn(async move { connect_relay_once(&cfg, &(Arc::new(|_, _| {}) as RelayStateCallback), &(Arc::new(|_| {}) as RelayPreviewCallback)).await });
        let (tcp, _) = relay.accept().await.unwrap();
        let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
        let Some(Ok(Message::Text(reg))) = ws.next().await else { panic!("no registration") };
        assert_eq!(serde_json::from_str::<serde_json::Value>(&reg).unwrap()["flow"], json!(true));
        ws.send(Message::Text(json!({"type": "registered"}).to_string().into())).await.unwrap();
        let ask = |kind| Message::Binary(pack_mux(kind, 1, &[]).into());

        ws.send(ask(FRAME_OPEN)).await.unwrap();
        assert!(matches!(ws.next().await, Some(Ok(Message::Binary(raw))) if raw[0] == FRAME_DATA));
        ws.send(ask(FRAME_PAUSE)).await.unwrap();
        // What was under way still comes, then nothing.
        let quiet = Duration::from_millis(500);
        tokio::time::timeout(Duration::from_secs(20), async { while tokio::time::timeout(quiet, ws.next()).await.is_ok() {} }).await.expect("it stops");
        ws.send(ask(FRAME_RESUME)).await.unwrap();
        let next = tokio::time::timeout(Duration::from_secs(5), ws.next()).await.expect("it goes on");
        assert!(matches!(next, Some(Ok(Message::Binary(raw))) if raw[0] == FRAME_DATA));

        // Its browser left: the local connection ends, though the answer does not.
        ws.send(ask(FRAME_PAUSE)).await.unwrap();
        ws.send(ask(FRAME_CLOSE)).await.unwrap();
        let drain = tokio::spawn(async move { while ws.next().await.is_some() {} });
        tokio::time::timeout(Duration::from_secs(10), left_rx).await.expect("the connection is closed").unwrap();
        client.abort();
        drain.abort();
    }

    #[test]
    fn an_old_relays_reply_has_no_preview_port() {
        assert_eq!(RelayPreviewInfo::from_reply(&json!({"type": "registered"})), None);
        assert_eq!(RelayPreviewInfo::from_reply(&json!({"preview": {"port": 0}})), None);
        assert_eq!(RelayPreviewInfo::from_reply(&json!({"preview": {"port": 8766}})), Some(RelayPreviewInfo { port: 8766, https: false }));
    }

    #[test]
    fn a_refused_registration_names_the_relays_reason() {
        let reply = json!({"type": "error", "code": "unauthorized", "message": "missing or invalid relay token"});
        assert_eq!(
            registration_refusal(&reply, &reply.to_string()),
            "relay refused the tunnel (unauthorized): missing or invalid relay token"
        );
        let odd = json!({"type": "nope"});
        assert!(registration_refusal(&odd, "{\"type\":\"nope\"}").starts_with("relay rejected registration: "));
    }
}
