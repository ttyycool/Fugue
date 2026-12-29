//! The endpoint CLIs connect to: a WebSocket proxy in front of the hosted app-server. It knows
//! the block by the token the CLI presents, forwards every frame both ways unchanged, and feeds
//! the JSON-RPC messages to the block's tracker. The server's own requests for the block (a
//! prompt, an approval answer, an interrupt) go in on the same upstream connection, with ids the
//! CLI never sees (their responses are kept from it), so the CLI shows them as if another client
//! of the app-server acted on its thread.

use super::history;
use super::supervisor::Endpoint;
use super::{AppServerHub, Provider, TokenSubject};
use fugue_agents::app_server::{AppServerTracker, Direction};
use futures_util::{SinkExt, StreamExt};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;
use tokio::net::TcpStream;
use tokio::sync::mpsc;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};
use tokio_tungstenite::tungstenite::http::{header, StatusCode};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_tungstenite::tungstenite::Message;
use tracing::{debug, warn};

/// The prefix of the ids of requests the server sends for a block.
pub const INJECTED_ID_PREFIX: &str = "fugue-";
/// How long the server waits for the app-server to answer one of its requests.
pub const INJECT_TIMEOUT: Duration = Duration::from_secs(20);
/// The largest answer taken from the app-server: a page of a thread's history has whole command
/// outputs and images in it, and the default (16 MB a frame) would end the CLI's connection.
const MAX_ANSWER_BYTES: usize = 128 << 20;
/// Changes are applied to the block at most this often while text streams.
const APPLY_INTERVAL: Duration = Duration::from_millis(150);

/// One CLI's connection through the proxy.
pub struct Connection {
    pub id: u64,
    pub block_id: Option<String>,
    pub provider: Provider,
    to_upstream: mpsc::UnboundedSender<Message>,
    waiters: Mutex<HashMap<String, std::sync::mpsc::Sender<Value>>>,
    pub tracker: Mutex<AppServerTracker>,
    next_inject: AtomicU64,
    closed: AtomicBool,
    apply_scheduled: AtomicBool,
    hub: Weak<AppServerHub>,
    pub(crate) applied_todos: Mutex<Option<(String, Option<fugue_agents::todos::TodoSnapshot>)>>,
    pub(crate) announced_revision: Mutex<u64>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn simultaneous_approval_replies_queue_only_one_upstream_frame() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let mut tracker = AppServerTracker::new("codex");
        tracker.observe(Direction::ClientToServer, &json!({"id":1,"method":"thread/start","params":{}}));
        tracker.observe(Direction::ServerToClient, &json!({"id":1,"result":{"thread":{"id":"current"}}}));
        tracker.observe(Direction::ServerToClient, &json!({
            "id":7, "method":"item/commandExecution/requestApproval",
            "params":{"threadId":"current","command":"git status"}
        }));
        let pending = &tracker.pending_requests()[0];
        let instance = pending.instance;
        let reply = super::super::rpc::response_for(pending, Some("accept_for_session"), None).unwrap();
        let conn = Connection {
            id: 1, block_id: None, provider: Provider::Codex, to_upstream: tx,
            waiters: Mutex::default(), tracker: Mutex::new(tracker),
            next_inject: AtomicU64::new(1), closed: AtomicBool::new(false),
            apply_scheduled: AtomicBool::new(false), hub: Weak::new(),
            applied_todos: Mutex::default(), announced_revision: Mutex::default(),
        };
        assert!(conn.respond("previous", instance, json!(7), reply.clone()).is_err());
        assert!(conn.respond("current", uuid::Uuid::new_v4(), json!(7), reply.clone()).is_err());
        assert!(rx.try_recv().is_err());
        let answer = || conn.respond("current", instance, json!(7), reply.clone()).is_ok();
        std::thread::scope(|scope| {
            let other = scope.spawn(answer);
            assert_ne!(answer(), other.join().unwrap());
        });
        let frame = rx.try_recv().unwrap();
        let sent: Value = serde_json::from_str(frame.to_text().unwrap()).unwrap();
        assert_eq!(sent, json!({"jsonrpc":"2.0","id":7,"result":{"decision":"acceptForSession"}}));
        assert!(rx.try_recv().is_err());
        assert!(conn.tracker.lock().pending_requests().is_empty());
    }
}

impl Connection {
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    fn send_upstream(&self, msg: &Value) -> anyhow::Result<()> {
        if self.is_closed() {
            anyhow::bail!("the CLI's connection is closed");
        }
        self.to_upstream
            .send(Message::text(msg.to_string()))
            .map_err(|_| anyhow::anyhow!("the CLI's connection is closed"))
    }

    /// Sends a request for the block and waits for its result (call from a blocking context).
    pub fn request(&self, method: &str, params: Value) -> anyhow::Result<Value> {
        let rx = self.request_detached(method, params)?;
        match rx.recv_timeout(INJECT_TIMEOUT) {
            Ok(resp) => match resp.get("error") {
                Some(err) if !err.is_null() => {
                    anyhow::bail!("{}", err.get("message").and_then(Value::as_str).unwrap_or("app-server error"))
                }
                _ => Ok(resp.get("result").cloned().unwrap_or(Value::Null)),
            },
            Err(_) => anyhow::bail!("the app-server did not answer {method}"),
        }
    }

    /// Sends a request for the block; the receiver gets the whole response.
    pub fn request_detached(&self, method: &str, params: Value) -> anyhow::Result<std::sync::mpsc::Receiver<Value>> {
        let id = format!("{INJECTED_ID_PREFIX}{}-{}", self.id, self.next_inject.fetch_add(1, Ordering::Relaxed));
        let (tx, rx) = std::sync::mpsc::channel();
        self.waiters.lock().insert(id.clone(), tx);
        let msg = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
        // The tracker sees it as the CLI's own (a turn's service tier, taken with its answer).
        self.tracker.lock().observe(Direction::ClientToServer, &msg);
        if let Err(err) = self.send_upstream(&msg) {
            self.waiters.lock().remove(&id);
            return Err(err);
        }
        Ok(rx)
    }

    /// Answers a request the app-server made of the CLI (an approval, a question).
    pub fn respond(&self, thread: &str, instance: uuid::Uuid, id: Value, result: Value) -> anyhow::Result<()> {
        let msg = json!({ "jsonrpc": "2.0", "id": id, "result": result });
        // Queue and retire under one tracker lock. A second response must
        // not follow a first response, nor target a reused JSON-RPC id.
        let changed = {
            let mut tracker = self.tracker.lock();
            if tracker.thread_id() != Some(thread)
                || !tracker.pending_requests().iter().any(|p| p.instance == instance && p.id == msg["id"])
            {
                anyhow::bail!("the request has changed");
            }
            self.send_upstream(&msg)?;
            tracker.observe(Direction::ClientToServer, &msg)
        };
        if changed {
            self.schedule_apply();
        }
        Ok(())
    }

    /// Reads the turns a resumed thread had, when the answer to its resume left them out, and
    /// gives them to the tracker (on a thread of its own: it waits for the app-server).
    fn fetch_missing_history(self: &Arc<Self>) {
        if self.block_id.is_none() {
            return;
        }
        let Some(thread_id) = self.tracker.lock().take_missing_history() else { return };
        let conn = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let turns = history::read(&thread_id, |method, params| conn.request(method, params)).unwrap_or_else(|err| {
                warn!(error = %err, provider = conn.provider.id(), "a resumed thread's earlier turns could not be read");
                Vec::new()
            });
            conn.tracker.lock().add_history(&thread_id, &turns);
            conn.schedule_apply();
        });
    }

    fn schedule_apply(self: &Self) {
        if self.block_id.is_none() || self.apply_scheduled.swap(true, Ordering::AcqRel) {
            return;
        }
        let Some(hub) = self.hub.upgrade() else { return };
        let Some(conn) = hub.connection(self.block_id.as_deref().unwrap_or("")).filter(|c| c.id == self.id) else {
            self.apply_scheduled.store(false, Ordering::Release);
            return;
        };
        let Some(rt) = hub.runtime().cloned() else { return };
        rt.spawn(async move {
            tokio::time::sleep(APPLY_INTERVAL).await;
            conn.apply_scheduled.store(false, Ordering::Release);
            let hub2 = Arc::clone(&hub);
            let c = Arc::clone(&conn);
            let _ = tokio::task::spawn_blocking(move || hub2.apply(&c, false)).await;
        });
    }
}

fn reject(status: StatusCode, text: &str) -> ErrorResponse {
    let mut resp = ErrorResponse::new(Some(text.to_string()));
    *resp.status_mut() = status;
    resp
}

/// Serves one connection to the proxy.
pub(crate) async fn serve(ep: Arc<Endpoint>, stream: TcpStream) {
    let Some(hub) = ep.hub() else { return };
    let mut subject: Option<TokenSubject> = None;
    let callback = |req: &Request, resp: Response| -> Result<Response, ErrorResponse> {
        let token = req
            .headers()
            .get(header::AUTHORIZATION)
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .map(str::trim)
            .unwrap_or("");
        match hub.verify_token(token) {
            Some(s) => {
                subject = Some(s);
                Ok(resp)
            }
            None => Err(reject(StatusCode::UNAUTHORIZED, "a Fugue app-server token is required")),
        }
    };
    let client = match tokio_tungstenite::accept_hdr_async(stream, callback).await {
        Ok(ws) => ws,
        Err(err) => {
            debug!(error = %err, "app-server proxy handshake failed");
            return;
        }
    };
    let Some(subject) = subject else { return };
    ep.connections.fetch_add(1, Ordering::AcqRel);
    let result = run(&hub, &ep, subject, client).await;
    ep.connections.fetch_sub(1, Ordering::AcqRel);
    if let Err(err) = result {
        warn!(error = %err, provider = ep.provider().id(), "app-server proxy connection ended");
    }
}

async fn run(
    hub: &Arc<AppServerHub>,
    ep: &Arc<Endpoint>,
    subject: TokenSubject,
    client: tokio_tungstenite::WebSocketStream<TcpStream>,
) -> anyhow::Result<()> {
    let (url, token) = ep.ensure_running().await?;
    let mut req = url.as_str().into_client_request()?;
    req.headers_mut().insert(header::AUTHORIZATION, format!("Bearer {token}").parse()?);
    let limits = WebSocketConfig::default().max_message_size(Some(MAX_ANSWER_BYTES)).max_frame_size(Some(MAX_ANSWER_BYTES));
    let (upstream, _) = tokio_tungstenite::connect_async_with_config(req, Some(limits), false).await?;

    let block_id = match subject {
        TokenSubject::Block(id) => Some(id),
        TokenSubject::Client => None,
    };
    let (up_tx, mut up_rx) = mpsc::unbounded_channel::<Message>();
    let conn = Arc::new(Connection {
        id: hub.next_connection_id(),
        block_id: block_id.clone(),
        provider: ep.provider(),
        to_upstream: up_tx.clone(),
        waiters: Mutex::new(HashMap::new()),
        tracker: Mutex::new(AppServerTracker::new(ep.provider().id())),
        next_inject: AtomicU64::new(1),
        closed: AtomicBool::new(false),
        apply_scheduled: AtomicBool::new(false),
        hub: Arc::downgrade(hub),
        applied_todos: Mutex::new(None),
        announced_revision: Mutex::new(0),
    });
    hub.link(&conn);

    let (mut client_sink, mut client_stream) = client.split();
    let (mut up_sink, mut up_stream) = upstream.split();
    let (to_client_tx, mut to_client_rx) = mpsc::unbounded_channel::<Message>();

    // Writers: one task per sink.
    let up_writer = tokio::spawn(async move {
        while let Some(msg) = up_rx.recv().await {
            let close = matches!(msg, Message::Close(_));
            if up_sink.send(msg).await.is_err() || close {
                break;
            }
        }
        let _ = up_sink.close().await;
    });
    let client_writer = tokio::spawn(async move {
        while let Some(msg) = to_client_rx.recv().await {
            let close = matches!(msg, Message::Close(_));
            if client_sink.send(msg).await.is_err() || close {
                break;
            }
        }
        let _ = client_sink.close().await;
    });

    // The app-server's report refresh while the CLI is connected.
    let lease_conn = Arc::downgrade(&conn);
    let lease_hub = Arc::downgrade(hub);
    let lease = tokio::spawn(async move {
        loop {
            tokio::time::sleep(Duration::from_millis(super::LEASE_REFRESH_MS)).await;
            let (Some(c), Some(h)) = (lease_conn.upgrade(), lease_hub.upgrade()) else { break };
            if c.is_closed() {
                break;
            }
            let _ = tokio::task::spawn_blocking(move || h.apply(&c, false)).await;
        }
    });

    // Client → app-server.
    let c2s_conn = Arc::clone(&conn);
    let c2s_cwd = block_id.clone();
    let c2s_hub = Arc::downgrade(hub);
    let c2s = async move {
        while let Some(Ok(msg)) = client_stream.next().await {
            let msg = match msg {
                Message::Text(text) => {
                    let mut forwarded = Message::Text(text.clone());
                    if let Ok(mut value) = serde_json::from_str::<Value>(text.as_str()) {
                        if fill_cwd(&mut value, c2s_cwd.as_deref(), &c2s_hub) {
                            forwarded = Message::text(value.to_string());
                        }
                        if c2s_conn.tracker.lock().observe(Direction::ClientToServer, &value) {
                            c2s_conn.schedule_apply();
                        }
                    }
                    forwarded
                }
                Message::Close(frame) => {
                    let _ = up_tx.send(Message::Close(frame));
                    break;
                }
                other => other,
            };
            if up_tx.send(msg).is_err() {
                break;
            }
        }
    };

    // App-server → client.
    let s2c_conn = Arc::clone(&conn);
    let s2c_hub = Arc::downgrade(hub);
    // Its quota pushes are the account of the endpoint's `CODEX_HOME`: only the default home's
    // feed the default quota.
    let s2c_home = ep.home().cloned();
    let client_closer = to_client_tx.clone();
    let s2c = async move {
        let mut last_rate_limits_seq = 0u64;
        while let Some(Ok(msg)) = up_stream.next().await {
            if let Message::Text(text) = &msg {
                if let Ok(value) = serde_json::from_str::<Value>(text.as_str()) {
                    let injected = value.get("method").is_none()
                        && value.get("id").and_then(Value::as_str).is_some_and(|id| id.starts_with(INJECTED_ID_PREFIX));
                    let (changed, rate_limits_update) = {
                        let mut tracker = s2c_conn.tracker.lock();
                        let changed = tracker.observe(Direction::ServerToClient, &value);
                        let update = if s2c_conn.provider == Provider::Codex && tracker.rate_limits_seq() != last_rate_limits_seq {
                            last_rate_limits_seq = tracker.rate_limits_seq();
                            tracker.rate_limits().cloned()
                        } else {
                            None
                        };
                        (changed, update)
                    };
                    s2c_conn.fetch_missing_history();
                    if let Some(update) = rate_limits_update {
                        if let Some(state) = s2c_hub.upgrade().and_then(|h| h.state()) {
                            state.record_codex_rate_limits(update, s2c_home.as_deref());
                        }
                    }
                    if injected {
                        let id = value["id"].as_str().unwrap_or_default().to_string();
                        if changed {
                            s2c_conn.schedule_apply();
                        }
                        if let Some(tx) = s2c_conn.waiters.lock().remove(&id) {
                            let _ = tx.send(value);
                        }
                        continue;
                    }
                    if changed {
                        s2c_conn.schedule_apply();
                    }
                }
            }
            let close = matches!(msg, Message::Close(_));
            if to_client_tx.send(msg).is_err() || close {
                break;
            }
        }
    };

    tokio::select! {
        _ = c2s => {}
        _ = s2c => {}
    }
    conn.closed.store(true, Ordering::Release);
    conn.waiters.lock().clear();
    lease.abort();
    // What one side sent before it went away still reaches the other, then both close.
    let _ = conn.to_upstream.send(Message::Close(None));
    let _ = client_closer.send(Message::Close(None));
    for mut writer in [up_writer, client_writer] {
        if tokio::time::timeout(Duration::from_secs(2), &mut writer).await.is_err() {
            // Stuck on a dead peer.
            writer.abort();
        }
    }
    let h = Arc::clone(hub);
    let c = Arc::clone(&conn);
    let _ = tokio::task::spawn_blocking(move || {
        h.apply(&c, true);
        h.unlink(&c);
    })
    .await;
    Ok(())
}

/// A remote CLI leaves the working folder out (`thread/start` with `cwd: null`, `config/read`
/// with `"."`), and the app-server would use its own: fills in the block's folder.
fn fill_cwd(msg: &mut Value, block_id: Option<&str>, hub: &Weak<AppServerHub>) -> bool {
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    if !matches!(method, "thread/start" | "config/read") {
        return false;
    }
    let Some(params) = msg.get_mut("params").and_then(Value::as_object_mut) else { return false };
    let missing = match params.get("cwd") {
        None | Some(Value::Null) => true,
        Some(Value::String(s)) => s.is_empty() || s == ".",
        _ => false,
    };
    if !missing {
        return false;
    }
    let Some(block_id) = block_id else { return false };
    let Some(state) = hub.upgrade().and_then(|h| h.state()) else { return false };
    let Some(block) = state.get_block(block_id) else { return false };
    let cwd = block.snapshot().cwd;
    if cwd.is_empty() {
        return false;
    }
    params.insert("cwd".into(), Value::String(cwd));
    true
}
