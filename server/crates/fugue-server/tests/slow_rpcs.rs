//! Slow reads run off the connection's message loop (`transport::is_blocking_rpc`), or every frame
//! the same client sends behind them (keystrokes, resizes, pings) waits for them to finish.
//! - `agent.quota` refreshes its sources first (`agent_quota.rs`): it lists Codex's session
//!   folders and reads up to 12 rollout tails of 2 MiB each (MR !108 review, finding 2).
//! - `server.permissions` runs this binary as a child and waits for its answer (`permissions_rpc`).
#![cfg(unix)]

use fugue_protocol::{
    BlockMetaPayload, Frame, FrameKind, PtyResizePayload, RpcRequest, RpcResponse, SnapshotFormat,
    SubscribeBlockPayload,
};
use fugue_server::agent_quota::AgentQuotaStore;
use fugue_server::permissions_rpc::{self, Kind, Probe, Status};
use fugue_server::transport::serve_local_ipc;
use fugue_server::ServerState;
use serde_json::json;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::UnixStream;

const MARKER: &str = "fg-typed-while-quota-reads";

/// Twelve rollouts of about 2 MiB each in the newest day folder whose `token_count` events carry
/// no rate limits: the quota read lists them, scans every tail and parses each of those events,
/// the most it ever reads.
fn seed_big_rollouts(sessions: &Path) {
    let day = sessions.join("2026/12/22");
    std::fs::create_dir_all(&day).unwrap();
    let lines = format!(
        "{}\n{}\n",
        json!({
            "timestamp": "2026-12-22T01:00:00Z",
            "type": "response_item",
            "payload": {"type": "message", "role": "assistant", "content": "x".repeat(40)},
        }),
        json!({
            "timestamp": "2026-12-22T01:00:01Z",
            "type": "event_msg",
            "payload": {
                "type": "token_count",
                "info": {"total_token_usage": {"input_tokens": 1200, "output_tokens": 300}},
                "rate_limits": null,
            },
        })
    );
    let body = lines.repeat((2 * 1024 * 1024) / lines.len() + 1);
    for i in 0..12 {
        let name = format!("rollout-2026-12-22T01-00-{i:02}-0000000{i:x}-1111-4111-8111-111111111111.jsonl");
        std::fs::write(day.join(name), &body).unwrap();
    }
}

async fn send_rpc<W: AsyncWrite + Unpin>(tx: &mut W, id: &str, method: &str, params: serde_json::Value) {
    Frame::json(
        FrameKind::RpcRequest,
        0,
        &RpcRequest {
            id: id.into(),
            method: method.into(),
            params,
        },
    )
    .unwrap()
    .write_to(tx)
    .await
    .unwrap();
}

async fn read_reply<R: AsyncRead + Unpin>(rx: &mut R, id: &str) -> RpcResponse {
    loop {
        let frame = Frame::read_from(rx).await.unwrap().unwrap();
        if frame.kind == FrameKind::RpcResponse {
            let resp: RpcResponse = serde_json::from_slice(&frame.payload).unwrap();
            if resp.id == id {
                return resp;
            }
        }
    }
}

struct Harness {
    dir: PathBuf,
    ipc: PathBuf,
    state: Arc<ServerState>,
    server: tokio::task::JoinHandle<()>,
}

impl Harness {
    async fn start(big_rollouts: bool) -> Self {
        let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
        let dir = PathBuf::from(format!("/tmp/fg-qconn-{short}"));
        std::fs::create_dir_all(&dir).unwrap();
        let sessions = dir.join("codex-home/sessions");
        if big_rollouts {
            seed_big_rollouts(&sessions);
        }
        let ipc = dir.join("server.sock");
        let state = ServerState::new(dir.join("state"), None);
        // Never the real `~/.codex` or statusline folder.
        state.set_agent_quota_store(Arc::new(AgentQuotaStore::with_dirs(
            dir.join("statusline"),
            Some(sessions),
        )));
        state.set_endpoints(Some(ipc.to_string_lossy().into_owned()), None, None);
        let (s, p) = (Arc::clone(&state), ipc.clone());
        let server = tokio::spawn(async move {
            let _ = serve_local_ipc(s, &p).await;
        });
        for _ in 0..200 {
            if ipc.exists() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        Self { dir, ipc, state, server }
    }

    fn stop(self) {
        self.state.shutdown_all();
        self.server.abort();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// What reached the client, in arrival order, after `agent.quota` and the frames sent right
/// behind it on the same connection.
struct Arrivals {
    stream_id: u32,
    sent: Instant,
    order: Vec<&'static str>,
    echoed: Vec<u8>,
    pong_ms: Option<f64>,
    quota_ms: Option<f64>,
}

impl Arrivals {
    fn new(stream_id: u32, sent: Instant) -> Self {
        Self { stream_id, sent, order: Vec::new(), echoed: Vec::new(), pong_ms: None, quota_ms: None }
    }

    fn index(&self, what: &str) -> Option<usize> {
        self.order.iter().position(|w| *w == what)
    }

    fn note_once(&mut self, what: &'static str) {
        if self.index(what).is_none() {
            self.order.push(what);
        }
    }

    /// Notes `frame`; the quota reply when it is that.
    fn note(&mut self, frame: &Frame) -> Option<RpcResponse> {
        match frame.kind {
            FrameKind::Pong if frame.stream_id == 9 => {
                self.pong_ms = Some(self.sent.elapsed().as_secs_f64() * 1000.0);
                self.note_once("pong");
            }
            FrameKind::BlockMeta if frame.stream_id == self.stream_id => {
                let meta: BlockMetaPayload = serde_json::from_slice(&frame.payload).unwrap();
                if meta.pty_size.as_ref().is_some_and(|s| s.cols == 101 && s.rows == 31) {
                    self.note_once("resize");
                }
            }
            FrameKind::PtyOutput if frame.stream_id == self.stream_id => {
                let (_, bytes) = frame.unpack_pty_output().unwrap();
                self.echoed.extend_from_slice(bytes);
                if String::from_utf8_lossy(&self.echoed).contains(MARKER) {
                    self.note_once("echo");
                }
            }
            FrameKind::RpcResponse => {
                let resp: RpcResponse = serde_json::from_slice(&frame.payload).unwrap();
                assert_eq!(frame.stream_id, 0, "the reply comes back on the request's stream");
                if resp.id == "quota" {
                    self.quota_ms = Some(self.sent.elapsed().as_secs_f64() * 1000.0);
                    self.note_once("quota");
                    return Some(resp);
                }
            }
            _ => {}
        }
        None
    }
}

/// A Ping, a keystroke and a resize sent on the same connection right after `agent.quota` are
/// handled while the quota read is still scanning: the pong, the typed text's echo and the new
/// size all reach the client before the quota reply, which still comes back, matched to its id.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ping_keystroke_and_resize_behind_agent_quota_do_not_wait_for_its_scan() {
    let h = Harness::start(true).await;
    let (mut rx, mut tx) = tokio::io::split(UnixStream::connect(&h.ipc).await.unwrap());

    send_rpc(
        &mut tx,
        "create",
        "session.create",
        json!({
            "label": "quota-connection",
            "cwd": h.dir.to_string_lossy(),
            "command": ["/bin/cat"],
            "cols": 80,
            "rows": 24,
        }),
    )
    .await;
    let created = read_reply(&mut rx, "create").await;
    assert!(created.ok, "session.create failed: {:?}", created.error);
    let block_id = created.result.unwrap()["windows"][0]["blocks"][0]["block_id"]
        .as_str()
        .unwrap()
        .to_string();

    let stream_id = 3;
    Frame::json(
        FrameKind::SubscribeBlock,
        0,
        &SubscribeBlockPayload {
            block_id: block_id.clone(),
            stream_id,
            format: SnapshotFormat::Ghostsnp,
        },
    )
    .unwrap()
    .write_to(&mut tx)
    .await
    .unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let frame = Frame::read_from(&mut rx).await.unwrap().unwrap();
            if frame.kind == FrameKind::SnapshotReady && frame.stream_id == stream_id {
                break;
            }
        }
    })
    .await
    .expect("the block's snapshot");

    // A lone ping, for scale.
    let lone = Instant::now();
    Frame::new(FrameKind::Ping, 8, b"lone".to_vec()).write_to(&mut tx).await.unwrap();
    loop {
        let frame = Frame::read_from(&mut rx).await.unwrap().unwrap();
        if frame.kind == FrameKind::Pong && frame.stream_id == 8 {
            break;
        }
    }
    let lone_ms = lone.elapsed().as_secs_f64() * 1000.0;

    // The quota query, then a keystroke, a resize and a ping, back to back.
    let sent = Instant::now();
    send_rpc(&mut tx, "quota", "agent.quota", json!({})).await;
    Frame::new(FrameKind::PtyInput, stream_id, format!("{MARKER}\n").into_bytes())
        .write_to(&mut tx)
        .await
        .unwrap();
    Frame::json(
        FrameKind::PtyResize,
        0,
        &PtyResizePayload {
            block_id: block_id.clone(),
            cols: 101,
            rows: 31,
            cell_width: 9,
            cell_height: 20,
        },
    )
    .unwrap()
    .write_to(&mut tx)
    .await
    .unwrap();
    Frame::new(FrameKind::Ping, 9, b"behind-quota".to_vec()).write_to(&mut tx).await.unwrap();

    let mut seen = Arrivals::new(stream_id, sent);
    let quota = tokio::time::timeout(Duration::from_secs(60), async {
        loop {
            let frame = Frame::read_from(&mut rx).await.unwrap().unwrap();
            if let Some(resp) = seen.note(&frame) {
                return resp;
            }
        }
    })
    .await
    .expect("the agent.quota reply");
    // What still comes after the reply, so a failure shows the whole order.
    let _ = tokio::time::timeout(Duration::from_secs(5), async {
        while ["pong", "resize", "echo"].iter().any(|w| seen.index(w).is_none()) {
            let frame = Frame::read_from(&mut rx).await.unwrap().unwrap();
            seen.note(&frame);
        }
    })
    .await;
    eprintln!(
        "lone ping {lone_ms:.2} ms; behind agent.quota: pong {:?} ms, quota reply {:?} ms; order {:?}",
        seen.pong_ms, seen.quota_ms, seen.order
    );

    assert!(quota.ok, "agent.quota failed: {:?}", quota.error);
    let result = quota.result.unwrap();
    assert!(result["quotas"].is_object(), "{result}");

    let quota_at = seen.index("quota").unwrap();
    for what in ["pong", "resize", "echo"] {
        let at = seen.index(what);
        assert!(
            at.is_some_and(|at| at < quota_at),
            "the {what} sent behind agent.quota waited for its scan: {:?}",
            seen.order
        );
    }
    // The resize was applied, not only announced.
    let snap = h.state.get_block(&block_id).unwrap().snapshot();
    assert_eq!((snap.cols, snap.rows), (101, 31));

    drop(tx);
    h.stop();
}

/// A machine whose permission check does not answer until the test lets it.
struct HeldMachine {
    released: Mutex<bool>,
    release: Condvar,
}

impl HeldMachine {
    fn let_go(&self) {
        *self.released.lock().unwrap() = true;
        self.release.notify_all();
    }
}

impl Probe for HeldMachine {
    fn platform(&self) -> &'static str {
        "macos"
    }
    fn supported(&self) -> bool {
        true
    }
    fn status(&self, _kind: Kind) -> Status {
        let held = self.released.lock().unwrap();
        // Bounded, so a server that waits for it on its message loop is not stuck for good.
        let _ = self.release.wait_timeout_while(held, Duration::from_secs(20), |released| !*released);
        Status::Denied
    }
    fn prompt(&self, _kind: Kind) -> bool {
        false
    }
    fn open(&self, _url: &str) -> bool {
        false
    }
    fn identity(&self) -> serde_json::Value {
        json!({})
    }
}

/// A ping sent right behind `server.permissions` on the same connection is answered while the
/// permission check still waits; the permissions reply follows once the check answers.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ping_behind_server_permissions_does_not_wait_for_its_check() {
    let h = Harness::start(false).await;
    let machine = Arc::new(HeldMachine {
        released: Mutex::new(false),
        release: Condvar::new(),
    });
    permissions_rpc::set_probe_for_tests(Some(machine.clone()));
    let (mut rx, mut tx) = tokio::io::split(UnixStream::connect(&h.ipc).await.unwrap());

    send_rpc(&mut tx, "perm", "server.permissions", json!({})).await;
    Frame::new(FrameKind::Ping, 9, b"behind-permissions".to_vec()).write_to(&mut tx).await.unwrap();
    let mut early_reply = false;
    let pong = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let frame = Frame::read_from(&mut rx).await.unwrap().unwrap();
            match frame.kind {
                FrameKind::Pong if frame.stream_id == 9 => return,
                FrameKind::RpcResponse => early_reply = true,
                _ => {}
            }
        }
    })
    .await;
    machine.let_go();
    assert!(pong.is_ok(), "the ping waited for the permission check");
    assert!(!early_reply, "the permissions reply came before the check answered");

    let reply = tokio::time::timeout(Duration::from_secs(10), read_reply(&mut rx, "perm"))
        .await
        .expect("the server.permissions reply");
    assert!(reply.ok, "server.permissions failed: {:?}", reply.error);
    assert_eq!(reply.result.unwrap()["permissions"]["accessibility"], "denied");

    permissions_rpc::set_probe_for_tests(None);
    drop(tx);
    h.stop();
}
