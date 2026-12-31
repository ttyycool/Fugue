//! Real, isolated named pipes and ConPTYs. No desktop menu, network
//! listener, default profile or installed service is used.
#![cfg(windows)]

use fugue_cli::framed::FramedSocket;
use fugue_server::app_server::keeper;
use serde_json::{json, Value};
use std::{
    fs,
    os::windows::process::CommandExt,
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant},
};
use windows_sys::Win32::{Foundation::CloseHandle, System::Threading::*};

const WAIT: Duration = Duration::from_secs(12);
const SERVER: &str = env!("CARGO_BIN_EXE_fugue-server");

fn until(mut ok: impl FnMut() -> bool) {
    let end = Instant::now() + WAIT;
    while !ok() {
        assert!(Instant::now() < end, "timeout waiting for isolated host");
        thread::sleep(Duration::from_millis(40));
    }
}

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("fugue-host-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&dir).unwrap();
        Self(dir)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn image(pid: i32) -> Option<PathBuf> {
    unsafe {
        let h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32);
        if h.is_null() {
            return None;
        }
        let mut buf = vec![0; 32768];
        let mut len = buf.len() as u32;
        let mut code = 0;
        let live = GetExitCodeProcess(h, &mut code) != 0
            && code == 259
            && QueryFullProcessImageNameW(h, 0, buf.as_mut_ptr(), &mut len) != 0;
        CloseHandle(h);
        live.then(|| PathBuf::from(String::from_utf16_lossy(&buf[..len as usize])))
    }
}

struct Server(Child, FramedSocket, String);
impl Server {
    fn start(dir: &Path) -> Self {
        let pipe = format!(r"\\.\pipe\fugue-{}-server", uuid::Uuid::new_v4());
        let mut cmd = Command::new(SERVER);
        for (key, _) in std::env::vars_os() {
            if key
                .to_string_lossy()
                .to_ascii_uppercase()
                .starts_with("FUGUE_")
            {
                cmd.env_remove(key);
            }
        }
        let mut child = cmd
            .args([
                "--daemon",
                "--http-bind",
                "none",
                "--socket",
                &pipe,
                "--state-dir",
            ])
            .arg(dir)
            .env("FUGUE_PTY_HOLDERS", "1")
            .creation_flags(0x08000000)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut client = None;
        until(|| {
            assert!(child.try_wait().unwrap().is_none());
            client = FramedSocket::open(&pipe, WAIT);
            client.is_some()
        });
        Self(child, client.unwrap(), pipe)
    }
    fn call(&mut self, method: &str, params: Value) -> Value {
        self.1
            .rpc(method, params)
            .unwrap_or_else(|_| panic!("isolated {method} failed"))
    }
    fn create(&mut self, dir: &Path) -> (Value, Value) {
        let session = self.call(
            "session.create",
            json!({
                "command": ["cmd.exe", "/D", "/Q", "/K"], "cwd": dir, "cols": 100, "rows": 30
            }),
        );
        let id = session["windows"][0]["blocks"][0]["block_id"].clone();
        assert!(id.is_string());
        (session["session_id"].clone(), id)
    }
    fn holder(&mut self, block: &Value) -> (i32, i32) {
        let info = self.call("server.info", json!({}));
        let blocks = info["pty_holders"]["blocks"].as_array().unwrap();
        let h = blocks
            .iter()
            .find(|b| b["block_id"] == *block)
            .expect("block must not fall back to a direct PTY");
        (
            h["holder_pid"].as_i64().unwrap() as i32,
            h["child_pid"].as_i64().unwrap() as i32,
        )
    }
    fn echo(&mut self, block: &Value, text: &str) {
        self.call(
            "block.write",
            json!({"block_id":block, "data":format!("echo {text}\r")}),
        );
        until(|| {
            self.call("block.capture", json!({"block_id":block,"trim":true}))["output"]
                .as_str()
                .is_some_and(|out| out.contains(text))
        });
    }
    fn stop(&mut self, restart: bool) {
        self.call(
            if restart {
                "server.restart"
            } else {
                "server.shutdown"
            },
            json!({"keep_terminals":restart, "relaunch":false}),
        );
        until(|| self.0.try_wait().unwrap().is_some());
    }
}
impl Drop for Server {
    fn drop(&mut self) {
        if self.0.try_wait().ok().flatten().is_none() {
            let _ = self.1.rpc("server.shutdown", json!({}));
            let end = Instant::now() + WAIT;
            while self.0.try_wait().ok().flatten().is_none() {
                if Instant::now() > end {
                    let _ = self.0.kill();
                    let _ = self.0.wait();
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        }
    }
}

#[test]
fn shared_host_survives_handoff_and_exits_after_its_last_terminal() {
    let dir = Scratch::new();
    let mut first = Server::start(&dir.0);
    let (one, a) = first.create(&dir.0);
    let (_, b) = first.create(&dir.0);
    let left = first.holder(&a);
    let right = first.holder(&b);
    assert_ne!(left.1, right.1);
    assert_eq!(left.0, right.0);
    assert_eq!(
        image(left.0).unwrap().canonicalize().unwrap(),
        Path::new(env!("CARGO_BIN_EXE_fugue-host"))
            .canonicalize()
            .unwrap()
    );
    first.echo(&a, "before-handoff");
    first.stop(true);
    let mut second = Server::start(&dir.0);
    assert_eq!(left, second.holder(&a));
    assert_eq!(right, second.holder(&b));
    second.call("session.destroy", json!({"session_id":one}));
    second.echo(&b, "after-handoff");
    let (_, c) = second.create(&dir.0);
    assert_eq!(left.0, second.holder(&c).0);
    second.stop(false);
    until(|| image(left.0).is_none());
}

#[test]
fn automatic_relaunch_preserves_the_isolated_endpoint_and_host() {
    let dir = Scratch::new();
    let mut first = Server::start(&dir.0);
    let (_, block) = first.create(&dir.0);
    let original = first.holder(&block);
    first.call(
        "server.restart",
        json!({"keep_terminals":true,"relaunch":true}),
    );
    until(|| first.0.try_wait().unwrap().is_some());
    let mut socket = None;
    until(|| {
        socket = FramedSocket::open(&first.2, WAIT);
        socket.is_some()
    });
    let mut client = socket.unwrap();
    let info = client.rpc("server.info", json!({})).ok().unwrap();
    let pid = info["server_pid"].as_i64().unwrap() as i32;
    let holder = info["pty_holders"]["blocks"][0].clone();
    assert!(client.rpc("server.shutdown", json!({})).is_ok());
    until(|| image(pid).is_none() && image(original.0).is_none());
    assert_ne!(pid, first.0.id() as i32);
    assert_eq!(holder["holder_pid"], original.0);
    assert_eq!(holder["child_pid"], original.1);
}

#[test]
fn fake_upstream() {
    if std::env::var_os("TEST_FUGUE_FAKE_UPSTREAM").is_some() {
        eprintln!("listening on: ws://127.0.0.1:34567");
        thread::sleep(Duration::from_secs(45));
    }
}

#[test]
fn hosted_agents_share_an_independent_host_and_reattach() {
    let dir = Scratch::new();
    let launch = |port| {
        let paths = keeper::KeeperPaths::new(&dir.0, "codex", port);
        let spec = keeper::StartSpec {
            min_version: 1,
            max_version: 1,
            provider: "codex".into(),
            home: None,
            proxy_port: port,
            program: std::env::current_exe()
                .unwrap()
                .to_string_lossy()
                .into_owned(),
            args: vec![
                "--exact".into(),
                "fake_upstream".into(),
                "--nocapture".into(),
            ],
            env: vec![("TEST_FUGUE_FAKE_UPSTREAM".into(), "1".into())],
            env_remove: vec![],
            cwd: None,
            log: paths.log.to_string_lossy().into_owned(),
            token_file: String::new(),
            record: paths.record.to_string_lossy().into_owned(),
            start_timeout_ms: 5000,
            orphan_timeout_ms: 4000,
        };
        keeper::spawn(Path::new(SERVER), &paths, &spec).unwrap()
    };
    let a = launch(31234);
    let b = launch(31235);
    let pid = a.welcome.keeper_pid;
    assert_eq!(pid, b.welcome.keeper_pid);
    assert_ne!(a.welcome.app_server_pid, b.welcome.app_server_pid);
    keeper::tell(&a.stream, true).unwrap();
    let adopted = keeper::attach(&a.welcome, WAIT).unwrap();
    assert_eq!(a.welcome.app_server_pid, adopted.welcome.app_server_pid);
    keeper::tell(&b.stream, false).unwrap();
    until(|| image(b.welcome.app_server_pid).is_none());
    assert!(image(a.welcome.app_server_pid).is_some());
    keeper::tell(&adopted.stream, false).unwrap();
    until(|| image(pid).is_none());
}
