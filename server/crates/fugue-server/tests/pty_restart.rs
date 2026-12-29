//! Restarting the server without ending its terminals (`pty_holders.v1`, `state/handoff.rs`):
//! a graceful restart hands the terminals over (same ids, pids, screens; output made in between;
//! input, resize and agent detection afterwards), a crash leaves them running for the next server
//! to rebuild from its holders, and a real stop still ends everything.
#![cfg(unix)]

mod holder_support;

use fugue_server::state::{StopRequest, STOPPING_EVENT};
use holder_support::*;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// A program printing `tick N` ten times a second.
fn counter() -> Vec<&'static str> {
    vec!["/bin/sh", "-c", "i=0; while :; do i=$((i+1)); echo \"tick $i\"; sleep 0.1; done"]
}

/// The tick numbers on a screen (with scrollback), checked to run 1, 2, 3… without a gap or a
/// repeat; the highest.
fn ticks_contiguous(text: &str) -> u64 {
    let ticks: Vec<u64> = text
        .lines()
        .filter_map(|l| l.trim().strip_prefix("tick ").and_then(|n| n.trim().parse().ok()))
        .collect();
    assert!(!ticks.is_empty(), "no ticks: {text:?}");
    for (i, t) in ticks.iter().enumerate() {
        assert_eq!(*t, ticks[0] + i as u64, "ticks not contiguous at {i}: {ticks:?}");
    }
    *ticks.last().unwrap()
}

fn screen(state: &Arc<fugue_server::ServerState>, block: &str) -> String {
    state.get_block(block).unwrap().format_plain(true, true).unwrap()
}

fn wait_prompt(state: &Arc<fugue_server::ServerState>, block: &str) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !screen(state, block).trim_end().ends_with('$') {
        assert!(Instant::now() < deadline, "no prompt: {:?}", screen(state, block));
        std::thread::sleep(Duration::from_millis(30));
    }
}

fn i32_of(v: &Value) -> i32 {
    v.as_i64().unwrap() as i32
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_graceful_restart_keeps_every_terminal_its_ids_screen_and_agent() {
    let scratch = Scratch::new("hand");
    let dir = scratch.dir.clone();
    let first = server_with_holders(&dir);

    // A shell, a counter split beside it, and a stand-in agent in a second session.
    let shell = new_session(&first, &dir, &["/bin/sh"]);
    let ticker = rpc(&first, "block.split", json!({ "block_id": shell, "direction": "right", "command": counter(), "cwd": dir }));
    let ticker = ticker["block_id"].as_str().unwrap().to_string();
    let claude = stand_in_claude(&dir, 600);
    let agent = new_session(&first, &dir, &claude.iter().map(String::as_str).collect::<Vec<_>>());
    let session_of = |b: &str| block_json(&first, b)["session_id"].as_str().unwrap().to_string();
    rpc(&first, "session.set_label", json!({ "session_id": session_of(&shell), "label": "kept" }));
    rpc(&first, "block.rename", json!({ "block_id": ticker, "label": "the counter" }));
    wait_block(&first, &agent, "the stand-in agent", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    type_text(&first, &shell, "echo before-''restart\n");
    wait_screen(&first, &shell, "before-restart", Duration::from_secs(10));
    wait_screen(&first, &ticker, "tick 5", Duration::from_secs(10));

    let before = rpc(&first, "server.state", json!({}));
    let pids: Vec<(String, i32)> = [&shell, &ticker, &agent].iter().map(|b| (b.to_string(), i32_of(&block_json(&first, b)["pid"]))).collect();

    // The restart: clients hear that the terminals stay, the handoff is written, the server lets go.
    let mut events = first.subscribe_events();
    assert!(first.announce_stopping_as(StopRequest { restart: true, keep_terminals: true, relaunch: false }));
    let stopping = loop {
        let ev = events.recv().await.unwrap();
        if ev.event == STOPPING_EVENT {
            break ev.payload;
        }
    };
    assert_eq!(stopping["keep_terminals"], json!(true), "{stopping}");
    assert_eq!(stopping["restart"], json!(true));
    let report = first.hand_off().unwrap();
    assert_eq!((report.kept, report.direct), (3, 0));
    // What this server's terminal took before it let go (the snapshot).
    let seen_before = ticks_contiguous(&screen(&first, &ticker));
    first.shutdown_keep_terminals();
    drop(first);
    assert!(dir.join("handoff/handoff.json").exists());

    // No server for a while: the programs run on, the counter keeps counting into its holder.
    std::thread::sleep(Duration::from_millis(800));
    for (block, pid) in &pids {
        assert!(alive(*pid), "{block} ({pid}) outlived its server");
    }
    assert_eq!(scratch.holder_pids().len(), 1);

    let second = server_with_holders(&dir);
    let restored = second.restore_terminals();
    assert_eq!(restored["source"], json!("handoff"), "{restored}");
    assert_eq!(restored["adopted"], json!(3), "{restored}");
    assert_eq!(restored["from_snapshot"], json!(3), "{restored}");
    assert!(!dir.join("handoff").exists(), "the handoff is used once");
    let info = rpc(&second, "server.info", json!({}));
    assert_eq!(info["pty_holders"]["last_start"]["source"], json!("handoff"));

    // Same sessions, windows, layouts, labels and blocks, the same programs.
    let after = rpc(&second, "server.state", json!({}));
    let shape = |snap: &Value| -> Vec<Value> {
        snap["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| json!({
                "id": s["session_id"], "label": s["label"],
                "windows": s["windows"].as_array().unwrap().iter().map(|w| json!({
                    "id": w["window_id"], "layout": w["layout"], "focused": w["focused_block_id"],
                    "blocks": w["blocks"].as_array().unwrap().iter().map(|b| json!([b["block_id"], b["label"], b["pid"], b["cwd"]])).collect::<Vec<_>>(),
                })).collect::<Vec<_>>(),
            }))
            .collect()
    };
    assert_eq!(shape(&after), shape(&before));
    for (block, pid) in &pids {
        assert_eq!(i32_of(&block_json(&second, block)["pid"]), *pid);
    }
    // The agent is known at once (its activity came along) and stays known on the new polls.
    assert_eq!(block_json(&second, &agent)["agent"], json!("claude"));

    // The screen before the restart (from the snapshot), and the ticks made meanwhile, none lost
    // or repeated.
    assert!(screen(&second, &shell).contains("before-restart"));
    let target = format!("tick {}", seen_before + 10);
    let text = wait_screen(&second, &ticker, &target, Duration::from_secs(10));
    assert!(ticks_contiguous(&text) >= seen_before + 10);

    // Input, resize and agent detection on the new server.
    type_text(&second, &shell, "echo after-''restart\n");
    wait_screen(&second, &shell, "after-restart", Duration::from_secs(10));
    wait_prompt(&second, &shell);
    second.get_block(&shell).unwrap().resize(90, 25, 9, 20).unwrap();
    type_text(&second, &shell, "stty size\n");
    wait_screen(&second, &shell, "25 90", Duration::from_secs(10));
    type_text(&second, &shell, &format!("{} -c '{}' {} 600\n", claude[0], claude[2], claude[3]));
    wait_block(&second, &shell, "a stand-in started after the restart", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    std::thread::sleep(Duration::from_millis(1200));
    assert_eq!(block_json(&second, &agent)["agent"], json!("claude"), "the carried agent survives the new polls");
    type_text(&second, &shell, "\x03");
    wait_block(&second, &shell, "the stand-in to end", Duration::from_secs(10), |b| b["agent"].is_null());

    second.shutdown_all();
    for (block, pid) in &pids {
        assert!(wait_gone(*pid, Duration::from_secs(3)), "{block} ended with the real stop");
    }
    scratch.assert_no_holders(Duration::from_secs(2));
}

// MARK: - The server binary

/// A `fugue-server` process with its own state directory.
struct ServerProc {
    child: Child,
    dir: PathBuf,
}

impl ServerProc {
    fn start(dir: &Path) -> Self {
        let log = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("server.log")).unwrap();
        let child = Command::new(server_exe())
            .args(["--state-dir", &dir.to_string_lossy(), "--http-bind", "none", "--relay", "none"])
            .env("FUGUE_CODEX_APP_SERVER", "0")
            // On by default only on macOS: these tests are about holders on every unix.
            .env("FUGUE_PTY_HOLDERS", "1")
            .env("RUST_LOG", "info")
            .stdin(Stdio::null())
            .stdout(log.try_clone().unwrap())
            .stderr(log)
            .spawn()
            .unwrap();
        let server = Self { child, dir: dir.to_path_buf() };
        server.wait_answering(Duration::from_secs(15));
        server
    }

    fn socket(&self) -> String {
        self.dir.join("server.sock").to_string_lossy().into_owned()
    }

    fn wait_answering(&self, within: Duration) {
        let deadline = Instant::now() + within;
        while Instant::now() < deadline {
            if let Some(mut s) = fugue_cli::framed::FramedSocket::open(&self.socket(), Duration::from_millis(500)) {
                if s.rpc("server.info", json!({})).is_ok() {
                    return;
                }
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("the server did not answer; log: {}", std::fs::read_to_string(self.dir.join("server.log")).unwrap_or_default());
    }

    fn rpc(&self, method: &str, params: Value) -> Value {
        let mut s = fugue_cli::framed::FramedSocket::open(&self.socket(), Duration::from_secs(3)).expect("server answers");
        match s.rpc(method, params) {
            Ok(v) => v,
            Err(fugue_cli::framed::RpcError::Refused(f)) => panic!("{method} refused: {}", f.message),
            Err(fugue_cli::framed::RpcError::Unavailable) => panic!("{method}: no answer"),
        }
    }

    fn pid(&self) -> i32 {
        self.child.id() as i32
    }

    fn block(&self, block_id: &str) -> Value {
        let snap = self.rpc("server.state", json!({}));
        snap["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .flat_map(|s| s["windows"].as_array().unwrap().iter())
            .flat_map(|w| w["blocks"].as_array().unwrap().iter())
            .find(|b| b["block_id"] == json!(block_id))
            .cloned()
            .unwrap_or_else(|| panic!("{block_id} not in {snap}"))
    }

    fn screen(&self, block_id: &str) -> String {
        self.rpc("block.capture", json!({ "block_id": block_id, "trim": true, "unwrap": true }))["output"]
            .as_str()
            .unwrap_or_default()
            .to_string()
    }

    fn wait_screen(&self, block_id: &str, needle: &str, within: Duration) -> String {
        let deadline = Instant::now() + within;
        loop {
            let text = self.screen(block_id);
            if text.contains(needle) {
                return text;
            }
            assert!(Instant::now() < deadline, "waiting for {needle:?}: {text:?}");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn new_session(&self, command: &[&str]) -> String {
        let s = self.rpc("session.create", json!({ "cwd": self.dir, "command": command, "cols": 80, "rows": 24 }));
        s["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string()
    }

    /// Waits for the process to exit by itself.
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

    /// Waits for the layout checkpoint to name `blocks` (the server writes it every 3 s).
    fn wait_checkpoint(&self, blocks: &[&str]) {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let text = std::fs::read_to_string(self.dir.join("layout.json")).unwrap_or_default();
            if blocks.iter().all(|b| text.contains(b)) {
                return;
            }
            assert!(Instant::now() < deadline, "no checkpoint with {blocks:?}");
            std::thread::sleep(Duration::from_millis(100));
        }
    }
}

impl Drop for ServerProc {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn holder_pid_of(server: &ServerProc, block: &str) -> i32 {
    let info = server.rpc("server.info", json!({}));
    info["pty_holders"]["blocks"]
        .as_array()
        .unwrap()
        .iter()
        .find(|b| b["block_id"] == json!(block))
        .map(|b| i32_of(&b["holder_pid"]))
        .unwrap_or_else(|| panic!("no holder for {block}: {info}"))
}

#[test]
fn after_a_crash_the_next_server_rebuilds_from_the_holders_and_takes_exits_made_meanwhile() {
    let scratch = Scratch::new("crash");
    let dir = scratch.dir.clone();
    let mut first = ServerProc::start(&dir);
    let ticker = first.new_session(&counter());
    let go = dir.join("go");
    let exiter_script = format!("echo started; while [ ! -e {} ]; do sleep 0.05; done; echo leaving; exit 7", go.display());
    let exiter = first.new_session(&["/bin/sh", "-c", &exiter_script]);
    first.rpc("block.rename", json!({ "block_id": ticker, "label": "the counter" }));
    first.wait_screen(&ticker, "tick 5", Duration::from_secs(10));
    first.wait_screen(&exiter, "started", Duration::from_secs(10));
    let ticker_pid = i32_of(&first.block(&ticker)["pid"]);
    let exiter_holder = holder_pid_of(&first, &exiter);
    first.wait_checkpoint(&[&ticker, &exiter]);

    // SIGKILL: no handoff, no goodbye.
    first.sigkill();
    assert!(!dir.join("handoff").exists());
    std::thread::sleep(Duration::from_millis(300));
    assert!(alive(ticker_pid), "the counter outlived the crash");
    assert_eq!(scratch.holder_pids(), vec![exiter_holder]);
    // The second program exits while no server runs.
    std::fs::write(&go, b"").unwrap();
    std::thread::sleep(Duration::from_millis(500));
    assert!(alive(exiter_holder), "its holder keeps the exit for the next server");

    let mut second = ServerProc::start(&dir);
    let info = second.rpc("server.info", json!({}));
    let last = &info["pty_holders"]["last_start"];
    assert_eq!(last["source"], json!("checkpoint"), "{last}");
    assert_eq!(last["replayed"], json!(2), "{last}");
    // Same block, same program, its label from the checkpoint, its output replayed from the
    // holder's buffer.
    let b = second.block(&ticker);
    assert_eq!(i32_of(&b["pid"]), ticker_pid);
    assert_eq!(b["label"], json!("the counter"));
    let text = second.wait_screen(&ticker, "tick 1\n", Duration::from_secs(5));
    let max = ticks_contiguous(&text);
    second.wait_screen(&ticker, &format!("tick {}", max + 5), Duration::from_secs(10));
    // The exit made while no server ran is reported. The host still serves the counter.
    let deadline = Instant::now() + Duration::from_secs(10);
    while second.block(&exiter)["exited"].is_null() {
        assert!(Instant::now() < deadline, "no exit: {}", second.block(&exiter));
        std::thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(second.block(&exiter)["exited"], json!(7));
    assert!(second.screen(&exiter).contains("leaving"));
    assert_eq!(holder_pid_of(&second, &ticker), exiter_holder);
    let added = second.new_session(&["/bin/cat"]);
    assert_eq!(holder_pid_of(&second, &added), exiter_holder, "a new server reuses the surviving host");
    assert_eq!(scratch.holder_pids(), vec![exiter_holder]);

    // A real stop ends the rest.
    second.rpc("server.shutdown", json!({}));
    assert!(second.wait_exit(Duration::from_secs(10)), "the server stops");
    assert!(wait_gone(ticker_pid, Duration::from_secs(3)), "the real stop ended the counter");
    scratch.assert_no_holders(Duration::from_secs(2));
    assert!(!dir.join("layout.json").exists(), "nothing left to restore after a real stop");
}

#[test]
fn stop_with_keep_terminals_and_a_relaunch_in_place_keep_the_terminals() {
    let scratch = Scratch::new("cli");
    let dir = scratch.dir.clone();
    let mut first = ServerProc::start(&dir);
    let ticker = first.new_session(&counter());
    first.wait_screen(&ticker, "tick 3", Duration::from_secs(10));
    let ticker_pid = i32_of(&first.block(&ticker)["pid"]);

    // What an updater runs: the server hands off and exits, the terminals stay.
    let out = Command::new(server_exe()).args(["stop", "--keep-terminals", "--state-dir", &dir.to_string_lossy()]).output().unwrap();
    assert!(out.status.success(), "stop --keep-terminals: {}{}", String::from_utf8_lossy(&out.stdout), String::from_utf8_lossy(&out.stderr));
    assert!(first.wait_exit(Duration::from_secs(5)));
    assert!(alive(ticker_pid));
    assert!(dir.join("handoff/handoff.json").exists());

    let mut second = ServerProc::start(&dir);
    let info = second.rpc("server.info", json!({}));
    assert_eq!(info["pty_holders"]["last_start"]["source"], json!("handoff"));
    assert_eq!(i32_of(&second.block(&ticker)["pid"]), ticker_pid);

    // SIGUSR2: the same process starts its binary again in place and takes the terminals back.
    let started = info["started_at_ms"].as_i64().unwrap();
    let pid = second.pid();
    unsafe { libc::kill(pid, libc::SIGUSR2) };
    let deadline = Instant::now() + Duration::from_secs(15);
    let again = loop {
        assert!(Instant::now() < deadline, "the server did not come back");
        std::thread::sleep(Duration::from_millis(100));
        let Some(mut s) = fugue_cli::framed::FramedSocket::open(&second.socket(), Duration::from_millis(300)) else { continue };
        let Ok(i) = s.rpc("server.info", json!({})) else { continue };
        if i["started_at_ms"].as_i64().unwrap_or(0) > started {
            break i;
        }
    };
    assert_eq!(i32_of(&again["server_pid"]), pid, "same process");
    assert_eq!(again["pty_holders"]["last_start"]["source"], json!("handoff"));
    assert_eq!(i32_of(&second.block(&ticker)["pid"]), ticker_pid);

    // `fugue-server stop` without the flag ends everything.
    let out = Command::new(server_exe()).args(["stop", "--state-dir", &dir.to_string_lossy()]).output().unwrap();
    assert!(out.status.success(), "stop: {}", String::from_utf8_lossy(&out.stderr));
    assert!(second.wait_exit(Duration::from_secs(5)));
    assert!(wait_gone(ticker_pid, Duration::from_secs(3)));
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_holder_too_old_for_the_server_is_left_alone_and_reported() {
    let scratch = Scratch::new("old");
    let dir = scratch.dir.clone();
    let first = server_with_holders(&dir);
    let block = new_session(&first, &dir, &["/bin/cat"]);
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(first);
    // Beside it, the metadata of a holder that speaks only protocol 0 (it "runs": its pid is this
    // test's, so it is not taken for a leftover).
    let holders = dir.join("holders");
    std::fs::write(
        holders.join("OLD.json"),
        serde_json::to_vec(&json!({
            "protocol": 0, "block_id": "block:OLD", "holder_pid": std::process::id(), "child_pid": std::process::id(),
            "socket": holders.join("OLD.sock"),
        }))
        .unwrap(),
    )
    .unwrap();

    let second = server_with_holders(&dir);
    let report = second.restore_terminals();
    assert_eq!(report["adopted"], json!(1), "{report}");
    let old = &report["incompatible"][0];
    assert_eq!(old["block_id"], json!("block:OLD"), "{report}");
    assert_eq!(old["too_old"], json!(true), "{report}");
    assert!(second.get_block(&block).is_some());
    assert!(second.get_block("block:OLD").is_none());
    let _ = std::fs::remove_file(holders.join("OLD.json"));
    second.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn restart_refuses_to_keep_terminals_a_server_started_itself() {
    let scratch = Scratch::new("ref");
    let state = fugue_server::ServerState::new(scratch.dir.clone(), None);
    if std::env::var_os(fugue_server::state::holder_config_test_env()).is_some() {
        return; // the suites' run against holders
    }
    new_session(&state, &scratch.dir, &["/bin/cat"]);
    let resp = fugue_server::rpc::handle_rpc(
        &state,
        fugue_protocol::RpcRequest { id: "r".into(), method: "server.restart".into(), params: json!({ "keep_terminals": true }) },
    );
    assert!(!resp.ok, "a restart that would end the terminals is refused when asked to keep them");
    for method in ["server.shutdown", "server.restart"] {
        let reply = fugue_server::rpc::handle_rpc(&state, fugue_protocol::RpcRequest {
            id: "empty".into(), method: method.into(),
            params: json!({"only_if_empty":true, "keep_terminals":false}),
        });
        assert!(!reply.ok, "{method} must refuse a terminal created after the empty check");
    }
    state.shutdown_all();
}

/// The Codex/TRAE CLIs in handed-over terminals reconnect on their own (every 2 s for up to
/// 120 s, with the token in their environment): the next server listens on the same proxy port,
/// only once it can serve (connections are refused until then, not left hanging), and knows the
/// block the token names.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn the_next_server_listens_on_the_app_server_ports_the_last_one_had() {
    use fugue_server::app_server::{Provider, TokenSubject};
    let scratch = Scratch::new("as");
    let dir = scratch.dir.clone();
    let first = server_with_holders(&dir);
    first.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    first
        .update_server_config(&serde_json::json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    assert!(hub.enabled(), "hosting is on by default");
    assert!(hub.enabled_for(Provider::Codex), "codex hosting opted in");
    let url = hub.url_for(Provider::Codex, None).expect("an endpoint");
    let port: u16 = url.rsplit(':').next().unwrap().parse().unwrap();
    let block = new_session(&first, &dir, &["/bin/cat"]);
    let token = hub.token_for(&TokenSubject::Block(block.clone()));
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop((hub, first));
    std::thread::sleep(Duration::from_millis(100));
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_err(), "refused while no server serves it");

    let second = server_with_holders(&dir);
    second.restore_terminals();
    second.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_err(), "still refused before the rebind");
    // Codex's and TRAE's (every new terminal gets both endpoints in its environment).
    assert_eq!(second.rebind_app_server_endpoints(), 2);
    let hub = second.app_server();
    let codex: Vec<u16> = hub.endpoints().iter().filter(|e| e.provider() == Provider::Codex).map(|e| e.port()).collect();
    assert_eq!(codex, vec![port]);
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_ok(), "listening again");
    assert_eq!(hub.verify_token(&token), Some(TokenSubject::Block(block.clone())));
    assert!(second.get_block(&block).is_some());
    second.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// The config a server before the Codex switch (`codex_hosted_app_server`) wrote has no such
/// field: new Codex sessions start direct after the upgrade, but the Codex CLIs the handed-over
/// terminals still run point at the old endpoint (`--remote`), which the next server keeps
/// listening on until no terminal depends on it any more. TRAE is unchanged. A user who turns
/// hosting off altogether (`codex_app_server: false`) has no endpoint served again.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_upgrade_from_a_config_without_the_codex_switch_keeps_the_old_codex_port() {
    use fugue_server::app_server::{Provider, TokenSubject};
    let scratch = Scratch::new("asu");
    let dir = scratch.dir.clone();
    let first = server_with_holders(&dir);
    first.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    first
        .update_server_config(&serde_json::json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let hub = first.app_server();
    let url = hub.url_for(Provider::Codex, None).expect("an endpoint");
    let port: u16 = url.rsplit(':').next().unwrap().parse().unwrap();
    let traex_port: u16 = hub.url_for(Provider::Traex, None).unwrap().rsplit(':').next().unwrap().parse().unwrap();
    let block = new_session(&first, &dir, &["/bin/cat"]);
    let token = hub.token_for(&TokenSubject::Block(block.clone()));
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop((hub, first));
    std::thread::sleep(Duration::from_millis(100));
    forget_codex_switch(&dir);

    let second = server_with_holders(&dir);
    second.restore_terminals();
    second.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    let hub = second.app_server();
    assert!(!hub.enabled_for(Provider::Codex), "new Codex sessions start direct");
    assert!(hub.enabled_for(Provider::Traex));
    assert_eq!(second.rebind_app_server_endpoints(), 2, "the old Codex endpoint and TRAE's");
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_ok(), "the old Codex port answers");
    assert_eq!(hub.verify_token(&token), Some(TokenSubject::Block(block.clone())));
    assert!(hub.url_for(Provider::Codex, None).is_none(), "and no new Codex session is hosted");
    let traex: Vec<u16> = hub.endpoints().iter().filter(|e| e.provider() == Provider::Traex).map(|e| e.port()).collect();
    assert_eq!(traex, vec![traex_port]);

    // While a terminal runs a CLI that names it, the old endpoint stays; once none does, it goes.
    assert_eq!(second.retire_unused_app_server_endpoints(|_, url| url.ends_with(&format!(":{port}"))), 0);
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_ok());
    assert_eq!(second.retire_unused_app_server_endpoints(|_, _| false), 1, "the last dependent gone");
    assert!(hub.endpoints().iter().all(|e| e.provider() != Provider::Codex));
    std::thread::sleep(Duration::from_millis(100));
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_err(), "no longer listening");
    assert_eq!(second.retire_unused_app_server_endpoints(|_, _| false), 0, "TRAE's, in use by new sessions, stays");
    second.hand_off().unwrap();
    second.shutdown_keep_terminals();
    drop((hub, second));

    // Hosting turned off altogether: nothing is served again.
    let config = config_file(&dir);
    let mut saved: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    saved["codex_app_server"] = serde_json::json!(false);
    std::fs::write(&config, saved.to_string()).unwrap();
    let third = server_with_holders(&dir);
    third.restore_terminals();
    third.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    assert_eq!(third.rebind_app_server_endpoints(), 0);
    third.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// A check for unused endpoints that runs as a restart begins: the hand-off waits for it, so the
/// check sees the terminals as they were and the handoff never lists an endpoint it stopped.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_hand_off_waits_for_a_retire_check_in_progress() {
    use fugue_server::app_server::Provider;
    use std::sync::mpsc;
    let scratch = Scratch::new("asw");
    let dir = scratch.dir.clone();
    let first = server_with_holders(&dir);
    first.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    first
        .update_server_config(&serde_json::json!({ "codex_hosted_app_server": true, "allow_lan": false, "http_port": 0 }))
        .unwrap();
    let port: u16 = first.app_server().url_for(Provider::Codex, None).unwrap().rsplit(':').next().unwrap().parse().unwrap();
    new_session(&first, &dir, &["/bin/cat"]);
    first.hand_off().unwrap();
    first.shutdown_keep_terminals();
    drop(first);
    std::thread::sleep(Duration::from_millis(100));
    forget_codex_switch(&dir);

    let second = server_with_holders(&dir);
    second.restore_terminals();
    second.init_server_config(fugue_server::server_config::CliOverrides::default()).unwrap();
    assert_eq!(second.rebind_app_server_endpoints(), 2);
    let (entered_tx, entered) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    let checking = {
        let second = Arc::clone(&second);
        std::thread::spawn(move || {
            second.retire_unused_app_server_endpoints(|_, _| {
                entered_tx.send(()).unwrap();
                let _ = release_rx.recv_timeout(Duration::from_secs(10));
                false
            })
        })
    };
    entered.recv().unwrap();
    let (done_tx, done) = mpsc::channel();
    let handing_off = {
        let second = Arc::clone(&second);
        std::thread::spawn(move || {
            second.hand_off().unwrap();
            done_tx.send(()).unwrap();
        })
    };
    assert!(done.recv_timeout(Duration::from_millis(500)).is_err(), "the hand-off waits for the check");
    release.send(()).unwrap();
    assert_eq!(checking.join().unwrap(), 1, "begun before the hand-off, the check stops the unused endpoint");
    handing_off.join().unwrap();
    let handoff = find_named(&dir, "handoff.json");
    let carry: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(handoff).unwrap()).unwrap();
    let carried: Vec<&str> =
        carry["app_server_endpoints"].as_array().unwrap().iter().filter_map(|e| e["provider"].as_str()).collect();
    assert!(!carried.contains(&"codex"), "the handoff lists no stopped endpoint: {carried:?}");
    assert!(std::net::TcpStream::connect(("127.0.0.1", port)).is_err());
    second.shutdown_keep_terminals();
    drop(second);
    let third = server_with_holders(&dir);
    third.restore_terminals();
    third.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// The first file named `name` under `dir`.
fn find_named(dir: &std::path::Path, name: &str) -> std::path::PathBuf {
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

/// `server-config.json` under the state directory.
fn config_file(dir: &std::path::Path) -> std::path::PathBuf {
    let mut stack = vec![dir.to_path_buf()];
    while let Some(d) = stack.pop() {
        for entry in std::fs::read_dir(&d).into_iter().flatten().flatten() {
            let p = entry.path();
            if p.file_name().is_some_and(|n| n == "server-config.json") {
                return p;
            }
            if p.is_dir() {
                stack.push(p);
            }
        }
    }
    panic!("no server-config.json under {}", dir.display());
}

/// The config as a server before the Codex switch wrote it.
fn forget_codex_switch(dir: &std::path::Path) {
    let config = config_file(dir);
    let mut saved: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(&config).unwrap()).unwrap();
    saved.as_object_mut().unwrap().remove("codex_hosted_app_server");
    std::fs::write(&config, saved.to_string()).unwrap();
}
