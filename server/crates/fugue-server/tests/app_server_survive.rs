//! Hosted app-servers that outlive their server (`app_server/keeper.rs`): a turn running in the
//! app-server keeps running across a restart that keeps the terminals, a relaunch in place
//! (SIGUSR2) and a SIGKILL of the server; the CLI reconnecting through the proxy meets the same
//! app-server and gets the turn's later events. A real stop ends it, and an app-server no server
//! comes back for ends after the orphan timeout.
//!
//! No real Codex runs: the app-server is this test binary started again as a fake
//! (`fake_app_server`, gated by `FUGUE_FAKE_LONG_APP_SERVER`) whose turns run on their own, apart
//! from any connection, and report the fake's pid.
#![cfg(unix)]

mod holder_support;

use fugue_server::app_server::keeper::KeeperConfig;
use fugue_server::app_server::supervisor::Launch;
use fugue_server::app_server::{Provider, TokenSubject};
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use futures_util::{SinkExt, StreamExt};
use holder_support::*;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message;

// MARK: - The fake app-server

/// Runs as the app-server when this binary is started with `FUGUE_FAKE_LONG_APP_SERVER=1`.
#[test]
fn fake_app_server() {
    if std::env::var("FUGUE_FAKE_LONG_APP_SERVER").ok().as_deref() != Some("1") {
        return;
    }
    let args: Vec<String> = std::env::args().collect();
    let token_file = args.iter().position(|a| a == "--ws-token-file").map(|i| args[i + 1].clone()).expect("token file");
    let token = std::fs::read_to_string(token_file).unwrap().trim().to_string();
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async move {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        eprintln!("fake long app-server\n  listening on: ws://{}", listener.local_addr().unwrap());
        let subscribers: Arc<Mutex<Vec<tokio::sync::mpsc::UnboundedSender<String>>>> = Arc::default();
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let (token, subscribers) = (token.clone(), Arc::clone(&subscribers));
            tokio::spawn(async move {
                let check = move |req: &tokio_tungstenite::tungstenite::handshake::server::Request,
                                  resp: tokio_tungstenite::tungstenite::handshake::server::Response| {
                    if req.headers().get("authorization").and_then(|v| v.to_str().ok()) == Some(&format!("Bearer {token}")) {
                        Ok(resp)
                    } else {
                        let mut r = tokio_tungstenite::tungstenite::handshake::server::ErrorResponse::new(None);
                        *r.status_mut() = tokio_tungstenite::tungstenite::http::StatusCode::UNAUTHORIZED;
                        Err(r)
                    }
                };
                let Ok(ws) = tokio_tungstenite::accept_hdr_async(stream, check).await else { return };
                fake_connection(ws, subscribers).await;
            });
        }
    });
}

/// One connection: `initialize` (with the fake's pid), `thread/start` / `thread/resume` (the
/// connection then hears the thread's events), `turn/start "long N"` (a turn of N ticks, 250 ms
/// apart, run by the fake itself: it goes on whoever is connected).
async fn fake_connection(
    ws: tokio_tungstenite::WebSocketStream<tokio::net::TcpStream>,
    subscribers: Arc<Mutex<Vec<tokio::sync::mpsc::UnboundedSender<String>>>>,
) {
    let (mut sink, mut stream) = ws.split();
    let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<String>();
    let writer = tokio::spawn(async move {
        while let Some(text) = rx.recv().await {
            if sink.send(Message::text(text)).await.is_err() {
                break;
            }
        }
    });
    let pid = std::process::id();
    while let Some(Ok(Message::Text(text))) = stream.next().await {
        let msg: Value = serde_json::from_str(text.as_str()).unwrap();
        let id = msg.get("id").cloned();
        let method = msg.get("method").and_then(Value::as_str).unwrap_or("").to_string();
        let params = msg.get("params").cloned().unwrap_or(Value::Null);
        let reply = |result: Value| json!({ "id": id, "result": result }).to_string();
        match method.as_str() {
            "initialize" => {
                let _ = tx.send(reply(json!({ "userAgent": "fake-long", "pid": pid })));
            }
            "thread/start" | "thread/resume" => {
                let thread = params.get("threadId").and_then(Value::as_str).unwrap_or("th-1").to_string();
                let _ = tx.send(reply(json!({ "thread": { "id": thread }, "pid": pid })));
                subscribers.lock().unwrap().push(tx.clone());
            }
            "turn/start" => {
                let text = params["input"][0]["text"].as_str().unwrap_or("").to_string();
                let ticks: u32 = text.strip_prefix("long ").and_then(|n| n.trim().parse().ok()).unwrap_or(40);
                let _ = tx.send(reply(json!({ "turn": { "id": "tu-1", "status": "inProgress" } })));
                let subscribers = Arc::clone(&subscribers);
                tokio::spawn(async move {
                    let broadcast = |v: Value| {
                        let text = v.to_string();
                        subscribers.lock().unwrap().retain(|s| s.send(text.clone()).is_ok());
                    };
                    broadcast(json!({ "method": "turn/started", "params": { "threadId": "th-1", "turn": { "id": "tu-1", "status": "inProgress", "items": [] } } }));
                    for i in 1..=ticks {
                        broadcast(json!({ "method": "item/agentMessage/delta", "params": { "threadId": "th-1", "turnId": "tu-1", "itemId": "m1", "delta": format!("tick {i} pid {pid} ") } }));
                        tokio::time::sleep(Duration::from_millis(250)).await;
                    }
                    broadcast(json!({ "method": "turn/completed", "params": { "threadId": "th-1", "turn": { "id": "tu-1", "status": "completed", "items": [] } } }));
                });
            }
            _ => {
                if id.is_some() && !method.is_empty() {
                    let _ = tx.send(reply(json!({})));
                }
            }
        }
    }
    writer.abort();
}

fn fake_launch() -> Launch {
    Launch {
        program: std::env::current_exe().unwrap(),
        prefix_args: vec!["fake_app_server".into(), "--exact".into(), "--nocapture".into(), "--test-threads=1".into(), "--".into()],
        env: vec![("FUGUE_FAKE_LONG_APP_SERVER".into(), "1".into())],
    }
}

// MARK: - The CLI's stand-in

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

struct Tui {
    ws: Ws,
    next_id: u64,
}

impl Tui {
    /// Connects as a CLI reconnecting does: again every 200 ms until the proxy takes it.
    async fn connect(url: &str, token: &str) -> Self {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            let mut req = url.into_client_request().unwrap();
            req.headers_mut().insert("authorization", format!("Bearer {token}").parse().unwrap());
            match tokio_tungstenite::connect_async(req).await {
                Ok((ws, _)) => return Self { ws, next_id: 1 },
                Err(err) => assert!(Instant::now() < deadline, "the proxy never took the connection: {err}"),
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    }

    async fn call(&mut self, method: &str, params: Value) -> Value {
        let id = self.next_id;
        self.next_id += 1;
        self.ws.send(Message::text(json!({ "id": id, "method": method, "params": params }).to_string())).await.unwrap();
        self.until(method, |v| v["id"] == json!(id)).await["result"].clone()
    }

    async fn until(&mut self, what: &str, f: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            let msg = tokio::time::timeout(left, self.ws.next()).await.unwrap_or_else(|_| panic!("waited for {what}"));
            let Some(Ok(Message::Text(text))) = msg else { panic!("the connection ended waiting for {what}") };
            let v: Value = serde_json::from_str(text.as_str()).unwrap();
            if f(&v) {
                return v;
            }
        }
    }

    /// The next tick's number and the pid that sent it.
    async fn tick(&mut self) -> (u32, u32) {
        let v = self.until("a tick", |v| v["method"] == json!("item/agentMessage/delta")).await;
        let delta = v["params"]["delta"].as_str().unwrap().to_string();
        let words: Vec<&str> = delta.split_whitespace().collect();
        (words[1].parse().unwrap(), words[3].parse().unwrap())
    }

    /// `initialize`, then the thread started (`start`) or resumed; the app-server's pid.
    async fn open(&mut self, start: bool) -> u32 {
        let init = self.call("initialize", json!({ "clientInfo": { "name": "codex-tui" } })).await;
        if start {
            self.call("thread/start", json!({ "cwd": null, "ephemeral": false })).await;
        } else {
            self.call("thread/resume", json!({ "threadId": "th-1" })).await;
        }
        init["pid"].as_u64().unwrap() as u32
    }
}

fn keeper(orphan: Duration) -> KeeperConfig {
    let mut config = KeeperConfig::new(server_exe());
    config.orphan_timeout = orphan;
    config
}

fn codex_status(state: &Arc<ServerState>) -> Value {
    let status = state.app_server().status_json();
    status["endpoints"].as_array().unwrap().iter().find(|e| e["provider"] == json!("codex")).cloned().unwrap_or(Value::Null)
}

// MARK: - In process: a restart that keeps the terminals

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_turn_keeps_running_across_a_restart_that_keeps_the_terminals() {
    let scratch = Scratch::new("ask");
    let dir = scratch.dir.clone();
    let first = ServerState::new(dir.clone(), None);
    first.init_server_config(CliOverrides::default()).unwrap();
    first
        .update_server_config(&json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    hub.set_keeper(Some(keeper(Duration::from_secs(120))));
    hub.set_launch_override(Provider::Codex, Some(fake_launch()));
    let url = hub.url_for(Provider::Codex, None).expect("hosting on");
    let token = hub.token_for(&TokenSubject::Block("block:SURVIVE".into()));

    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    tui.call("turn/start", json!({ "threadId": "th-1", "input": [{ "type": "text", "text": "long 60" }] })).await;
    let (mut last, from) = tui.tick().await;
    assert_eq!(from, pid);
    while last < 3 {
        last = tui.tick().await.0;
    }
    let status = codex_status(&first);
    let keeper_pid = status["keeper_pid"].as_i64().expect("run by a keeper") as i32;
    assert_eq!(status["pid"], json!(pid));
    drop(tui);

    // The restart: the handoff, then this server lets go (the keeper hears Detach).
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(hub);
    drop(first);
    std::thread::sleep(Duration::from_millis(300));
    assert!(alive(pid as i32) && alive(keeper_pid), "the app-server and its keeper run on");

    let second = ServerState::new(dir.clone(), None);
    second.restore_terminals();
    second.init_server_config(CliOverrides::default()).unwrap();
    second.app_server().set_keeper(Some(keeper(Duration::from_secs(120))));
    second.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    assert!(second.rebind_app_server_endpoints() >= 1);
    let status = codex_status(&second);
    assert_eq!((status["pid"].clone(), status["keeper_pid"].clone()), (json!(pid), json!(keeper_pid)), "adopted: {status}");

    // The CLI reconnects through the proxy, meets the same app-server, and its turn goes on.
    let mut tui = Tui::connect(&url, &token).await;
    assert_eq!(tui.open(false).await, pid, "the same app-server");
    let (tick, from) = tui.tick().await;
    assert!(tick > last && from == pid, "tick {tick} after {last}");
    tui.until("the turn's end", |v| v["method"] == json!("turn/completed")).await;

    // A real stop ends it.
    second.shutdown_all();
    assert!(wait_gone(pid as i32, Duration::from_secs(8)), "a real stop ends the app-server");
    assert!(wait_gone(keeper_pid, Duration::from_secs(5)), "and its keeper");
    scratch.assert_no_strays(Duration::from_secs(3));
    let leftovers: Vec<String> = std::fs::read_dir(dir.join("app-server"))
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.contains(".keeper."))
        .collect();
    assert!(leftovers.is_empty(), "the keeper removed its record and socket: {leftovers:?}");
}

/// An upgrade from a server before the Codex switch: its config has no `codex_hosted_app_server`,
/// so new Codex sessions start direct, but the CLI of a handed-over terminal still points at the
/// old endpoint. It reconnects there to the same app-server, hears the rest of the turn it had
/// running, and no turn starts again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_running_turn_goes_on_after_an_upgrade_from_a_config_without_the_codex_switch() {
    let scratch = Scratch::new("asup");
    let dir = scratch.dir.clone();
    let first = ServerState::new(dir.clone(), None);
    first.init_server_config(CliOverrides::default()).unwrap();
    first
        .update_server_config(&json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    hub.set_keeper(Some(keeper(Duration::from_secs(120))));
    hub.set_launch_override(Provider::Codex, Some(fake_launch()));
    let url = hub.url_for(Provider::Codex, None).expect("hosting on");
    let token = hub.token_for(&TokenSubject::Block("block:UPGRADE".into()));
    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    tui.call("turn/start", json!({ "threadId": "th-1", "input": [{ "type": "text", "text": "long 40" }] })).await;
    let mut last = tui.tick().await.0;
    while last < 3 {
        last = tui.tick().await.0;
    }
    drop(tui);
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(hub);
    drop(first);
    std::thread::sleep(Duration::from_millis(300));
    // The config as a server before the switch wrote it.
    let config = find_file(&dir, "server-config.json");
    let mut saved: Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    saved.as_object_mut().unwrap().remove("codex_hosted_app_server");
    std::fs::write(&config, saved.to_string()).unwrap();

    let second = ServerState::new(dir.clone(), None);
    second.restore_terminals();
    second.init_server_config(CliOverrides::default()).unwrap();
    second.app_server().set_keeper(Some(keeper(Duration::from_secs(120))));
    second.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    assert!(!second.app_server().enabled_for(Provider::Codex), "new Codex sessions start direct");
    assert!(second.rebind_app_server_endpoints() >= 1);
    assert_eq!(codex_status(&second)["pid"], json!(pid), "the running app-server adopted");

    let mut tui = Tui::connect(&url, &token).await;
    assert_eq!(tui.open(false).await, pid, "the same app-server, not a new one");
    let mut seen = last;
    loop {
        let v = tui
            .until("the turn going on", |v| v["method"] == json!("item/agentMessage/delta") || v["method"] == json!("turn/completed"))
            .await;
        if v["method"] == json!("turn/completed") {
            break;
        }
        let delta = v["params"]["delta"].as_str().unwrap().to_string();
        let tick: u32 = delta.split_whitespace().nth(1).unwrap().parse().unwrap();
        assert!(tick > seen, "the same turn goes on ({tick} after {seen}), it did not start again");
        seen = tick;
    }
    assert!(seen > last, "heard the rest of the turn");
    second.shutdown_all();
    assert!(wait_gone(pid as i32, Duration::from_secs(8)), "a real stop ends the app-server");
    scratch.assert_no_strays(Duration::from_secs(3));
}

/// A restart that keeps the terminals, begun while an endpoint is kept only for them: the check
/// for unused endpoints may run then (the registry empties as the terminals are let go), and it
/// must not end the app-server the next server serves on. The check runs here at that very
/// moment, between the hand-off and the stop, as the one the server schedules would.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_restart_keeps_the_app_server_of_an_endpoint_kept_for_terminals() {
    let scratch = Scratch::new("asrk");
    let dir = scratch.dir.clone();
    let first = ServerState::new(dir.clone(), None);
    first.init_server_config(CliOverrides::default()).unwrap();
    first
        .update_server_config(&json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    hub.set_keeper(Some(keeper(Duration::from_secs(120))));
    hub.set_launch_override(Provider::Codex, Some(fake_launch()));
    let url = hub.url_for(Provider::Codex, None).expect("hosting on");
    let token = hub.token_for(&TokenSubject::Block("block:KEPT".into()));
    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    tui.call("turn/start", json!({ "threadId": "th-1", "input": [{ "type": "text", "text": "long 60" }] })).await;
    let mut last = tui.tick().await.0;
    while last < 2 {
        last = tui.tick().await.0;
    }
    drop(tui);
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(hub);
    drop(first);
    std::thread::sleep(Duration::from_millis(300));
    let config = find_file(&dir, "server-config.json");
    let mut saved: Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    saved.as_object_mut().unwrap().remove("codex_hosted_app_server");
    std::fs::write(&config, saved.to_string()).unwrap();

    let second = taking_over(&dir);
    assert!(second.rebind_app_server_endpoints() >= 1);
    assert!(second.app_server().keeps_endpoints_for_terminals(), "Codex's endpoint is kept only for terminals");
    assert_eq!(codex_status(&second)["pid"], json!(pid));

    second.hand_off().unwrap();
    let retired = second.retire_unused_app_server_endpoints(|key, url| second.app_server_endpoint_in_use(key, url));
    assert_eq!(retired, 0, "nothing is retired once the restart began");
    second.shutdown_keep_terminals();
    drop(second);
    std::thread::sleep(Duration::from_millis(300));
    assert!(!wait_gone(pid as i32, Duration::from_millis(500)), "the app-server runs on");

    let third = taking_over(&dir);
    assert!(third.rebind_app_server_endpoints() >= 1);
    assert_eq!(codex_status(&third)["pid"], json!(pid), "the running app-server adopted again");
    let mut tui = Tui::connect(&url, &token).await;
    assert_eq!(tui.open(false).await, pid, "the same app-server, not a new one");
    let v = tui
        .until("the turn going on", |v| v["method"] == json!("item/agentMessage/delta") || v["method"] == json!("turn/completed"))
        .await;
    if v["method"] == json!("item/agentMessage/delta") {
        let tick: u32 = v["params"]["delta"].as_str().unwrap().split_whitespace().nth(1).unwrap().parse().unwrap();
        assert!(tick > last, "the same turn goes on ({tick} after {last})");
    }
    drop(tui);
    third.shutdown_all();
    assert!(wait_gone(pid as i32, Duration::from_secs(8)), "a real stop ends the app-server");
    scratch.assert_no_strays(Duration::from_secs(3));
}

/// A server taking over from the one before in `dir`, its app-servers the fake under keepers.
fn taking_over(dir: &Path) -> Arc<ServerState> {
    let state = ServerState::new(dir.to_path_buf(), None);
    state.restore_terminals();
    state.init_server_config(CliOverrides::default()).unwrap();
    state.app_server().set_keeper(Some(keeper(Duration::from_secs(120))));
    state.app_server().set_launch_override(Provider::Codex, Some(fake_launch()));
    state
}

/// A server hosting Codex for the default data directory and another `CODEX_HOME`, handed over
/// to one whose config predates the Codex switch: both endpoints served again only for the
/// terminals (`keep_for_terminals`). Their URLs, default first.
fn upgraded_with_two_codex_homes(dir: &Path) -> (Arc<ServerState>, String, String) {
    let first = ServerState::new(dir.to_path_buf(), None);
    first.init_server_config(CliOverrides::default()).unwrap();
    first
        .update_server_config(&json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    let default_url = hub.url_for(Provider::Codex, None).expect("hosting on");
    let other_url = hub.url_for(Provider::Codex, Some(dir.join("other-codex"))).unwrap();
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(hub);
    drop(first);
    let config = find_file(dir, "server-config.json");
    let mut saved: Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    saved.as_object_mut().unwrap().remove("codex_hosted_app_server");
    std::fs::write(&config, saved.to_string()).unwrap();
    let second = taking_over(dir);
    assert_eq!(second.rebind_app_server_endpoints(), 2);
    assert!(second.app_server().keeps_endpoints_for_terminals());
    (second, default_url, other_url)
}

fn port_of(url: &str) -> u16 {
    url.rsplit(':').next().unwrap().trim_end_matches('/').parse().unwrap()
}

fn answers(url: &str) -> bool {
    std::net::TcpStream::connect(("127.0.0.1", port_of(url))).is_ok()
}

fn retire(state: &Arc<ServerState>) -> usize {
    state.retire_unused_app_server_endpoints(|key, url| state.app_server_endpoint_in_use(key, url))
}

/// Endpoints kept for terminals are retired one by one: another `CODEX_HOME`'s, which nothing
/// uses, goes while a terminal's CLI is connected to the default one.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_unused_endpoint_of_another_codex_home_goes_while_the_default_one_is_used() {
    let scratch = Scratch::new("asmh");
    let dir = scratch.dir.clone();
    let (second, default_url, other_url) = upgraded_with_two_codex_homes(&dir);
    let block = new_session(&second, &dir, &["/bin/cat"]);
    let token = second.app_server().token_for(&TokenSubject::Block(block));
    let mut tui = Tui::connect(&default_url, &token).await;
    let pid = tui.open(true).await;

    assert_eq!(retire(&second), 1, "the other home's endpoint, no longer used");
    let ports: Vec<u16> =
        second.app_server().endpoints().iter().filter(|e| e.provider() == Provider::Codex).map(|e| e.port()).collect();
    assert_eq!(ports, vec![port_of(&default_url)]);
    assert!(answers(&default_url));
    std::thread::sleep(Duration::from_millis(100));
    assert!(!answers(&other_url), "no longer listening");
    tui.call("thread/start", json!({ "cwd": null, "ephemeral": false })).await;

    drop(tui);
    second.shutdown_all();
    assert!(wait_gone(pid as i32, Duration::from_secs(8)));
    scratch.assert_no_strays(Duration::from_secs(3));
}

/// A client attached by hand (`app_server.endpoint`'s token, no block) keeps the endpoint it is
/// connected to.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_endpoint_a_client_is_connected_to_stays() {
    let scratch = Scratch::new("ascl");
    let dir = scratch.dir.clone();
    let (second, default_url, other_url) = upgraded_with_two_codex_homes(&dir);
    let token = second.app_server().token_for(&TokenSubject::Client);
    let mut tui = Tui::connect(&default_url, &token).await;
    let pid = tui.open(true).await;

    assert_eq!(retire(&second), 1, "only the other home's endpoint");
    assert_eq!(retire(&second), 0);
    assert!(answers(&default_url));
    tui.call("thread/start", json!({ "cwd": null, "ephemeral": false })).await;
    std::thread::sleep(Duration::from_millis(100));
    assert!(!answers(&other_url));

    drop(tui);
    second.shutdown_all();
    assert!(wait_gone(pid as i32, Duration::from_secs(8)));
    scratch.assert_no_strays(Duration::from_secs(3));
}

/// A terminal keeps an endpoint when its program in front names that very URL, never one whose
/// port starts with the same digits.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn only_a_terminal_naming_the_endpoints_url_keeps_it() {
    use fugue_server::app_server::EndpointKey;
    let scratch = Scratch::new("asnu");
    let dir = scratch.dir.clone();
    let (second, default_url, other_url) = upgraded_with_two_codex_homes(&dir);
    let longer = format!("{default_url}1");
    new_session(&second, &dir, &["/bin/sh", "-c", "read x", &longer]);
    new_session(&second, &dir, &["/bin/sh", "-c", "read x", &format!("--remote={other_url}/")]);
    let default_key = EndpointKey { provider: Provider::Codex, home: None };
    let other_key = EndpointKey { provider: Provider::Codex, home: Some(dir.join("other-codex")) };
    let deadline = Instant::now() + Duration::from_secs(10);
    while !(second.app_server_endpoint_in_use(&default_key, &longer) && second.app_server_endpoint_in_use(&other_key, &other_url)) {
        assert!(Instant::now() < deadline, "the terminals' programs were never read");
        std::thread::sleep(Duration::from_millis(50));
    }

    assert!(!second.app_server_endpoint_in_use(&default_key, &default_url), "{longer} is another port");
    assert_eq!(retire(&second), 1, "the default endpoint, which no terminal names");
    let ports: Vec<u16> =
        second.app_server().endpoints().iter().filter(|e| e.provider() == Provider::Codex).map(|e| e.port()).collect();
    assert_eq!(ports, vec![port_of(&other_url)]);

    second.shutdown_all();
    scratch.assert_no_strays(Duration::from_secs(3));
}

fn find_file(dir: &Path, name: &str) -> PathBuf {
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        for entry in std::fs::read_dir(&d).into_iter().flatten().flatten() {
            let p = entry.path();
            if p.file_name().is_some_and(|n| n == name) {
                return p;
            }
            if p.is_dir() {
                stack.push(p);
            }
        }
    }
    panic!("no {name} under {}", dir.display());
}

// MARK: - The server binary: relaunch in place, crash, real stop, orphan timeout

struct ServerProc {
    child: Child,
    dir: PathBuf,
}

impl ServerProc {
    fn start(dir: &Path, orphan_secs: &str) -> Self {
        let log = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("server.log")).unwrap();
        let launch = fake_launch();
        let launch_json = json!({
            "program": launch.program,
            "prefix_args": launch.prefix_args,
            "env": launch.env.iter().map(|(k, v)| json!([k, v])).collect::<Vec<_>>(),
        });
        let child = Command::new(server_exe())
            .args(["--state-dir", &dir.to_string_lossy(), "--http-bind", "none", "--relay", "none"])
            .env("FUGUE_TEST_APP_SERVER_LAUNCH", launch_json.to_string())
            .env("FUGUE_CODEX_HOSTED_APP_SERVER", "1")
            .env("FUGUE_APP_SERVER_KEEPER", "1")
            .env("FUGUE_APP_SERVER_ORPHAN_SECS", orphan_secs)
            .env("FUGUE_PTY_HOLDERS", "1")
            .stdin(Stdio::null())
            .stdout(log.try_clone().unwrap())
            .stderr(log)
            .spawn()
            .unwrap();
        let server = Self { child, dir: dir.to_path_buf() };
        server.wait_answering(|_| true);
        server
    }

    fn socket(&self) -> String {
        self.dir.join("server.sock").to_string_lossy().into_owned()
    }

    fn info(&self) -> Option<Value> {
        let mut s = fugue_cli::framed::FramedSocket::open(&self.socket(), Duration::from_millis(500))?;
        s.rpc("server.info", json!({})).ok()
    }

    fn wait_answering(&self, pred: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(20);
        loop {
            if let Some(info) = self.info().filter(|i| pred(i)) {
                return info;
            }
            assert!(Instant::now() < deadline, "the server did not answer; log: {}", std::fs::read_to_string(self.dir.join("server.log")).unwrap_or_default());
            std::thread::sleep(Duration::from_millis(100));
        }
    }

    fn rpc(&self, method: &str, params: Value) -> Value {
        let mut s = fugue_cli::framed::FramedSocket::open(&self.socket(), Duration::from_secs(3)).expect("server answers");
        match s.rpc(method, params) {
            Ok(v) => v,
            Err(fugue_cli::framed::RpcError::Refused(f)) => panic!("{method} refused: {}", f.message),
            Err(fugue_cli::framed::RpcError::Unavailable) => panic!("{method}: no answer"),
        }
    }

    /// The proxy's URL and a block's token, from a terminal's environment.
    fn url_and_token(&self) -> (String, String) {
        let out = self.dir.join("endpoint.txt");
        let script = format!("printf '%s\\n%s\\n' \"$FUGUE_CODEX_APP_SERVER\" \"$FUGUE_APP_SERVER_TOKEN\" > '{}'; exec sleep 600", out.display());
        self.rpc("session.create", json!({ "cwd": self.dir, "command": ["/bin/sh", "-c", script] }));
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let lines: Vec<String> = std::fs::read_to_string(&out).unwrap_or_default().lines().map(String::from).collect();
            if lines.len() == 2 && !lines[1].is_empty() {
                return (lines[0].clone(), lines[1].clone());
            }
            assert!(Instant::now() < deadline, "no endpoint in the terminal's environment: {lines:?}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn codex(&self) -> Value {
        let status = self.rpc("app_server.status", json!({}));
        status["endpoints"].as_array().unwrap().iter().find(|e| e["provider"] == json!("codex")).cloned().unwrap_or(Value::Null)
    }

    fn wait_exit(&mut self, within: Duration) -> bool {
        let deadline = Instant::now() + within;
        while Instant::now() < deadline {
            if self.child.try_wait().ok().flatten().is_some() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        false
    }

    fn sigkill(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl Drop for ServerProc {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_turn_keeps_running_across_a_relaunch_and_a_crash_and_a_real_stop_ends_it() {
    let scratch = Scratch::new("asb");
    let dir = scratch.dir.clone();
    let mut server = ServerProc::start(&dir, "120");
    let (url, token) = server.url_and_token();
    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    tui.call("turn/start", json!({ "threadId": "th-1", "input": [{ "type": "text", "text": "long 120" }] })).await;
    let mut last = tui.tick().await.0;
    while last < 2 {
        last = tui.tick().await.0;
    }
    let keeper_pid = server.codex()["keeper_pid"].as_i64().expect("run by a keeper") as i32;

    let terminals = server.info().unwrap()["pty_holders"]["blocks"][0]["holder_pid"].as_i64().unwrap() as i32;
    let mut hosts = vec![terminals, keeper_pid];
    hosts.sort();
    assert_eq!(scratch.holder_pids(), hosts, "a host for the terminal, one for the app-server");
    assert!(scratch.keeper_pids().is_empty(), "no independent app-server keeper");

    // SIGUSR2: the server hands off and starts its binary again in place.
    let started = server.info().unwrap()["started_at_ms"].as_i64().unwrap();
    unsafe { libc::kill(server.child.id() as i32, libc::SIGUSR2) };
    server.wait_answering(|i| i["started_at_ms"].as_i64().unwrap_or(0) > started);
    let mut tui = Tui::connect(&url, &token).await;
    assert_eq!(tui.open(false).await, pid, "the same app-server after the relaunch");
    let (tick, from) = tui.tick().await;
    assert!(tick > last && from == pid, "tick {tick} after {last}");
    last = tick;
    assert_eq!(server.codex()["keeper_pid"], json!(keeper_pid));
    drop(tui);

    // SIGKILL: nothing is handed off; the next server finds the keeper by its record.
    server.sigkill();
    std::thread::sleep(Duration::from_millis(500));
    assert!(alive(pid as i32) && alive(keeper_pid), "the app-server and its keeper outlive the crash");
    let mut server = ServerProc::start(&dir, "120");
    let mut tui = Tui::connect(&url, &token).await;
    assert_eq!(tui.open(false).await, pid, "the same app-server after the crash");
    let (tick, from) = tui.tick().await;
    assert!(tick > last && from == pid, "tick {tick} after {last}");
    assert_eq!(server.codex()["pid"], json!(pid));
    drop(tui);

    // A real stop ends it.
    server.rpc("server.shutdown", json!({}));
    assert!(server.wait_exit(Duration::from_secs(10)));
    assert!(wait_gone(pid as i32, Duration::from_secs(8)), "a real stop ends the app-server");
    assert!(wait_gone(keeper_pid, Duration::from_secs(5)), "and its keeper");
    scratch.assert_no_strays(Duration::from_secs(3));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_app_server_no_server_comes_back_for_ends_after_the_orphan_timeout() {
    let scratch = Scratch::new("aso");
    let dir = scratch.dir.clone();
    let mut server = ServerProc::start(&dir, "2");
    let (url, token) = server.url_and_token();
    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    let keeper_pid = server.codex()["keeper_pid"].as_i64().expect("run by a keeper") as i32;
    let terminals = server.info().unwrap()["pty_holders"]["blocks"][0]["holder_pid"].as_i64().unwrap() as i32;
    assert_ne!(terminals, keeper_pid);
    let record = std::fs::read_dir(dir.join("app-server"))
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .find(|p| p.to_string_lossy().ends_with(".keeper.json"))
        .expect("the keeper's record");
    let saved: Value = serde_json::from_slice(&std::fs::read(&record).unwrap()).unwrap();
    assert_eq!(saved["app_server_pid"], json!(pid), "{saved}");
    assert_eq!(saved["keeper_pid"], json!(keeper_pid));
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(std::fs::metadata(&record).unwrap().permissions().mode() & 0o077, 0, "the record is private");
    drop(tui);

    server.sigkill();
    std::thread::sleep(Duration::from_millis(500));
    assert!(alive(pid as i32), "kept at first");
    assert!(wait_gone(pid as i32, Duration::from_secs(8)), "ended after the orphan timeout");
    // Its host ends with it; the terminals' host goes on while the main service is away.
    assert!(wait_gone(keeper_pid, Duration::from_secs(5)));
    assert_eq!(scratch.holder_pids(), vec![terminals]);
    assert!(!record.exists(), "the expired app-server removed its record");
    assert!(scratch.keeper_pids().is_empty() && scratch.app_server_pids().is_empty());
    // (The terminal that gave the token outlives the crash in its holder, as terminals do; the
    // scratch directory's cleanup ends it.)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn codex_and_trae_share_a_host_that_is_not_the_terminals() {
    let scratch = Scratch::new("both");
    let state = server_with_holders(&scratch.dir);
    state.init_server_config(CliOverrides::default()).unwrap();
    // Codex runs in the terminal by default; opt it into hosting next to TRAE.
    state
        .update_server_config(&json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = state.app_server();
    hub.set_keeper(Some(keeper(Duration::from_secs(30))));
    let mut clients = Vec::new();
    let mut pids = Vec::new();
    for provider in [Provider::Codex, Provider::Traex] {
        hub.set_launch_override(provider, Some(fake_launch()));
        let url = hub.url_for(provider, None).unwrap();
        let token = hub.token_for(&TokenSubject::Block(format!("block:{}", provider.id())));
        let mut tui = Tui::connect(&url, &token).await;
        pids.push(tui.open(true).await as i32);
        clients.push(tui);
    }
    let block = new_session(&state, &scratch.dir, &["/bin/cat"]);
    let of = || holder_of(&state, &block).unwrap()["holder_pid"].as_i64().unwrap() as i32;
    let old = of();
    let keepers: Vec<_> = hub.endpoints().iter().map(|e| e.keeper_pid().unwrap()).collect();
    let host = keepers[0];
    assert_eq!(keepers, vec![host; 2], "one host for both app-servers");
    assert_ne!(host, old, "and not the terminals'");

    // Handed over, the terminals leave nothing behind that keeps their old host alive: macOS
    // answers for their programs by the old host's app until it exits.
    let results = rpc(&state, "server.restart_holders", json!({ "mode": "handover" }));
    assert_eq!(results["results"][0]["done"], json!("handover"), "{results}");
    assert!(wait_gone(old, Duration::from_secs(5)), "the old terminal host exits though app-servers run");
    assert_ne!(of(), old);
    assert!(alive(host) && pids.iter().all(|p| alive(*p)));

    for endpoint in hub.endpoints() {
        if endpoint.provider() == Provider::Codex { endpoint.stop(false); }
    }
    assert!(wait_gone(pids[0], Duration::from_secs(8)));
    assert!(alive(pids[1]) && alive(host));
    type_text(&state, &block, "still-alive\n");
    wait_screen(&state, &block, "still-alive", Duration::from_secs(5));
    let terminals = of();
    rpc(&state, "block.close", json!({"block_id":block}));
    assert!(wait_gone(terminals, Duration::from_secs(5)));
    assert!(alive(pids[1]) && alive(host));
    drop(clients);
    state.shutdown_all();
    scratch.assert_no_strays(Duration::from_secs(8));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_crash_keeps_the_same_app_server_and_terminal() {
    let scratch = Scratch::new("recover");
    let mut server = ServerProc::start(&scratch.dir, "60");
    let (url, token) = server.url_and_token();
    let mut tui = Tui::connect(&url, &token).await;
    let pid = tui.open(true).await;
    tui.call("turn/start", json!({ "threadId":"th-1", "input":[{"type":"text","text":"long 120"}] })).await;
    let tick = tui.tick().await.0;
    let old = server.codex()["keeper_pid"].as_i64().unwrap() as i32;
    let block = server.info().unwrap()["pty_holders"]["blocks"][0].clone();
    let (terminals, shell) = (block["holder_pid"].as_i64().unwrap() as i32, block["child_pid"].clone());
    assert_ne!(terminals, old);
    for host in [old, terminals] {
        assert_eq!(unsafe { libc::kill(host, libc::SIGKILL) }, 0);
    }
    let info = server.wait_answering(|i| {
        let (host, keeper) = (&i["pty_holders"]["blocks"][0]["holder_pid"], &server.codex()["keeper_pid"]);
        host.is_number() && *host != terminals && keeper.is_number() && *keeper != old
    });
    assert_eq!(info["pty_holders"]["blocks"][0]["child_pid"], shell);
    assert_eq!(server.codex()["pid"], pid, "the orphan was reclaimed, not replaced");
    let (next, sender) = tui.tick().await;
    assert!(next > tick && sender == pid);
    drop(tui);
    server.rpc("server.shutdown", json!({}));
    assert!(server.wait_exit(Duration::from_secs(10)));
    assert!(wait_gone(pid as i32, Duration::from_secs(8)));
    scratch.assert_no_strays(Duration::from_secs(5));
}
