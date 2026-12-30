//! Shared by the PTY holder tests: short scratch directories (holder sockets must fit `sun_path`),
//! cleanup of every holder a test started even when it fails, the check that none is left, and
//! macOS TCC isolation helpers for tests that spawn responsibility-disclaimed processes.
//!
//! Convention: any test process that disclaims macOS TCC responsibility (`disclaim_responsibility`,
//! `.app/Contents/MacOS/`, or a sibling `Fugue Host`) MUST stage its binary and `libghostty-vt.dylib`
//! under `/tmp` with build-time `LC_RPATH` entries removed (`stage_isolated_server`) and run with
//! `cwd`, `HOME`, `PATH`, `SHELL`, and child commands restricted to `/tmp` and `/usr/bin:/bin`
//! (`configure_isolated_command` / `isolated_env`). See `tests/README.md`.
#![allow(dead_code)]

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// The server binary the holders run (`fugue-server pty-holder`).
pub fn server_exe() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_fugue-server"))
}

/// Environment restricted to `dir` (under `/tmp`) and system directories so a
/// responsibility-disclaimed process never inherits user `HOME`, `PATH`, login shell rcfiles,
/// or repository paths inside macOS TCC-protected folders.
pub fn isolated_env(dir: &Path) -> HashMap<String, String> {
    let d = dir.to_string_lossy().into_owned();
    HashMap::from([
        ("HOME".into(), d.clone()),
        ("PATH".into(), "/usr/bin:/bin".into()),
        ("SHELL".into(), "/bin/sh".into()),
        ("ZDOTDIR".into(), d.clone()),
        ("PWD".into(), d),
        ("TMPDIR".into(), "/tmp".into()),
        ("FUGUE_REMOTES_FILE".into(), "none".into()),
    ])
}

/// Configures `cmd` to run inside `dir` with an environment strictly restricted to `dir`
/// and `/usr/bin:/bin`.
pub fn configure_isolated_command(cmd: &mut std::process::Command, dir: &Path) {
    cmd.current_dir(dir).env_clear();
    for (k, v) in isolated_env(dir) {
        cmd.env(k, v);
    }
}

/// Stages a copy of `server_exe()` at `base.join(rel_exe)` that can disclaim macOS TCC
/// responsibility without touching the repository or any TCC-protected folder:
/// - copies `libghostty-vt.dylib` into `../Frameworks/` next to the staged binary when linked;
/// - deletes every build-time non-`@` `LC_RPATH` entry (such as `<repo>/.cache/ghostty-vt/lib`);
/// - asserts no non-`@` `LC_RPATH` entry remains;
/// - ad-hoc re-signs the modified Mach-O binary.
///
/// `rel_exe` must sit at least two components beneath `base` (e.g. `"bin/fugue-server"` or
/// `"Fake.app/Contents/MacOS/fugue-server"`) so `../Frameworks` stays inside `base`.
pub fn stage_isolated_server(base: &Path, rel_exe: &str) -> PathBuf {
    let dest = base.join(rel_exe);
    let bin_dir = dest.parent().expect("staged executable must have a parent directory");
    std::fs::create_dir_all(bin_dir).unwrap();
    std::fs::copy(server_exe(), &dest).unwrap();

    #[cfg(target_os = "macos")]
    {
        let abs_rpaths = non_at_rpaths(&dest);
        if links_rpath_ghostty_vt(&dest) {
            let frameworks = bin_dir
                .parent()
                .expect("staged executable must have a grandparent directory for ../Frameworks")
                .join("Frameworks");
            assert!(
                frameworks.starts_with(base),
                "../Frameworks ({}) must stay inside scratch base ({})",
                frameworks.display(),
                base.display()
            );
            std::fs::create_dir_all(&frameworks).unwrap();
            let staged_dylib = frameworks.join("libghostty-vt.dylib");
            if !staged_dylib.exists() {
                let source_dylib = find_ghostty_vt_dylib(&abs_rpaths);
                let real_dylib = std::fs::canonicalize(&source_dylib).unwrap_or(source_dylib);
                std::fs::copy(&real_dylib, &staged_dylib).unwrap();
            }
        }

        for rpath in &abs_rpaths {
            let out = std::process::Command::new("/usr/bin/install_name_tool")
                .args(["-delete_rpath", rpath])
                .arg(&dest)
                .output()
                .expect("run install_name_tool");
            assert!(
                out.status.success(),
                "install_name_tool -delete_rpath {rpath} failed: {}",
                String::from_utf8_lossy(&out.stderr)
            );
        }

        let remaining = non_at_rpaths(&dest);
        assert!(
            remaining.is_empty(),
            "staged binary {} still has non-@ LC_RPATH entries: {remaining:?}",
            dest.display()
        );

        let sign = std::process::Command::new("/usr/bin/codesign")
            .args(["--force", "--sign", "-"])
            .arg(&dest)
            .output()
            .expect("run codesign");
        assert!(
            sign.status.success(),
            "codesign failed for {}: {}",
            dest.display(),
            String::from_utf8_lossy(&sign.stderr)
        );
    }

    dest
}

#[cfg(target_os = "macos")]
fn links_rpath_ghostty_vt(binary: &Path) -> bool {
    let out = std::process::Command::new("/usr/bin/otool")
        .arg("-L")
        .arg(binary)
        .output()
        .expect("run otool -L");
    assert!(
        out.status.success(),
        "otool -L {} failed: {}",
        binary.display(),
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).contains("@rpath/libghostty-vt.dylib")
}

#[cfg(target_os = "macos")]
fn non_at_rpaths(binary: &Path) -> Vec<String> {
    let out = std::process::Command::new("/usr/bin/otool")
        .arg("-l")
        .arg(binary)
        .output()
        .expect("run otool -l");
    assert!(
        out.status.success(),
        "otool -l {} failed: {}",
        binary.display(),
        String::from_utf8_lossy(&out.stderr)
    );
    let stdout = String::from_utf8_lossy(&out.stdout);
    let mut in_rpath = false;
    let mut rpaths = Vec::new();
    for line in stdout.lines() {
        let trimmed = line.trim();
        if let Some(cmd) = trimmed.strip_prefix("cmd ") {
            in_rpath = cmd.trim() == "LC_RPATH";
            continue;
        }
        if in_rpath {
            if let Some(rest) = trimmed.strip_prefix("path ") {
                let path = rest.rsplit_once(" (offset ").map_or(rest, |(p, _)| p).trim();
                if !path.is_empty() && !path.starts_with('@') {
                    rpaths.push(path.to_string());
                }
                in_rpath = false;
            }
        }
    }
    rpaths
}

#[cfg(target_os = "macos")]
fn find_ghostty_vt_dylib(rpaths: &[String]) -> PathBuf {
    for dir in rpaths {
        let candidate = Path::new(dir).join("libghostty-vt.dylib");
        if candidate.exists() {
            return candidate;
        }
    }
    if let Some(dir) = std::env::var_os("FUGUE_GHOSTTY_VT_DIR") {
        let candidate = PathBuf::from(dir).join("lib/libghostty-vt.dylib");
        if candidate.exists() {
            return candidate;
        }
    }
    let fallback = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../.cache/ghostty-vt/lib/libghostty-vt.dylib");
    assert!(
        fallback.exists(),
        "could not locate libghostty-vt.dylib from LC_RPATH ({rpaths:?}), FUGUE_GHOSTTY_VT_DIR, or {}",
        fallback.display()
    );
    fallback
}

/// A scratch directory under /tmp, short enough for holder sockets, removed with every holder
/// whose socket is in it when dropped.
pub struct Scratch {
    pub dir: PathBuf,
}

impl Scratch {
    pub fn new(tag: &str) -> Self {
        let id = &uuid::Uuid::new_v4().simple().to_string()[..8];
        let dir = PathBuf::from(format!("/tmp/fh-{tag}-{id}"));
        std::fs::create_dir_all(&dir).unwrap();
        Self { dir }
    }

    pub fn holders_dir(&self) -> PathBuf {
        self.dir.join("holders")
    }

    /// The holder processes whose socket is in this directory (by their arguments).
    pub fn holder_pids(&self) -> Vec<i32> {
        fugue_pty::holder::reap_now();
        holder_pids_under(&self.dir)
    }

    /// Fails unless exactly `expected` (in order) are the holders of this directory within a few
    /// seconds. Not at once: a program just started in a terminal is a copy of its host, with the
    /// host's arguments, until it runs its own file, and its start is reported before that.
    pub fn assert_holders(&self, expected: &[i32]) {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let running = self.holder_pids();
            if running == expected {
                return;
            }
            assert!(Instant::now() < deadline, "holders of {}: {running:?}, not {expected:?}", self.dir.display());
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    /// Fails unless no holder of this directory runs within `within`.
    pub fn assert_no_holders(&self, within: Duration) {
        let deadline = Instant::now() + within;
        loop {
            let left = self.holder_pids();
            if left.is_empty() {
                return;
            }
            if Instant::now() >= deadline {
                panic!("holders still running for {}: {left:?}", self.dir.display());
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Scratch {
    /// The app-server keepers whose socket is in this directory, and the (fake) app-servers whose
    /// token file is.
    pub fn keeper_pids(&self) -> Vec<i32> {
        fugue_pty::holder::reap_now();
        pids_matching(&format!("app-server-keeper --socket {}/", self.dir.display()))
    }

    pub fn app_server_pids(&self) -> Vec<i32> {
        pids_matching(&format!("--ws-token-file {}/", self.dir.display()))
    }

    /// Fails unless no holder, keeper or app-server of this directory runs within `within`.
    pub fn assert_no_strays(&self, within: Duration) {
        self.assert_no_holders(within);
        let deadline = Instant::now() + within;
        loop {
            let (keepers, servers) = (self.keeper_pids(), self.app_server_pids());
            if keepers.is_empty() && servers.is_empty() {
                return;
            }
            if Instant::now() >= deadline {
                panic!("still running for {}: keepers {keepers:?}, app-servers {servers:?}", self.dir.display());
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        // Only processes whose arguments name this directory: holders, keepers and app-servers
        // this test started. A holder's program gets the terminal's hangup when the holder (the
        // last master) goes.
        //
        // A server still running (a test that failed before stopping it) hands the terminals of
        // a holder that died to a replacement at once (`recover_holder`), which would outlive the
        // test and wait a day for a server (`DEFAULT_ORPHAN_TIMEOUT`). So: kill until none is left
        // twice in a row, the directory gone after the first round (a replacement needs the
        // holder's metadata in it).
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut quiet = 0;
        while quiet < 2 && Instant::now() < deadline {
            let mut pids = holder_pids_under(&self.dir);
            pids.extend(pids_matching(&format!("app-server-keeper --socket {}/", self.dir.display())));
            pids.extend(pids_matching(&format!("--ws-token-file {}/", self.dir.display())));
            quiet = if pids.is_empty() { quiet + 1 } else { 0 };
            for pid in pids {
                unsafe { libc::kill(pid, libc::SIGKILL) };
            }
            std::thread::sleep(Duration::from_millis(50));
            fugue_pty::holder::reap_now();
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }
}

pub fn holder_pids_under(dir: &Path) -> Vec<i32> {
    pids_matching(&format!("pty-holder --socket {}/", dir.display()))
}

/// Processes whose command line contains `pattern` (not this one).
pub fn pids_matching(pattern: &str) -> Vec<i32> {
    let out = std::process::Command::new("/usr/bin/pgrep").arg("-f").arg("--").arg(pattern).output();
    let Ok(out) = out else { return Vec::new() };
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(|l| l.trim().parse().ok())
        .filter(|pid: &i32| *pid != std::process::id() as i32)
        .collect()
}

pub fn alive(pid: i32) -> bool {
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

/// Waits until `pid` is gone (reaping it when it is this process's child).
pub fn wait_gone(pid: i32, within: Duration) -> bool {
    let deadline = Instant::now() + within;
    while Instant::now() < deadline {
        fugue_pty::holder::reap_now();
        let mut status = 0;
        let r = unsafe { libc::waitpid(pid, &mut status, libc::WNOHANG) };
        if r == pid || !alive(pid) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    !alive(pid)
}

// MARK: - A server with holders

use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::state::HolderConfig;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::sync::Arc;

pub fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

/// A server in `dir` (in this process) whose terminals start in holders running the built binary.
pub fn server_with_holders(dir: &Path) -> Arc<ServerState> {
    let state = ServerState::new(dir.to_path_buf(), None);
    state.enable_pty_holders(HolderConfig::new(server_exe()));
    state
}

/// A block in `server.state`.
pub fn block_json(state: &Arc<ServerState>, block_id: &str) -> Value {
    let snap = rpc(state, "server.state", json!({}));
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

/// A new session running `command`; its block id.
pub fn new_session(state: &Arc<ServerState>, cwd: &Path, command: &[&str]) -> String {
    let session = rpc(
        state,
        "session.create",
        json!({ "cwd": cwd.to_string_lossy(), "command": command, "cols": 80, "rows": 24 }),
    );
    session["windows"][0]["blocks"][0]["block_id"].as_str().unwrap().to_string()
}

/// The block's screen with its scrollback, once it contains `needle`.
pub fn wait_screen(state: &Arc<ServerState>, block_id: &str, needle: &str, within: Duration) -> String {
    let deadline = Instant::now() + within;
    loop {
        let text = state.get_block(block_id).expect("block").format_plain(true, true).unwrap_or_default();
        if text.contains(needle) {
            return text;
        }
        assert!(Instant::now() < deadline, "waiting for {needle:?}; screen: {text:?}");
        std::thread::sleep(Duration::from_millis(30));
    }
}

/// Polls the block's `server.state` entry until `pred` holds.
pub fn wait_block(state: &Arc<ServerState>, block_id: &str, what: &str, within: Duration, pred: impl Fn(&Value) -> bool) -> Value {
    let deadline = Instant::now() + within;
    loop {
        let b = block_json(state, block_id);
        if pred(&b) {
            return b;
        }
        assert!(Instant::now() < deadline, "waiting for {what}: {b}");
        std::thread::sleep(Duration::from_millis(50));
    }
}

pub fn type_text(state: &Arc<ServerState>, block_id: &str, text: &str) {
    state.get_block(block_id).expect("block").write_input(text.as_bytes()).unwrap();
}

/// A stand-in Claude Code (a link named `claude` to sleep) that reads its input raw, as an
/// agent's terminal UI does; the command to run it for `secs` seconds.
pub fn stand_in_claude(dir: &Path, secs: u32) -> Vec<String> {
    let sleep = ["/bin/sleep", "/usr/bin/sleep"].into_iter().find(|p| Path::new(p).exists()).expect("sleep");
    let link = dir.join("claude");
    if !link.exists() {
        std::os::unix::fs::symlink(sleep, &link).unwrap();
    }
    vec![
        "/bin/sh".into(),
        "-c".into(),
        "stty -icanon -echo; exec \"$0\" \"$@\"".into(),
        link.to_string_lossy().into_owned(),
        secs.to_string(),
    ]
}

/// The `pty_holders` entry of `server.info` for `block_id`.
pub fn holder_of(state: &Arc<ServerState>, block_id: &str) -> Option<Value> {
    let info = rpc(state, "server.info", json!({}));
    info["pty_holders"]["blocks"].as_array()?.iter().find(|b| b["block_id"] == json!(block_id)).cloned()
}
