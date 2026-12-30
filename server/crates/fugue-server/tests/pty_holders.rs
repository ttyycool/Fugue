//! Terminals in PTY holders (`pty_holders.v1`, `state/holders.rs`): a server with holders starts
//! each program in a holder, types, resizes and inspects it on the master copy the holder passed,
//! takes its output and exit from the holder, and ends it (closing a tab, stopping for real)
//! through the shared holder, which exits after the last terminal.
#![cfg(unix)]

mod holder_support;

use holder_support::*;
use serde_json::json;
use std::time::{Duration, Instant};

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_program_in_a_holder_takes_input_resizes_reports_its_agent_and_exit() {
    let scratch = Scratch::new("srv");
    let state = server_with_holders(&scratch.dir);
    let info = rpc(&state, "server.info", json!({}));
    assert!(info["features"].as_array().unwrap().contains(&json!("pty_holders.v1")));
    assert_eq!(info["pty_holders"]["enabled"], json!(true));

    let block = new_session(&state, &scratch.dir, &["/bin/sh"]);
    let b = block_json(&state, &block);
    let holder = holder_of(&state, &block).expect("the block runs in a holder");
    assert_eq!(holder["child_pid"], b["pid"], "the block's pid is the holder's program: {holder}");
    assert_ne!(holder["holder_pid"], json!(std::process::id()));
    let info = rpc(&state, "server.info", json!({}));
    assert_eq!(info["pty_holders"]["holder_blocks"], json!(1));
    assert_eq!(info["pty_holders"]["terminals_survive_restart"], json!(true));

    type_text(&state, &block, "echo hel''lo\n");
    wait_screen(&state, &block, "hello", Duration::from_secs(10));
    // At the prompt again before resizing (see pty_holder_protocol).
    let deadline = Instant::now() + Duration::from_secs(5);
    while !state.get_block(&block).unwrap().format_plain(true, true).unwrap().trim_end().ends_with('$') {
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(30));
    }
    state.get_block(&block).unwrap().resize(100, 30, 9, 20).unwrap();
    type_text(&state, &block, "stty size\n");
    wait_screen(&state, &block, "30 100", Duration::from_secs(10));

    // A stand-in agent started from the shell is the block's agent: the foreground group and the
    // terminal's raw mode are read on the holder's master.
    let claude = stand_in_claude(&scratch.dir, 600);
    type_text(&state, &block, &format!("{} -c '{}' {} 600\n", claude[0], claude[2], claude[3]));
    wait_block(&state, &block, "the stand-in agent", Duration::from_secs(10), |b| b["agent"] == json!("claude"));
    // Ctrl+C ends it; then the shell exits with a code.
    type_text(&state, &block, "\x03");
    wait_block(&state, &block, "the agent to end", Duration::from_secs(10), |b| b["agent"].is_null());
    type_text(&state, &block, "exit 5\n");
    let b = wait_block(&state, &block, "the exit", Duration::from_secs(10), |b| !b["exited"].is_null());
    assert_eq!(b["exited"], json!(5));
    // The holder took the acknowledgement and left.
    scratch.assert_no_holders(Duration::from_secs(5));
    state.shutdown_all();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn closing_a_tab_leaves_the_shared_holder_and_other_terminals_running() {
    let scratch = Scratch::new("stop");
    let state = server_with_holders(&scratch.dir);
    let first = new_session(&state, &scratch.dir, &["/bin/sh", "-c", "trap '' INT; sleep 600"]);
    let second = new_session(&state, &scratch.dir, &["/bin/cat"]);
    let third = new_session(&state, &scratch.dir, &["/bin/sh"]);
    let pid = |b: &str| block_json(&state, b)["pid"].as_i64().unwrap() as i32;
    let (p1, p2, p3) = (pid(&first), pid(&second), pid(&third));
    let h1 = holder_of(&state, &first).unwrap()["holder_pid"].as_i64().unwrap() as i32;
    scratch.assert_holders(&[h1]);
    for block in [&second, &third] {
        assert_eq!(holder_of(&state, block).unwrap()["holder_pid"], json!(h1));
    }

    // Closing one tab retires just its terminal.
    rpc(&state, "block.close", json!({ "block_id": first }));
    assert!(wait_gone(p1, Duration::from_secs(5)), "the program ended");
    assert!(alive(h1));
    assert!(alive(p2) && alive(p3));
    assert_eq!(scratch.holder_pids(), vec![h1]);
    type_text(&state, &second, "still-here\n");
    wait_screen(&state, &second, "still-here", Duration::from_secs(5));

    // Stopping for real: every program and holder ends before shutdown_all returns.
    state.shutdown_all();
    assert!(wait_gone(p2, Duration::from_secs(2)) && wait_gone(p3, Duration::from_secs(2)));
    scratch.assert_no_holders(Duration::from_secs(1));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn without_holders_the_server_starts_terminals_itself() {
    if std::env::var_os(fugue_server::state::holder_config_test_env()).is_some() {
        return; // the suites' run against holders
    }
    let scratch = Scratch::new("dir");
    let state = fugue_server::ServerState::new(scratch.dir.clone(), None);
    let block = new_session(&state, &scratch.dir, &["/bin/cat"]);
    assert!(holder_of(&state, &block).is_none());
    let info = rpc(&state, "server.info", json!({}));
    assert_eq!(info["pty_holders"]["enabled"], json!(false));
    assert_eq!(info["pty_holders"]["direct_blocks"], json!(1));
    assert_eq!(info["pty_holders"]["terminals_survive_restart"], json!(false));
    assert!(scratch.holder_pids().is_empty());
    state.shutdown_all();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_host_crash_recovers_live_terminals_from_the_servers_masters() {
    let scratch = Scratch::new("rescue");
    let state = server_with_holders(&scratch.dir);
    let blocks = [
        new_session(&state, &scratch.dir, &["/bin/cat"]),
        new_session(&state, &scratch.dir, &["/bin/cat"]),
    ];
    let pids = blocks.each_ref().map(|b| block_json(&state, b)["pid"].as_i64().unwrap() as i32);
    let host = holder_of(&state, &blocks[0]).unwrap()["holder_pid"].as_i64().unwrap() as i32;
    scratch.assert_holders(&[host]);
    for b in &blocks {
        assert_eq!(holder_of(&state, b).unwrap()["holder_pid"], host);
        type_text(&state, b, "before-crash\n");
        wait_screen(&state, b, "before-crash", Duration::from_secs(5));
    }
    assert_eq!(unsafe { libc::kill(host, libc::SIGKILL) }, 0);
    let deadline = Instant::now() + Duration::from_secs(15);
    for (i, b) in blocks.iter().enumerate() {
        while holder_of(&state, b).unwrap()["holder_pid"] == host {
            assert!(block_json(&state, b)["exited"].is_null(), "terminal {i} lost its program");
            assert!(Instant::now() < deadline, "no replacement host");
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(alive(pids[i]));
        assert_eq!(block_json(&state, b)["pid"], pids[i]);
        type_text(&state, b, "after-crash\n");
        let screen = wait_screen(&state, b, "after-crash", Duration::from_secs(5));
        assert!(screen.contains("before-crash"));
    }
    assert_eq!(scratch.holder_pids().len(), 1);
    state.shutdown_all();
    scratch.assert_no_holders(Duration::from_secs(5));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_late_session_create_cannot_leave_a_host_after_the_server_stops() {
    let scratch = Scratch::new("late");
    let state = server_with_holders(&scratch.dir);
    state.shutdown_all();
    // A remote client can still be sending its initial session.create as its server stops.
    let late = state.create_session(None, Some(scratch.dir.to_string_lossy().into_owned()), Some(vec!["/bin/cat".into()]), 80, 24);
    assert!(late.is_err());
    scratch.assert_no_holders(Duration::from_secs(2));
}

/// A staged `fugue-server` subprocess started strictly inside a `/tmp` scratch directory with
/// an isolated environment, so any responsibility-disclaimed holder it spawns never inherits the
/// repository `cwd`, user `HOME`/`PATH`/`SHELL`, or build-time `LC_RPATH` entries.
#[cfg(target_os = "macos")]
struct IsolatedServerProc {
    child: std::process::Child,
    dir: std::path::PathBuf,
}

#[cfg(target_os = "macos")]
impl IsolatedServerProc {
    fn start(dir: &std::path::Path, exe: &std::path::Path) -> Self {
        let log = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(dir.join("server.log"))
            .unwrap();
        let mut cmd = std::process::Command::new(exe);
        configure_isolated_command(&mut cmd, dir);
        let child = cmd
            .args(["--state-dir", &dir.to_string_lossy(), "--http-bind", "none", "--relay", "none"])
            .env("FUGUE_PTY_HOLDERS", "1")
            .env("FUGUE_CODEX_APP_SERVER", "0")
            .stdin(std::process::Stdio::null())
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
        panic!(
            "the isolated server did not answer; log: {}",
            std::fs::read_to_string(self.dir.join("server.log")).unwrap_or_default()
        );
    }

    fn rpc(&self, method: &str, params: serde_json::Value) -> serde_json::Value {
        let mut s = fugue_cli::framed::FramedSocket::open(&self.socket(), Duration::from_secs(3))
            .expect("isolated server answers");
        match s.rpc(method, params) {
            Ok(v) => v,
            Err(fugue_cli::framed::RpcError::Refused(f)) => panic!("{method} refused: {}", f.message),
            Err(fugue_cli::framed::RpcError::Unavailable) => panic!("{method}: no answer"),
        }
    }

    fn shutdown_and_wait(&mut self) {
        let _ = self.rpc("server.shutdown", json!({}));
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if self.child.try_wait().ok().flatten().is_some() {
                return;
            }
            std::thread::sleep(Duration::from_millis(30));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[cfg(target_os = "macos")]
impl Drop for IsolatedServerProc {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// macOS TCC responsibility policy:
/// 1. Standalone dev/test binary (outside `.app`, no sibling `Fugue Host`) keeps its caller's
///    responsibility instead of disclaiming to itself.
/// 2. Binary inside `<Name>.app/Contents/MacOS/` disclaims to itself.
/// 3. Binary beside a sibling `Fugue Host` launches `Fugue Host` and disclaims to it.
///
/// Cases 2 and 3 stage self-contained binaries under `/tmp` (with `../Frameworks/libghostty-vt.dylib`
/// and build-time `LC_RPATH` entries stripped) and launch them with isolated `/tmp` `cwd` and
/// `/usr/bin:/bin` environment so macOS never prompts for protected folders (e.g. `~/Documents`).
#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn holder_disclaim_follows_app_bundle_and_sibling_fugue_host_policy() {
    let me = fugue_pty::holder::responsible_executable(std::process::id() as i32)
        .and_then(|p| std::fs::canonicalize(p).ok());
    let Some(me) = me else {
        eprintln!("responsibility cannot be read here; skipped");
        return;
    };
    let canon = |pid: i32| {
        fugue_pty::holder::responsible_executable(pid)
            .and_then(|p| std::fs::canonicalize(p).ok())
    };

    // Case 1: plain target/debug/fugue-server (not in .app, no sibling Fugue Host) -> inherits `me`.
    {
        let scratch = Scratch::new("nodisc");
        let state = server_with_holders(&scratch.dir);
        let block = new_session(&state, &scratch.dir, &["/bin/cat"]);
        let info = holder_of(&state, &block).expect("holder runs");
        let holder_pid = info["holder_pid"].as_i64().unwrap() as i32;
        let child_pid = info["child_pid"].as_i64().unwrap() as i32;
        let dev_exe = std::fs::canonicalize(server_exe()).unwrap();
        let holder_resp = canon(holder_pid);
        let child_resp = canon(child_pid);
        state.shutdown_all();
        scratch.assert_no_holders(Duration::from_secs(5));
        assert_ne!(
            holder_resp.as_ref(),
            Some(&dev_exe),
            "dev/test fugue-server outside .app must not disclaim responsibility to itself"
        );
        assert_eq!(holder_resp, Some(me.clone()), "dev/test holder must inherit caller responsibility");
        assert_eq!(child_resp, Some(me.clone()), "dev/test terminal child must inherit caller responsibility");
    }

    // Case 2: inside `.app/Contents/MacOS/` -> disclaims to the bundled executable.
    {
        let scratch = Scratch::new("inapp");
        let app_exe = stage_isolated_server(&scratch.dir, "Fake.app/Contents/MacOS/fugue-server");
        let mut server = IsolatedServerProc::start(&scratch.dir, &app_exe);
        let created = server.rpc(
            "session.create",
            json!({ "cwd": scratch.dir, "command": ["/bin/cat"], "cols": 80, "rows": 24 }),
        );
        let block = created["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        let info = server.rpc("server.info", json!({}));
        let holder = info["pty_holders"]["blocks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|b| b["block_id"] == json!(block))
            .cloned()
            .expect("holder runs");
        let holder_pid = holder["holder_pid"].as_i64().unwrap() as i32;
        let child_pid = holder["child_pid"].as_i64().unwrap() as i32;
        let expected = std::fs::canonicalize(&app_exe).unwrap();
        let holder_resp = canon(holder_pid);
        let child_resp = canon(child_pid);
        server.shutdown_and_wait();
        scratch.assert_no_holders(Duration::from_secs(5));
        assert_eq!(holder_resp, Some(expected.clone()), "bundled holder must disclaim to itself");
        assert_eq!(child_resp, Some(expected), "bundled terminal child must attribute to the holder");
    }

    // Case 3: outside `.app`, beside a sibling `Fugue Host` -> disclaims to `Fugue Host`.
    {
        let scratch = Scratch::new("hostbin");
        let server_copy = stage_isolated_server(&scratch.dir, "bin/Fugue Server");
        let host_copy = stage_isolated_server(&scratch.dir, "bin/Fugue Host");
        let mut server = IsolatedServerProc::start(&scratch.dir, &server_copy);
        let created = server.rpc(
            "session.create",
            json!({ "cwd": scratch.dir, "command": ["/bin/cat"], "cols": 80, "rows": 24 }),
        );
        let block = created["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
        let info = server.rpc("server.info", json!({}));
        let holder = info["pty_holders"]["blocks"]
            .as_array()
            .unwrap()
            .iter()
            .find(|b| b["block_id"] == json!(block))
            .cloned()
            .expect("holder runs");
        let holder_pid = holder["holder_pid"].as_i64().unwrap() as i32;
        let child_pid = holder["child_pid"].as_i64().unwrap() as i32;
        let expected = std::fs::canonicalize(&host_copy).unwrap();
        let holder_resp = canon(holder_pid);
        let child_resp = canon(child_pid);
        server.shutdown_and_wait();
        scratch.assert_no_holders(Duration::from_secs(5));
        assert_eq!(holder_resp, Some(expected.clone()), "sibling Fugue Host must disclaim to itself");
        assert_eq!(child_resp, Some(expected), "terminal child under sibling Fugue Host must attribute to Fugue Host");
    }
}
