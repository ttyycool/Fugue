//! Restarting the server of an installed Mac app, whose process also has the menu bar item: it
//! goes on as a new process, because the menu bar refuses the item of an image exec'd in place
//! (`mac_menu.rs`), and keeps its terminals like any restart.
//!
//! The bundle is a stand-in: the built server under the bundle's name, and a menu library that
//! only writes down which process loaded it. No AppKit, nothing in the menu bar. As a bundle it
//! answers to macOS for itself: nothing of it may touch the checkout (`tests/README.md`).
#![cfg(target_os = "macos")]

mod holder_support;

use fugue_cli::framed::FramedSocket;
use holder_support::*;
use serde_json::{json, Value};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// The restart's own variable must be gone from the server by then: what it starts inherits it.
const MENU: &str = r#"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
void fugue_server_menu_run(int integrated) {
    FILE *log = fopen(getenv("FUGUE_TEST_MENU_LOG"), "a");
    fprintf(log, getenv("FUGUE_SERVER_RELAUNCHED") ? "%d still has the variable\n" : "%d\n", getpid());
    fclose(log);
    for (;;) pause();
}
"#;

/// `Fugue Server.app` in `dir`; its executable.
fn stand_in_bundle(dir: &Path) -> PathBuf {
    let exe = stage_isolated_server(dir, "Fugue Server.app/Contents/MacOS/Fugue Server");
    let frameworks = dir.join("Fugue Server.app/Contents/Frameworks");
    std::fs::create_dir_all(&frameworks).unwrap();
    let source = dir.join("menu.c");
    std::fs::write(&source, MENU).unwrap();
    let cc = Command::new("/usr/bin/cc")
        .args(["-dynamiclib", "-o"])
        .arg(frameworks.join("libFugueServerMenu.dylib"))
        .arg(&source)
        .output()
        .unwrap();
    assert!(cc.status.success(), "{}", String::from_utf8_lossy(&cc.stderr));
    exe
}

/// The servers of one state directory, whichever process runs now; killed when dropped.
struct Servers {
    dir: PathBuf,
}

impl Servers {
    /// Starts one as an app does, `prepare` changing how.
    fn start(&self, prepare: impl FnOnce(&mut Command)) -> Child {
        let log = std::fs::OpenOptions::new().create(true).append(true).open(self.dir.join("server.log")).unwrap();
        let mut command = Command::new(stand_in_bundle(&self.dir));
        configure_isolated_command(&mut command, &self.dir);
        command
            .args(["--state-dir", &self.dir.to_string_lossy(), "--http-bind", "none", "--relay", "none"])
            // Without its control socket named, `--http-bind` means headless.
            .args(["--control-socket", &self.dir.join("control.sock").to_string_lossy()])
            .env("FUGUE_TEST_MENU_LOG", self.dir.join("menus"))
            .env("FUGUE_CODEX_APP_SERVER", "0")
            .env("FUGUE_PTY_HOLDERS", "1")
            .stdin(Stdio::null())
            .stdout(log.try_clone().unwrap())
            .stderr(log);
        prepare(&mut command);
        command.spawn().unwrap()
    }

    fn call(&self, method: &str, params: Value) -> Option<Value> {
        FramedSocket::open(&self.dir.join("server.sock").to_string_lossy(), Duration::from_secs(2))?.rpc(method, params).ok()
    }

    /// The pid and start of a server started after `started`, and its `server.info`.
    fn next(&self, started: i64) -> (i32, i64, Value) {
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            if let Some(info) = self.call("server.info", json!({})).filter(|i| i["started_at_ms"].as_i64() > Some(started)) {
                return (info["server_pid"].as_i64().unwrap() as i32, info["started_at_ms"].as_i64().unwrap(), info);
            }
            assert!(Instant::now() < deadline, "no server; log: {}", self.log());
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn log(&self) -> String {
        std::fs::read_to_string(self.dir.join("server.log")).unwrap_or_default()
    }

    /// The processes that loaded the menu, in order, once there are `count`.
    fn menus(&self, count: usize) -> Vec<i32> {
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let text = std::fs::read_to_string(self.dir.join("menus")).unwrap_or_default();
            let pids: Vec<i32> = text.lines().map(|l| l.parse().unwrap_or_else(|_| panic!("{l}"))).collect();
            if pids.len() >= count {
                return pids;
            }
            assert!(Instant::now() < deadline, "menus {pids:?}; log: {}", self.log());
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    fn program(&self, block: &str) -> i32 {
        let state = self.call("server.state", json!({})).unwrap();
        let sessions = state["sessions"].as_array().unwrap();
        let mut blocks = sessions.iter().flat_map(|s| s["windows"].as_array().unwrap()).flat_map(|w| w["blocks"].as_array().unwrap());
        let block = blocks.find(|b| b["block_id"] == json!(block)).unwrap_or_else(|| panic!("{block} not in {state}"));
        block["pid"].as_i64().unwrap() as i32
    }

    fn command(&self, name: &str) {
        let out = Command::new(server_exe()).args([name, "--state-dir", &self.dir.to_string_lossy()]).output().unwrap();
        assert!(out.status.success(), "{name}: {}", String::from_utf8_lossy(&out.stderr));
    }
}

impl Drop for Servers {
    fn drop(&mut self) {
        for pid in pids_matching(&format!("--state-dir {} ", self.dir.display())) {
            unsafe { libc::kill(pid, libc::SIGKILL) };
        }
    }
}

#[test]
fn a_server_with_the_menu_restarts_as_a_new_process_and_keeps_its_terminals() {
    let scratch = Scratch::new("menu");
    let dir = scratch.dir.clone();
    let servers = Servers { dir: dir.clone() };
    let mut first = servers.start(|_| {});
    let (a, started, _) = servers.next(0);
    assert_eq!((a, servers.menus(1)), (first.id() as i32, vec![a]), "a fresh start stays in its process");
    let counter = ["/bin/sh", "-c", "i=0; while :; do i=$((i+1)); echo \"tick $i\"; sleep 0.1; done"];
    let session = servers.call("session.create", json!({ "cwd": dir, "command": counter, "cols": 80, "rows": 24 })).unwrap();
    let block = session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string();
    let program = servers.program(&block);

    // The menu's Restart Server.
    servers.call("server.restart", json!({ "keep_terminals": true, "relaunch": true })).unwrap();
    let (b, started, info) = servers.next(started);
    assert_ne!(b, a, "a new process; log: {}", servers.log());
    assert_eq!(servers.menus(2), [a, b], "the old process does not load the menu again");
    assert!(first.wait().unwrap().success());
    assert_eq!(unsafe { libc::getsid(b) }, b, "in a session of its own");
    assert_eq!(servers.log().matches("fugue-server UDS listening").count(), 2, "one log: {}", servers.log());
    // The terminal went over: the same program, its output without a gap.
    assert_eq!((&info["pty_holders"]["last_start"]["source"], servers.program(&block)), (&json!("handoff"), program));
    std::thread::sleep(Duration::from_millis(500));
    let screen = servers.call("block.capture", json!({ "block_id": block, "trim": true, "unwrap": true })).unwrap();
    let ticks = screen["output"].as_str().unwrap().lines().filter_map(|l| l.trim().strip_prefix("tick ")?.parse().ok());
    let ticks: Vec<u64> = ticks.collect();
    assert!(ticks.len() > 5 && ticks.windows(2).all(|t| t[1] == t[0] + 1), "{ticks:?}");

    // Again at once, by the signal, and by the command, which waits for the next server.
    unsafe { libc::kill(b, libc::SIGUSR2) };
    let (c, started, _) = servers.next(started);
    servers.command("restart");
    let (d, _, _) = servers.next(started);
    assert_eq!(servers.menus(4), [a, b, c, d]);
    assert!(wait_gone(b, Duration::from_secs(5)) && wait_gone(c, Duration::from_secs(5)));
    assert_eq!(servers.program(&block), program);

    servers.command("stop");
    assert!(wait_gone(d, Duration::from_secs(5)) && wait_gone(program, Duration::from_secs(3)));
    scratch.assert_no_holders(Duration::from_secs(2));
}

#[test]
fn a_server_that_cannot_start_a_process_goes_on_in_its_own() {
    let scratch = Scratch::new("menu1");
    let servers = Servers { dir: scratch.dir.clone() };
    // This user runs more processes than the server may have: a start fails, an exec does not.
    let mut server = servers.start(|command| unsafe {
        command.pre_exec(|| {
            let mut limit = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
            libc::getrlimit(libc::RLIMIT_NPROC, &mut limit);
            limit.rlim_cur = 1;
            if libc::setrlimit(libc::RLIMIT_NPROC, &limit) == 0 { Ok(()) } else { Err(std::io::Error::last_os_error()) }
        });
    });
    let (pid, started, _) = servers.next(0);
    servers.call("server.restart", json!({ "keep_terminals": true, "relaunch": true })).unwrap();
    let (again, _, _) = servers.next(started);
    assert_eq!((again, server.try_wait().unwrap()), (pid, None));
    assert!(servers.log().contains("going on in this one"), "{}", servers.log());
    assert_eq!(servers.menus(2), [pid, pid]);
}
