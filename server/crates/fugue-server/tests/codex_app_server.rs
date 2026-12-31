//! The hosted Codex/TRAE app-server (`codex_app_server.v1`) inside a scratch server: a Codex
//! started in a tab is attached to the server's endpoint (`--remote`, its token, its folder), the
//! proxy sees its thread, the block's activity follows the app-server's events (working → done,
//! blocked on an approval), a prompt and an approval answer sent through `app_server.*` reach the
//! app-server on the CLI's own connection (the CLI sees them live, never the server's ids), the
//! Feishu card shows the agent's message from those events, and a crashed app-server restarts.
//!
//! No real Codex runs: the app-server is this test binary started again as a small fake
//! (`fake_app_server`, gated by `FUGUE_FAKE_APP_SERVER`), the `codex` the tab starts is a stub
//! script that records its arguments and environment, and this test plays its terminal UI.
#![cfg(unix)]

use fugue_feishu::bridge::messenger::{FeishuMessenger, RecordingMessenger};
use fugue_feishu::bridge::sync::SyncTiming;
use fugue_feishu::bridge::sync::track_a::TrackASource;
use fugue_feishu::dual_track::TranscriptTurnKind;
use fugue_protocol::{FeishuConfigDto, RpcRequest};
use fugue_server::agent_quota::AgentQuotaStore;
use fugue_server::app_server::supervisor::Launch;
use fugue_server::app_server::transcript::AppServerTrackA;
use fugue_server::app_server::{Provider, TokenSubject};
use fugue_server::rpc::handle_rpc;
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

const OWNER: &str = "ou_7d8a6e6df7621556ce0d21922b676706";

// MARK: - The fake app-server

/// Runs as the app-server when this binary is started with `FUGUE_FAKE_APP_SERVER=1`.
#[test]
fn fake_app_server() {
    if std::env::var("FUGUE_FAKE_APP_SERVER").ok().as_deref() != Some("1") {
        return;
    }
    let args: Vec<String> = std::env::args().collect();
    let token_file = args.iter().position(|a| a == "--ws-token-file").map(|i| args[i + 1].clone()).expect("token file");
    let token = std::fs::read_to_string(token_file).unwrap().trim().to_string();
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        eprintln!("fake app-server\n  listening on: ws://{}", listener.local_addr().unwrap());
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let token = token.clone();
            tokio::spawn(async move {
                let check = move |req: &tokio_tungstenite::tungstenite::handshake::server::Request,
                                  resp: tokio_tungstenite::tungstenite::handshake::server::Response| {
                    let ok = req.headers().get("authorization").and_then(|v| v.to_str().ok()) == Some(&format!("Bearer {token}"));
                    if ok {
                        Ok(resp)
                    } else {
                        let mut r = tokio_tungstenite::tungstenite::handshake::server::ErrorResponse::new(None);
                        *r.status_mut() = tokio_tungstenite::tungstenite::http::StatusCode::UNAUTHORIZED;
                        Err(r)
                    }
                };
                let Ok(ws) = tokio_tungstenite::accept_hdr_async(stream, check).await else { return };
                fake_connection(ws).await;
            });
        }
    });
}

async fn fake_connection(ws: tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>) {
    let (mut tx, mut rx) = ws.split();
    let mut turn = 0;
    while let Some(Ok(Message::Text(text))) = rx.next().await {
        let msg: Value = serde_json::from_str(text.as_str()).unwrap();
        let id = msg.get("id").cloned();
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
        let params = msg.get("params").cloned().unwrap_or(Value::Null);
        macro_rules! send {
            ($v:expr) => {
                if tx.send(Message::text($v.to_string())).await.is_err() {
                    return;
                }
            };
        }
        match method {
            "initialize" => send!(json!({ "id": id, "result": { "userAgent": "fake" } })),
            "thread/start" => {
                let thread = json!({ "id": "th-1", "ephemeral": params["ephemeral"], "cwd": params["cwd"] });
                // The tier the thread runs on, as Codex answers it (null: the standard one).
                let tier = params.get("serviceTier").cloned().unwrap_or(Value::Null);
                send!(json!({ "id": id, "result": { "thread": thread, "model": "fake-model", "serviceTier": tier } }));
                send!(json!({ "method": "thread/started", "params": { "thread": thread } }));
            }
            // A long thread resumed as Codex 0.179 does it: no turns in the answer, pages for them.
            "thread/resume" => {
                send!(json!({ "id": id, "result": { "thread": { "id": "th-1", "name": "Long thread", "turns": [] }, "model": "fake-model" } }));
            }
            "thread/turns/list" => {
                let data: Vec<Value> = (1..=3).rev().map(|n| json!({ "id": format!("old-{n}"), "status": "completed", "items": [], "itemsView": "notLoaded" })).collect();
                send!(json!({ "id": id, "result": { "data": data, "nextCursor": null } }));
            }
            // One turn a page, the newest first; the first page takes a while.
            "thread/items/list" => {
                let n = params["cursor"].as_str().map(|c| c.parse::<u32>().unwrap()).unwrap_or(3);
                tokio::time::sleep(Duration::from_millis(if n == 3 { 1500 } else { 0 })).await;
                let old = format!("old-{n}");
                send!(json!({ "id": id, "result": {
                    "data": [
                        { "turnId": old, "item": { "type": "agentMessage", "id": format!("a{n}"), "text": format!("earlier answer {n}"), "phase": "final_answer" } },
                        { "turnId": old, "item": { "type": "userMessage", "id": format!("q{n}"), "content": [{ "type": "text", "text": format!("earlier question {n}") }] } }
                    ],
                    "nextCursor": if n > 1 { json!((n - 1).to_string()) } else { Value::Null } } }));
            }
            "turn/start" => {
                turn += 1;
                let tid = format!("tu-{turn}");
                let text = params["input"][0]["text"].as_str().unwrap_or("").to_string();
                if text == "crash" {
                    std::process::exit(3);
                }
                send!(json!({ "id": id, "result": { "turn": { "id": tid, "status": "inProgress" } } }));
                send!(json!({ "method": "turn/started", "params": { "threadId": "th-1", "turn": { "id": tid, "status": "inProgress", "items": [] } } }));
                send!(json!({ "method": "item/completed", "params": { "threadId": "th-1", "turnId": tid, "item": { "type": "userMessage", "id": format!("u{turn}"), "content": [{ "type": "text", "text": text }] } } }));
                if text == "wait for interrupt" {
                    continue;
                }
                if text.contains("approve") {
                    send!(json!({ "id": 100 + turn, "method": "item/commandExecution/requestApproval", "params": {
                        "threadId": "th-1", "turnId": tid, "itemId": "exec-1", "command": "touch approved.txt", "reason": "needs approval",
                        "availableDecisions": ["accept", "cancel"] } }));
                    // Wait for the answer.
                    loop {
                        let Some(Ok(Message::Text(answer))) = rx.next().await else { return };
                        let a: Value = serde_json::from_str(answer.as_str()).unwrap();
                        if a["id"] == json!(100 + turn) {
                            let decision = a["result"]["decision"].as_str().unwrap_or("?").to_string();
                            send!(json!({ "method": "serverRequest/resolved", "params": { "threadId": "th-1", "requestId": 100 + turn } }));
                            send!(json!({ "method": "item/completed", "params": { "threadId": "th-1", "turnId": tid, "item": { "type": "commandExecution", "id": "exec-1", "command": "touch approved.txt", "status": "completed", "aggregatedOutput": format!("decision={decision}"), "exitCode": 0 } } }));
                            break;
                        }
                    }
                }
                send!(json!({ "method": "item/agentMessage/delta", "params": { "threadId": "th-1", "turnId": tid, "itemId": format!("m{turn}"), "delta": "hi " } }));
                tokio::time::sleep(Duration::from_millis(if text.contains("slow") { 2500 } else { 300 })).await;
                // The turn's service tier, when it named one, in its answer.
                let tier = params.get("serviceTier").and_then(Value::as_str).map(|t| format!(" [tier {t}]")).unwrap_or_default();
                send!(json!({ "method": "item/completed", "params": { "threadId": "th-1", "turnId": tid, "item": { "type": "agentMessage", "id": format!("m{turn}"), "text": format!("hi from fake: {text}{tier}"), "phase": "final_answer" } } }));
                send!(json!({ "method": "turn/completed", "params": { "threadId": "th-1", "turn": { "id": tid, "status": "completed", "items": [] } } }));
            }
            // The account quota push Codex sends after a turn, at the asked percent.
            "fake/rateLimits" => {
                send!(json!({ "method": "account/rateLimits/updated", "params": { "rateLimits": {
                    "primary": { "usedPercent": params["usedPercent"], "windowDurationMins": 300, "resetsAt": 1_800_010_800 } } } }));
                send!(json!({ "id": id, "result": {} }));
            }
            "turn/steer" => {
                // What a steer carried, as a message the CLI sees.
                let tier = params.get("serviceTier").map(|t| t.to_string()).unwrap_or_else(|| "none".into());
                send!(json!({ "id": id, "result": { "turnId": params["expectedTurnId"] } }));
                send!(json!({ "method": "item/completed", "params": { "threadId": "th-1", "turnId": params["expectedTurnId"], "item": { "type": "agentMessage", "id": "steer", "text": format!("steered, tier {tier}"), "phase": "commentary" } } }));
            }
            _ => {
                if id.is_some() && !method.is_empty() {
                    send!(json!({ "id": id, "result": {} }));
                }
            }
        }
    }
}

// MARK: - Helpers

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

async fn rpc_blocking(state: &Arc<ServerState>, method: &'static str, params: Value) -> Value {
    let st = Arc::clone(state);
    tokio::task::spawn_blocking(move || rpc(&st, method, params)).await.unwrap()
}

fn fake_launch() -> Launch {
    Launch {
        program: std::env::current_exe().unwrap(),
        prefix_args: vec!["fake_app_server".into(), "--exact".into(), "--nocapture".into(), "--test-threads=1".into(), "--".into()],
        env: vec![("FUGUE_FAKE_APP_SERVER".into(), "1".into())],
    }
}

async fn wait_for<T>(what: &str, secs: u64, mut f: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// The test's stand-in for the CLI's terminal UI.
struct Tui {
    ws: Ws,
    seen: Vec<Value>,
}

impl Tui {
    async fn connect(url: &str, token: &str) -> anyhow::Result<Self> {
        let mut req = url.into_client_request()?;
        req.headers_mut().insert("authorization", format!("Bearer {token}").parse()?);
        let (ws, _) = tokio_tungstenite::connect_async(req).await?;
        Ok(Self { ws, seen: Vec::new() })
    }

    async fn send(&mut self, v: Value) {
        self.ws.send(Message::text(v.to_string())).await.unwrap();
    }

    /// Reads until a message matches, keeping everything read.
    async fn until(&mut self, what: &str, f: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let msg = tokio::time::timeout(left, self.ws.next()).await.unwrap_or_else(|_| panic!("TUI waited for {what}: {:?}", self.seen));
            let Some(Ok(Message::Text(text))) = msg else { panic!("TUI connection ended waiting for {what}") };
            let v: Value = serde_json::from_str(text.as_str()).unwrap();
            self.seen.push(v.clone());
            if f(&v) {
                return v;
            }
        }
    }
}

fn read_kv(path: &Path) -> Vec<String> {
    std::fs::read_to_string(path).unwrap_or_default().lines().map(String::from).collect()
}

fn scratch(name: &str) -> PathBuf {
    let short = &uuid::Uuid::new_v4().simple().to_string()[..8];
    let root = std::fs::canonicalize(std::env::temp_dir()).unwrap().join(format!("fg-{name}-{short}"));
    std::fs::create_dir_all(&root).unwrap();
    root
}

/// A `codex` that records its arguments and app-server variables, then becomes a process named
/// `codex` (`sleep` through a symlink of that name) reading raw input as Codex's terminal UI
/// does, so the server sees Codex running in the tab.
fn stub_codex(root: &Path) -> PathBuf {
    let bin = root.join("bin");
    let real = root.join("real");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&real).unwrap();
    std::os::unix::fs::symlink("/bin/sleep", real.join("codex")).unwrap();
    let stub = bin.join("codex");
    let out = root.join("codex-argv.txt");
    std::fs::write(
        &stub,
        format!(
            "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done > '{o}.tmp'\nprintf 'TOKEN=%s\\nURL=%s\\nPWD=%s\\n' \"$FUGUE_APP_SERVER_TOKEN\" \"$FUGUE_CODEX_APP_SERVER\" \"$PWD\" >> '{o}.tmp'\nmv '{o}.tmp' '{o}'\nstty -icanon -echo\nexec '{r}' 60\n",
            o = out.display(),
            r = real.join("codex").display()
        ),
    )
    .unwrap();
    std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
    stub
}

fn activity(state: &Arc<ServerState>, block_id: &str) -> Value {
    rpc(state, "block.activity", json!({ "block_id": block_id }))["activity"].clone()
}

// MARK: - Tests

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_codex_tab_runs_on_the_hosted_app_server_and_clients_act_on_its_thread() {
    let root = scratch("appserver");
    let stub = stub_codex(&root);
    let work = root.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    let version = rpc(&state, "server.version", json!({}));
    assert!(version["features"].as_array().unwrap().contains(&json!("codex_app_server.v1")));
    state.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "auto_bind_agent_panes": false })),
        ..FeishuConfigDto::default()
    });
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_sync_timing(SyncTiming { auto_bind_delay: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });

    // The tab's command is attached: `--remote <endpoint> --remote-auth-token-env … -C <cwd>`,
    // the user's arguments after them, the token in its environment.
    let session = rpc(
        &state,
        "session.create",
        json!({ "label": "Work", "cwd": work.to_string_lossy(), "command": [stub.to_string_lossy(), "say hi"], "cols": 100, "rows": 30 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let argv_file = root.join("codex-argv.txt");
    let lines = wait_for("the stub's record", 10, || Some(read_kv(&argv_file)).filter(|l| !l.is_empty())).await;
    let url = lines.iter().find_map(|l| l.strip_prefix("URL=")).unwrap().to_string();
    let token = lines.iter().find_map(|l| l.strip_prefix("TOKEN=")).unwrap().to_string();
    assert!(url.starts_with("ws://127.0.0.1:"), "{lines:?}");
    wait_for("the tab to run Codex", 10, || {
        let b = state.get_block(&block_id)?.snapshot();
        (b.agent.as_deref() == Some("codex")).then_some(())
    })
    .await;
    let work_s = work.to_string_lossy().to_string();
    assert_eq!(
        lines[..7],
        ["--remote", url.as_str(), "--remote-auth-token-env", "FUGUE_APP_SERVER_TOKEN", "-C", work_s.as_str(), "say hi"],
        "{lines:?}"
    );

    // A wrong token is refused.
    assert!(Tui::connect(&url, "fgas1.blk_nope.0123456789abcdef0123456789abcdef").await.is_err());

    // The CLI connects and starts its thread, leaving the folder out as a remote CLI does: the
    // proxy fills in the block's.
    let mut tui = Tui::connect(&url, &token).await.unwrap();
    tui.send(json!({ "id": "initialize", "method": "initialize", "params": { "clientInfo": { "name": "codex-tui" } } })).await;
    tui.until("initialize", |v| v["id"] == json!("initialize")).await;
    tui.send(json!({ "id": 1, "method": "thread/start", "params": { "cwd": null, "ephemeral": false } })).await;
    let started = tui.until("thread/start", |v| v["id"] == json!(1)).await;
    assert_eq!(started["result"]["thread"]["cwd"], json!(work_s));
    let status = wait_for("the block's thread", 10, || {
        let b = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
        (b["attached"] == json!(true)).then_some(b)
    })
    .await;
    assert_eq!(status["thread"]["thread_id"], json!("th-1"));

    // Bound to a Feishu topic.
    feishu.bind_block(&block_id, "oc_dm".into(), "om_root".into(), None).unwrap();

    // A prompt from a client goes in as `turn/start` on the CLI's connection; the CLI sees the
    // turn live, the block goes working then done from the events.
    let last_input = || state.feishu().web_terminal().bridge().block_last_user_input_ms(&block_id);
    let before = last_input();
    let sent = rpc_blocking(&state, "app_server.prompt", json!({ "block_id": block_id, "text": "say hi" })).await;
    assert!(last_input() > before);
    assert_eq!(sent["mode"], json!("start"));
    assert_eq!(sent["turn_id"], json!("tu-1"));
    tui.until("turn/started", |v| v["method"] == json!("turn/started")).await;
    let working = wait_for("working", 5, || {
        let a = activity(&state, &block_id);
        (a["phase"] == json!("working") || a["phase"] == json!("done")).then_some(a)
    })
    .await;
    assert_eq!(working["source"], json!("app_server"), "{working}");
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    wait_for("done", 5, || (activity(&state, &block_id)["phase"] == json!("done")).then_some(())).await;
    let transcript = rpc_blocking(&state, "block.transcript", json!({ "block_id": block_id })).await;
    assert_eq!(transcript["source"], json!("track_a_app_server"));
    assert!(transcript.to_string().contains("hi from fake: say hi"), "{transcript}");
    // The thread's id goes with it: a handoff to another agent names the conversation by it.
    assert_eq!(transcript["conversation_id"], json!("th-1"), "{transcript}");
    // Fugue Agents' view of it (the Web Shell's Deck mode): the same thread, steps with item ids.
    let deck = rpc_blocking(&state, "block.deck_transcript", json!({ "block_id": block_id })).await;
    assert_eq!(deck["source"], json!("track_a_app_server"), "{deck}");
    assert!(deck.get("viewport_tail").is_none(), "{deck}");
    let answer = deck["turns"].as_array().unwrap().iter().find(|t| t["kind"] == json!("assistant")).cloned().unwrap_or_default();
    assert!(answer["steps"].as_array().is_some_and(|s| s.iter().all(|s| s.get("itemID").is_some())), "{deck}");
    assert!(answer.to_string().contains("hi from fake: say hi"), "{deck}");

    // The Feishu card shows the agent's message from the events.
    let deadline = Instant::now() + Duration::from_secs(10);
    let mut cards = String::new();
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        cards = recorder.sent().iter().map(|s| format!("{s:?}")).collect();
        if cards.contains("hi from fake: say hi") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(cards.contains("hi from fake: say hi"), "{cards}");

    // An approval blocks the block with its command; the answer from a client is the response
    // the app-server waits for, and the CLI sees the request resolved.
    let st = Arc::clone(&state);
    let bid = block_id.clone();
    let prompt = tokio::task::spawn_blocking(move || rpc(&st, "app_server.prompt", json!({ "block_id": bid, "text": "please approve" })));
    tui.until("the approval request", |v| v["method"] == json!("item/commandExecution/requestApproval")).await;
    prompt.await.unwrap();
    let blocked = wait_for("blocked", 5, || {
        let a = activity(&state, &block_id);
        (a["phase"] == json!("blocked")).then_some(a)
    })
    .await;
    assert_eq!(blocked["blocked"]["kind"], json!("approval"), "{blocked}");
    assert_eq!(blocked["blocked"]["message"], json!("touch approved.txt"), "{blocked}");
    let view = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
    assert_eq!(view["thread"]["pending_requests"][0]["kind"], json!("command"));
    let before = last_input();
    tokio::time::sleep(Duration::from_millis(2)).await;
    let answered = rpc_blocking(&state, "app_server.respond", json!({ "block_id": block_id, "decision": "accept" })).await;
    assert!(last_input() > before);
    assert_eq!(answered["result"], json!({ "decision": "accept" }));
    tui.until("resolved", |v| v["method"] == json!("serverRequest/resolved")).await;
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    wait_for("done again", 5, || (activity(&state, &block_id)["phase"] == json!("done")).then_some(())).await;
    let view = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
    assert!(view.to_string().contains("decision=accept"), "{view}");
    // The server's own requests and their answers never reach the CLI.
    assert!(
        !tui.seen.iter().any(|v| v["id"].as_str().is_some_and(|id| id.starts_with("fugue-"))),
        "{:?}",
        tui.seen
    );

    // A reply in the Feishu topic goes in as a prompt to the thread, not as keystrokes; an
    // approval is answered from Feishu with the CLI's choice words.
    let text = |id: &str, body: &str| {
        json!({
            "schema": "2.0",
            "header": { "event_id": format!("ev-{id}"), "event_type": "im.message.receive_v1" },
            "event": { "sender": { "sender_id": { "open_id": OWNER }, "sender_type": "user" }, "message": {
                "message_id": format!("om-{id}"), "chat_id": "oc_dm", "chat_type": "p2p", "message_type": "text",
                "content": json!({ "text": body }).to_string(), "root_id": "om_root", "parent_id": "om_root"
            } }
        })
        .to_string()
    };
    feishu.handle_inbound_payload(text("1", "from feishu").as_bytes()).await;
    let user = tui.until("the Feishu prompt's turn", |v| v["method"] == json!("item/completed") && v["params"]["item"]["type"] == json!("userMessage")).await;
    assert_eq!(user["params"]["item"]["content"][0]["text"], json!("from feishu"));
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    feishu.handle_inbound_payload(text("2", "please approve from feishu").as_bytes()).await;
    tui.until("the approval request", |v| v["method"] == json!("item/commandExecution/requestApproval")).await;
    wait_for("blocked", 5, || (activity(&state, &block_id)["phase"] == json!("blocked")).then_some(())).await;
    feishu.handle_inbound_payload(text("3", "1").as_bytes()).await;
    tui.until("resolved", |v| v["method"] == json!("serverRequest/resolved")).await;
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    let view = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
    let turns = view["thread"]["turns"].as_array().unwrap();
    assert_eq!(turns.last().unwrap()["prompt"], json!("please approve from feishu"));
    assert!(turns.last().unwrap().to_string().contains("decision=accept"), "{view}");
    // Nothing was typed into the terminal.
    let screen = rpc(&state, "block.capture", json!({ "block_id": block_id }))["output"].as_str().unwrap_or_default().to_string();
    assert!(!screen.contains("from feishu"), "{screen}");

    // A crashed app-server is started again.
    tui.send(json!({ "id": 9, "method": "turn/start", "params": { "threadId": "th-1", "input": [{ "type": "text", "text": "crash" }] } })).await;
    drop(tui);
    wait_for("the restart", 15, || {
        let s = rpc(&state, "app_server.status", json!({}));
        let ep = s["endpoints"].as_array()?.iter().find(|e| e["provider"] == json!("codex"))?.clone();
        (ep["restarts"].as_u64() >= Some(1) && ep["running"] == json!(true)).then_some(())
    })
    .await;
    let mut again = Tui::connect(&url, &token).await.expect("reconnects after the restart");
    again.send(json!({ "id": "initialize", "method": "initialize", "params": {} })).await;
    again.until("initialize", |v| v["id"] == json!("initialize")).await;

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The model picker's speed (Codex's service tier): the thread's tier as the app-server reports
/// it, a prompt's `speed` sent as `serviceTier` on the new turn (never on a steer), and the
/// thread reporting the tier once the turn was taken.
/// After a server restart the CLI resumes its thread and pages the history for itself: the
/// conversation was empty in Fugue Agents, on the web page and for Feishu. The server reads the
/// turns too, the CLI sees nothing of it, and Feishu takes none of them for a new answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_thread_resumed_without_its_turns_still_shows_its_conversation() {
    let root = scratch("resumed");
    let stub = stub_codex(&root);
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    state.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    let session = rpc(&state, "session.create", json!({ "label": "Work", "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy()], "cols": 100, "rows": 30 }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let argv_file = root.join("codex-argv.txt");
    let lines = wait_for("the stub's record", 10, || Some(read_kv(&argv_file)).filter(|l| !l.is_empty())).await;
    let url = lines.iter().find_map(|l| l.strip_prefix("URL=")).unwrap().to_string();
    let token = lines.iter().find_map(|l| l.strip_prefix("TOKEN=")).unwrap().to_string();

    let mut tui = Tui::connect(&url, &token).await.unwrap();
    tui.send(json!({ "id": 1, "method": "thread/resume", "params": { "threadId": "th-1", "excludeTurns": true } })).await;
    tui.until("thread/resume", |v| v["id"] == json!(1)).await;
    wait_for("the block's thread", 10, || state.app_server().is_attached(&block_id).then_some(())).await;
    // While the turns are on their way there is nothing to read, not an empty conversation.
    let track_a = AppServerTrackA::new(&state);
    let block = state.get_block(&block_id).unwrap().snapshot();
    assert!(state.app_server().tracker(&block_id).unwrap().history_pending());
    assert!(track_a.read(&block, false).is_none());

    wait_for("the earlier turns", 10, || (!state.app_server().tracker(&block_id)?.history_pending()).then_some(())).await;
    for method in ["block.transcript", "block.deck_transcript"] {
        let transcript = rpc_blocking(&state, method, json!({ "block_id": block_id })).await;
        let text = transcript["turns"].to_string();
        let at = |s: &str| text.find(s).unwrap_or_else(|| panic!("{method}: no {s:?} in {text}"));
        assert!(at("earlier question 1") < at("earlier answer 1") && at("earlier answer 1") < at("earlier question 3"), "{text}");
        assert!(at("earlier question 3") < at("earlier answer 3"), "{text}");
    }
    let reading = track_a.read(&block, false).expect("readable now");
    assert_eq!(reading.turns.unwrap().iter().filter(|t| t.kind == TranscriptTurnKind::User).count(), 3);
    assert_eq!(activity(&state, &block_id)["phase"], json!("idle"), "history is not a fresh done");

    // The next turn follows them, and the CLI never saw an answer that was not its own.
    tui.send(json!({ "id": 2, "method": "turn/start", "params": { "threadId": "th-1", "input": [{ "type": "text", "text": "go on" }] } })).await;
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    let tracker = state.app_server().tracker(&block_id).unwrap();
    assert_eq!(tracker.turns().iter().map(|t| t.id.as_str()).collect::<Vec<_>>(), ["old-1", "old-2", "old-3", "tu-1"]);
    assert!(tui.seen.iter().all(|v| v.get("method").is_some() || v["id"].is_number()), "{:?}", tui.seen);
    state.shutdown_all();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_picked_speed_goes_with_new_turns_and_the_thread_reports_it() {
    let root = scratch("appserver-speed");
    let stub = stub_codex(&root);
    let work = root.join("work");
    std::fs::create_dir_all(&work).unwrap();
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    state.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    let session = rpc(&state, "session.create", json!({ "cwd": work.to_string_lossy(), "command": [stub.to_string_lossy()], "cols": 100, "rows": 30 }));
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let lines = wait_for("the stub's record", 10, || Some(read_kv(&root.join("codex-argv.txt"))).filter(|l| !l.is_empty())).await;
    let url = lines.iter().find_map(|l| l.strip_prefix("URL=")).unwrap().to_string();
    let token = lines.iter().find_map(|l| l.strip_prefix("TOKEN=")).unwrap().to_string();
    let tier = |state: &Arc<ServerState>| rpc(state, "app_server.block", json!({ "block_id": block_id }))["thread"]["service_tier"].clone();

    // The CLI starts its thread on Fast (`-c service_tier=…` from the launch): the thread says so.
    let mut tui = Tui::connect(&url, &token).await.unwrap();
    tui.send(json!({ "id": "initialize", "method": "initialize", "params": {} })).await;
    tui.until("initialize", |v| v["id"] == json!("initialize")).await;
    tui.send(json!({ "id": 1, "method": "thread/start", "params": { "cwd": null, "ephemeral": false, "serviceTier": "priority" } })).await;
    tui.until("thread/start", |v| v["id"] == json!(1)).await;
    wait_for("the thread's tier", 10, || (tier(&state) == json!("priority")).then_some(())).await;

    // Standard picked: the next turn asks for it, and the thread reports it once taken.
    rpc_blocking(&state, "app_server.prompt", json!({ "block_id": block_id, "text": "standard now", "speed": "default" })).await;
    let done = tui.until("the answer", |v| v["method"] == json!("item/completed") && v["params"]["item"]["type"] == json!("agentMessage")).await;
    assert_eq!(done["params"]["item"]["text"], json!("hi from fake: standard now [tier default]"));
    assert_eq!(tier(&state), json!("default"));
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;

    // No speed: the turn names none, the thread keeps its tier.
    rpc_blocking(&state, "app_server.prompt", json!({ "block_id": block_id, "text": "as before" })).await;
    let done = tui.until("the answer", |v| v["method"] == json!("item/completed") && v["params"]["item"]["type"] == json!("agentMessage")).await;
    assert_eq!(done["params"]["item"]["text"], json!("hi from fake: as before"));
    tui.until("turn/completed", |v| v["method"] == json!("turn/completed")).await;
    assert_eq!(tier(&state), json!("default"));

    // Fast picked while a turn runs: a steer goes into that turn and carries no tier.
    rpc_blocking(&state, "app_server.prompt", json!({ "block_id": block_id, "text": "slow work", "speed": "priority" })).await;
    wait_for("the running turn", 5, || {
        let b = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
        b["thread"]["active_turn_id"].as_str().map(String::from)
    })
    .await;
    let last_input = || state.feishu().web_terminal().bridge().block_last_user_input_ms(&block_id);
    let before = last_input();
    tokio::time::sleep(Duration::from_millis(2)).await;
    let steered = rpc_blocking(&state, "app_server.prompt", json!({ "block_id": block_id, "text": "and this", "mode": "auto", "speed": "priority" })).await;
    assert_eq!(steered["mode"], json!("steer"));
    assert!(last_input() > before);
    let note = tui.until("the steer", |v| v["method"] == json!("item/completed") && v["params"]["item"]["id"] == json!("steer")).await;
    assert_eq!(note["params"]["item"]["text"], json!("steered, tier none"));
    assert_eq!(tier(&state), json!("priority"));
    // Web Deck uses the routing bridge directly. It must record intent before
    // the proxy applies any activity reports, just like the RPC above.
    let before = last_input();
    tokio::time::sleep(Duration::from_millis(2)).await;
    let web = Arc::clone(state.feishu().web_terminal().bridge());
    let bid = block_id.clone();
    tokio::task::spawn_blocking(move || {
        web.app_server_prompt_with(&bid, &json!({ "text":"wait for interrupt", "mode":"start" })).unwrap();
    }).await.unwrap();
    assert!(last_input() > before);
    wait_for("the interruptible turn", 5, || {
        let b = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
        b["thread"]["active_turn_id"].as_str().map(String::from)
    }).await;
    let before = last_input();
    tokio::time::sleep(Duration::from_millis(2)).await;
    rpc_blocking(&state, "app_server.interrupt", json!({ "block_id": block_id })).await;
    assert!(last_input() > before);
    // A tier that is no word is refused before anything is sent.
    let bad = handle_rpc(&state, RpcRequest { id: "t".into(), method: "app_server.prompt".into(), params: json!({ "block_id": block_id, "text": "x", "speed": "fast; rm" }) });
    assert!(!bad.ok);

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// Two hosted Codex app-servers, the default home's and another `CODEX_HOME`'s, each pushing its
/// account's quota: only the default home's reaches the default quota, whatever the order.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn quota_pushes_from_another_codex_home_leave_the_default_quota() {
    let root = scratch("appserver-homes");
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    let hub = state.app_server();
    hub.set_launch_override(Provider::Codex, Some(fake_launch()));
    state.set_agent_quota_store(Arc::new(AgentQuotaStore::with_dirs(root.join("statusline"), Some(root.join("home/.codex/sessions")))));
    let token = hub.token_for(&TokenSubject::Client);
    let default_url = hub.url_for(Provider::Codex, None).unwrap();
    let other_url = hub.url_for(Provider::Codex, Some(root.join("other-codex"))).unwrap();
    assert_ne!(default_url, other_url);
    let mut default_tui = Tui::connect(&default_url, &token).await.unwrap();
    let mut other_tui = Tui::connect(&other_url, &token).await.unwrap();
    // The proxy records a push before the CLI gets it.
    async fn report(tui: &mut Tui, percent: f64) {
        tui.send(json!({ "id": "rl", "method": "fake/rateLimits", "params": { "usedPercent": percent } })).await;
        tui.until("the quota push", |v| v["method"] == json!("account/rateLimits/updated") && v["params"]["rateLimits"]["primary"]["usedPercent"] == json!(percent)).await;
    }
    let percent = |state: &Arc<ServerState>| rpc(state, "agent.quota", json!({ "agents": ["codex"] }))["quotas"]["codex"]["windows"][0]["used_percent"].clone();

    report(&mut default_tui, 12.0).await;
    assert_eq!(percent(&state), json!(12.0));
    report(&mut other_tui, 91.0).await;
    assert_eq!(percent(&state), json!(12.0), "another CODEX_HOME's push");
    report(&mut default_tui, 12.0).await;
    report(&mut other_tui, 91.0).await;
    assert_eq!(percent(&state), json!(12.0), "another CODEX_HOME's push, again");

    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn hosting_off_leaves_the_command_as_typed() {
    let root = scratch("appserver-off");
    let stub = stub_codex(&root);
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_app_server": false, "allow_lan": false, "http_port": 0 }));
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy(), "hello"] }));
    assert!(session["windows"][0]["blocks"][0]["block_id"].is_string());
    let lines = wait_for("the stub's record", 10, || Some(read_kv(&root.join("codex-argv.txt"))).filter(|l| !l.is_empty())).await;
    assert_eq!(lines[0], "hello", "{lines:?}");
    assert!(lines.contains(&"TOKEN=".to_string()), "{lines:?}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn default_config_leaves_codex_command_unattached() {
    let root = scratch("appserver-default-codex");
    let stub = stub_codex(&root);
    let state = ServerState::new(root.join("state"), None);
    let session = rpc(&state, "session.create", json!({ "cwd": root.to_string_lossy(), "command": [stub.to_string_lossy(), "hello"] }));
    assert!(session["windows"][0]["blocks"][0]["block_id"].is_string());
    let lines = wait_for("the stub's record", 10, || Some(read_kv(&root.join("codex-argv.txt"))).filter(|l| !l.is_empty())).await;
    assert_eq!(lines[0], "hello", "{lines:?}");
    assert!(lines.contains(&"URL=".to_string()), "no FUGUE_CODEX_APP_SERVER injected by default: {lines:?}");
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}

/// The same with the real Codex CLI on this machine (its inherited environment and account), in
/// a scratch folder: run with `FUGUE_REAL_CODEX_E2E=1 cargo test -p fugue-server --test
/// codex_app_server real_codex -- --ignored`. The tab runs `codex "<prompt>"`, the server hosts
/// the real app-server, the block goes done from its events and the bound Feishu topic's card
/// (a recording messenger) shows Codex's answer.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore = "runs the real Codex CLI and uses its account"]
async fn real_codex_answers_into_the_feishu_card() {
    if std::env::var("FUGUE_REAL_CODEX_E2E").ok().as_deref() != Some("1") {
        return;
    }
    let root = scratch("appserver-real");
    let work = root.join("work");
    std::fs::create_dir_all(&work).unwrap();
    // Trust the scratch folder for this app-server only (nothing is written to Codex's config).
    let trust = format!("projects={{\"{}\"={{trust_level=\"trusted\"}}}}", work.display());
    std::env::set_var("FUGUE_APP_SERVER_ARGS_JSON", serde_json::to_string(&vec!["-c".to_string(), trust]).unwrap());
    let state = ServerState::new(root.join("state"), None);
    rpc(&state, "server.set_config", json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }));
    let feishu = Arc::clone(state.feishu());
    feishu.replace_config_quietly(FeishuConfigDto {
        enabled: true,
        app_id: "cli_test".into(),
        app_secret: "secret".into(),
        receive_id: OWNER.into(),
        receive_id_type: "open_id".into(),
        owner_open_id: OWNER.into(),
        language: Some("en".into()),
        bridge: Some(json!({ "auto_bind_agent_panes": false })),
        ..FeishuConfigDto::default()
    });
    let recorder = RecordingMessenger::new();
    feishu.set_messenger(Arc::clone(&recorder) as Arc<dyn FeishuMessenger>);
    feishu.set_sync_timing(SyncTiming { auto_bind_delay: 0.0, min_patch_interval: 0.0, ..SyncTiming::default() });
    let session = rpc(
        &state,
        "session.create",
        json!({ "cwd": work.to_string_lossy(), "command": ["codex", "Spell the word kiwi backwards in uppercase letters and reply with only that word."], "cols": 120, "rows": 40 }),
    );
    let block_id = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    feishu.bind_block(&block_id, "oc_dm".into(), "om_root".into(), None).unwrap();
    let mut phases: Vec<String> = Vec::new();
    wait_for("Codex's answer", 120, || {
        let p = activity(&state, &block_id)["phase"].as_str().unwrap_or("").to_string();
        if phases.last() != Some(&p) {
            phases.push(p.clone());
        }
        (p == "done").then_some(())
    })
    .await;
    eprintln!("phases: {phases:?}");
    let view = rpc(&state, "app_server.block", json!({ "block_id": block_id }));
    let answer = view["thread"]["turns"].as_array().and_then(|t| t.last()).map(|t| t.to_string()).unwrap_or_default();
    assert!(answer.contains("IWIK"), "{view}");
    let deadline = Instant::now() + Duration::from_secs(20);
    let mut cards = String::new();
    while Instant::now() < deadline {
        feishu.sync_tick().await;
        cards = recorder.sent().iter().map(|s| format!("{s:?}")).collect();
        if cards.contains("IWIK") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
    }
    assert!(cards.contains("IWIK"), "{cards}");
    eprintln!("card: {}", &cards[cards.find("IWIK").unwrap().saturating_sub(300)..][..400.min(cards.len())]);
    state.shutdown_all();
    let _ = std::fs::remove_dir_all(&root);
}
