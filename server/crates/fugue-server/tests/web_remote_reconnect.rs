//! Remote hosts come back by themselves (`remote_web`): a local server (in this process, its
//! retry and heartbeat timings at 1/20 of their length) and "remote" servers run as real
//! `fugue-server` processes on scratch folders and ports, which the tests kill, restart, stop
//! (SIGSTOP) and continue, and a scratch relay (`relay/fugue_relay.py` on its own port and state
//! file) a "Win"-like server tunnels through. Nothing reaches the user's servers, relay or hosts.
#![cfg(unix)]

use fugue_feishu::web_terminal::page_id;
use fugue_protocol::RpcRequest;
use fugue_server::rpc::handle_rpc;
use fugue_server::server_config::CliOverrides;
use fugue_server::ServerState;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Retry waits 100, 200, 400, 800 ms, 1.5 s, then 3 s; a ping every 750 ms, 500 ms to answer.
const SCALE_PERMILLE: u64 = 50;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn short_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..8].to_string()
}

fn temp_dir(kind: &str) -> PathBuf {
    let dir = PathBuf::from(format!("/tmp/fg-rc-{kind}-{}", short_id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// A port that stays free until its server starts, seconds later: not one the system gives to
/// outgoing connections, nor to another test here. The next one is left to the server too, which
/// serves previews on it.
fn free_port() -> u16 {
    static NEXT: std::sync::atomic::AtomicU16 = std::sync::atomic::AtomicU16::new(0);
    let free = |port: u16| std::net::TcpListener::bind(("127.0.0.1", port)).is_ok();
    loop {
        let step = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let port = 20_000 + (std::process::id() % 100) as u16 * 100 + step % 50 * 2;
        if free(port) && free(port + 1) {
            return port;
        }
    }
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).no_proxy().build().unwrap()
}

/// A child process ended (SIGKILL) when dropped, a stopped one continued first.
struct Proc(Child);

impl Proc {
    fn signal(&self, sig: i32) {
        unsafe {
            libc::kill(self.0.id() as i32, sig);
        }
    }
    fn kill(&mut self) {
        self.signal(libc::SIGCONT);
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Drop for Proc {
    fn drop(&mut self) {
        self.kill();
    }
}

fn clean_command(program: &str) -> Command {
    let mut cmd = Command::new(program);
    for (key, _) in std::env::vars_os() {
        let k = key.to_string_lossy();
        if k.starts_with("FUGUE_") || k.to_ascii_lowercase().ends_with("_proxy") {
            cmd.env_remove(key);
        }
    }
    cmd.stdin(Stdio::null()).stdout(Stdio::null());
    cmd
}

/// The real `fugue-server` on `dir`, HTTP on `port` with `token`; `relay`: (relay URL, relay
/// token, tunnel id) to tunnel through.
fn spawn_remote(dir: &Path, port: u16, token: &str, relay: Option<(&str, &str, &str)>) -> Proc {
    let mut cmd = clean_command(env!("CARGO_BIN_EXE_fugue-server"));
    cmd.arg("--state-dir").arg(dir).args(["--http-bind", &format!("127.0.0.1:{port}"), "--auth-token", token]);
    // Its terminals end with it (these hosts are killed): no PTY holders outliving the test.
    cmd.env("FUGUE_PTY_HOLDERS", "0");
    match relay {
        Some((url, relay_token, tunnel)) => {
            cmd.args(["--relay", url, "--relay-auth-token", relay_token, "--tunnel-id", tunnel]);
        }
        None => {
            cmd.args(["--relay", "none"]);
        }
    }
    let log = std::fs::OpenOptions::new().create(true).append(true).open(dir.join("server.err")).unwrap();
    Proc(cmd.stderr(log).spawn().unwrap())
}

async fn until<T>(what: &str, secs: u64, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = probe() {
            return v;
        }
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// One RPC over a server's framed socket.
async fn sock_rpc(path: &Path, method: &str, params: Value) -> Value {
    use fugue_protocol::{Frame, FrameKind};
    let mut socket = tokio::net::UnixStream::connect(path).await.unwrap();
    Frame::json(FrameKind::RpcRequest, 0, &json!({ "id": "t", "method": method, "params": params }))
        .unwrap()
        .write_to(&mut socket)
        .await
        .unwrap();
    loop {
        let frame = Frame::read_from(&mut socket).await.unwrap().expect("an answer");
        if frame.kind == FrameKind::RpcResponse {
            let reply: Value = serde_json::from_slice(&frame.payload).unwrap();
            assert_eq!(reply["ok"], true, "{method}: {reply}");
            return reply["result"].clone();
        }
    }
}

/// A remote server listening, with a session called `label`.
async fn remote_with_session(dir: &Path, port: u16, token: &str, relay: Option<(&str, &str, &str)>, label: &str) -> Proc {
    let mut child = spawn_remote(dir, port, token, relay);
    let sock = dir.join("server.sock");
    // A socket left by a killed run answers only once the new server listens.
    let deadline = Instant::now() + Duration::from_secs(40);
    while tokio::net::UnixStream::connect(&sock).await.is_err() {
        let ended = child.0.try_wait().unwrap();
        assert!(
            ended.is_none() && Instant::now() < deadline,
            "the remote never listened (ended: {ended:?}); it said:\n{}",
            std::fs::read_to_string(dir.join("server.err")).unwrap_or_default()
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    sock_rpc(&sock, "session.create", json!({ "label": label, "command": ["/bin/cat"] })).await;
    child
}

/// The local server (in this process) with an owner page.
struct Local {
    state: Arc<ServerState>,
    base: String,
    page: String,
    owner: String,
    dir: PathBuf,
}

impl Local {
    async fn start() -> Self {
        fugue_server::remote_web::set_time_scale_for_tests(SCALE_PERMILLE);
        let dir = temp_dir("local");
        let state = ServerState::new(dir.clone(), None);
        state.init_server_config(CliOverrides { relay: Some(None), ..Default::default() }).unwrap();
        state.start_http_listener().await.unwrap();
        let base = state.http_base_url().unwrap();
        let here = rpc(&state, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] }));
        let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
        let url = rpc(&state, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
        let entry = http().get(&url).send().await.unwrap();
        let cookie = entry.headers().get("set-cookie").unwrap().to_str().unwrap().to_string();
        let owner = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap();
        Local { state, base, page, owner, dir }
    }

    async fn tree(&self) -> Value {
        let resp = http()
            .get(format!("{}/s/{}/nav", self.base, self.page))
            .header("X-Fugue-Token", &self.owner)
            .send()
            .await
            .unwrap();
        resp.json::<Value>().await.map(|v| v["tree"].clone()).unwrap_or(Value::Null)
    }

    /// Reads the tree (as an open page does) until `done` holds.
    async fn tree_until(&self, what: &str, secs: u64, done: impl Fn(&Value) -> bool) -> Value {
        let deadline = Instant::now() + Duration::from_secs(secs);
        loop {
            let tree = self.tree().await;
            if done(&tree) {
                return tree;
            }
            assert!(Instant::now() < deadline, "{what}: never got there: {tree}");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    fn stop(self) {
        self.state.shutdown_all();
        let _ = std::fs::remove_dir_all(self.dir);
    }
}

fn host<'a>(tree: &'a Value, name: &str) -> &'a Value {
    tree["hosts"].as_array().and_then(|h| h.iter().find(|h| h["name"] == name)).unwrap_or(&Value::Null)
}

fn state_of(tree: &Value, name: &str) -> String {
    host(tree, name)["state"].as_str().unwrap_or("").to_string()
}

fn lists_session(tree: &Value, label: &str) -> bool {
    tree["sessions"].as_array().is_some_and(|s| s.iter().any(|s| s.get("host").is_some() && s["name"] == label))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_killed_host_comes_back_by_itself_after_its_backoff_has_grown() {
    let local = Local::start().await;
    let (dir, port, token) = (temp_dir("far"), free_port(), format!("far-secret-{}", short_id()));
    let mut far = remote_with_session(&dir, port, &token, None, "Far").await;
    rpc(&local.state, "remote_hosts.add", json!({ "name": "far", "address": format!("http://127.0.0.1:{port}"), "token": token }));
    local.tree_until("connected", 20, |t| state_of(t, "far") == "connected" && lists_session(t, "Far")).await;

    // Killed: reconnecting (n) for five tries, then why it cannot be reached, still trying.
    far.kill();
    local.tree_until("reconnecting", 10, |t| state_of(t, "far") == "reconnecting").await;
    let tree = local.tree_until("lost", 20, |t| state_of(t, "far") == "disconnected").await;
    assert_eq!(host(&tree, "far")["reason"], "Connection refused");
    assert!(!lists_session(&tree, "Far"));
    // Several capped waits (3 s here, a minute for real) go by.
    tokio::time::sleep(Duration::from_secs(8)).await;
    assert_eq!(state_of(&local.tree().await, "far"), "disconnected");

    // Back on the same port: connected again, with no Reconnect.
    let _far = remote_with_session(&dir, port, &token, None, "Back").await;
    let tree = local.tree_until("back", 20, |t| state_of(t, "far") == "connected" && lists_session(t, "Back")).await;
    assert!(host(&tree, "far").get("reason").is_none(), "{tree}");

    drop(_far);
    local.stop();
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_that_never_answered_is_reached_once_it_listens() {
    let local = Local::start().await;
    let (dir, port, token) = (temp_dir("late"), free_port(), format!("late-secret-{}", short_id()));
    rpc(&local.state, "remote_hosts.add", json!({ "name": "late", "address": format!("http://127.0.0.1:{port}"), "token": token }));
    let tree = local.tree_until("failed", 10, |t| state_of(t, "late") == "disconnected").await;
    assert_eq!(host(&tree, "late")["reason"], "Connection refused");
    tokio::time::sleep(Duration::from_secs(6)).await;
    let _late = remote_with_session(&dir, port, &token, None, "Late").await;
    local.tree_until("reached", 20, |t| state_of(t, "late") == "connected" && lists_session(t, "Late")).await;
    drop(_late);
    local.stop();
    let _ = std::fs::remove_dir_all(dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stopped_host_is_noticed_by_its_heartbeat_and_rejoined_once_it_continues() {
    let local = Local::start().await;
    let (dir, port, token) = (temp_dir("stop"), free_port(), format!("stop-secret-{}", short_id()));
    let far = remote_with_session(&dir, port, &token, None, "Frozen").await;
    rpc(&local.state, "remote_hosts.add", json!({ "name": "frozen", "address": format!("http://127.0.0.1:{port}"), "token": token }));
    local.tree_until("connected", 20, |t| state_of(t, "frozen") == "connected" && lists_session(t, "Frozen")).await;

    // SIGSTOP: the connection stays open but nothing answers; the ping notices (no event would).
    far.signal(libc::SIGSTOP);
    let noticed = Instant::now();
    local.tree_until("noticed", 10, |t| state_of(t, "frozen") != "connected").await;
    assert!(noticed.elapsed() < Duration::from_secs(5), "took {:?}", noticed.elapsed());
    // Tries meanwhile time out (8 s each: the handshake never answers).
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert_ne!(state_of(&local.tree().await, "frozen"), "connected");

    far.signal(libc::SIGCONT);
    local.tree_until("rejoined", 30, |t| state_of(t, "frozen") == "connected" && lists_session(t, "Frozen")).await;

    drop(far);
    local.stop();
    let _ = std::fs::remove_dir_all(dir);
}

/// A scratch `fugue_relay.py` on `port` keeping its owners in `state`.
fn spawn_relay(port: u16, token: &str, state: &Path, log: &Path) -> Option<Proc> {
    let script = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../relay/fugue_relay.py");
    let python = ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"].into_iter().find(|p| Path::new(p).exists())?;
    let mut cmd = clean_command(python);
    cmd.arg("-I")
        .arg(script)
        .args(["--host", "127.0.0.1", "--port", &port.to_string(), "--auth-token", token, "--log-level", "warning"])
        .arg("--state-file")
        .arg(state)
        .env_remove("PYTHONPATH")
        .current_dir("/")
        .stderr(std::fs::OpenOptions::new().create(true).append(true).open(log).unwrap());
    Some(Proc(cmd.spawn().unwrap()))
}

/// Until the relay serves `tunnel` (the tunnel's server registered with it).
async fn tunnel_up(relay_port: u16, tunnel: &str, secs: u64) {
    let url = format!("http://127.0.0.1:{relay_port}/t/{tunnel}/healthz");
    let deadline = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Ok(resp) = http().get(&url).send().await {
            if resp.status().is_success() {
                return;
            }
        }
        assert!(Instant::now() < deadline, "the tunnel {tunnel} never came up");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_host_behind_a_relay_comes_back_when_its_tunnel_does() {
    let relay_dir = temp_dir("relay");
    let (relay_port, relay_token) = (free_port(), format!("relay-secret-{}", short_id()));
    let (relay_state, relay_log) = (relay_dir.join("relay-state.json"), relay_dir.join("relay.err"));
    let Some(mut relay) = spawn_relay(relay_port, &relay_token, &relay_state, &relay_log) else {
        eprintln!("skipped: no python3");
        return;
    };
    let local = Local::start().await;
    let relay_url = format!("http://127.0.0.1:{relay_port}");
    let (win_dir, win_port, win_token) = (temp_dir("win"), free_port(), format!("win-secret-{}", short_id()));
    let tunnel = format!("win-{}", short_id());
    let win = remote_with_session(&win_dir, win_port, &win_token, Some((&relay_url, &relay_token, &tunnel)), "Win").await;
    tunnel_up(relay_port, &tunnel, 20).await;
    rpc(&local.state, "remote_hosts.add", json!({ "name": "win", "address": format!("{relay_url}/t/{tunnel}"), "token": win_token }));
    local.tree_until("connected through the relay", 20, |t| state_of(t, "win") == "connected" && lists_session(t, "Win")).await;

    // The tunnel drops (the relay restarts) and comes back with the same id: the Win server
    // registers again by itself, and the host shows connected again with no Reconnect.
    relay.kill();
    local.tree_until("dropped", 10, |t| state_of(t, "win") != "connected").await;
    tokio::time::sleep(Duration::from_secs(4)).await;
    let relay = spawn_relay(relay_port, &relay_token, &relay_state, &relay_log).unwrap();
    tunnel_up(relay_port, &tunnel, 40).await;
    local.tree_until("back through the relay", 30, |t| state_of(t, "win") == "connected" && lists_session(t, "Win")).await;

    // The Win server goes away (its tunnel with it) and returns on the same tunnel id.
    drop(win);
    local.tree_until("Win gone", 10, |t| state_of(t, "win") != "connected").await;
    tokio::time::sleep(Duration::from_secs(4)).await;
    let win = remote_with_session(&win_dir, win_port, &win_token, Some((&relay_url, &relay_token, &tunnel)), "Win again").await;
    tunnel_up(relay_port, &tunnel, 40).await;
    local.tree_until("Win back", 30, |t| state_of(t, "win") == "connected" && lists_session(t, "Win again")).await;

    // It returns under a new tunnel id: the saved address names a tunnel nobody serves, so the
    // host keeps trying (and failing) until the address is changed, then connects at once.
    drop(win);
    let moved = format!("win-{}", short_id());
    let _win = remote_with_session(&win_dir, win_port, &win_token, Some((&relay_url, &relay_token, &moved)), "Win moved").await;
    tunnel_up(relay_port, &moved, 40).await;
    let tree = local.tree_until("old id dead", 15, |t| state_of(t, "win") == "disconnected").await;
    assert!(!lists_session(&tree, "Win moved"));
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert_eq!(state_of(&local.tree().await, "win"), "disconnected");
    let id = rpc(&local.state, "remote_hosts.list", json!({}))["hosts"][0]["id"].as_str().unwrap().to_string();
    rpc(&local.state, "remote_hosts.update", json!({ "id": id, "address": format!("{relay_url}/t/{moved}"), "token": win_token }));
    local.tree_until("new id", 20, |t| state_of(t, "win") == "connected" && lists_session(t, "Win moved")).await;

    drop(_win);
    drop(relay);
    local.stop();
    let _ = std::fs::remove_dir_all(win_dir);
    let _ = std::fs::remove_dir_all(relay_dir);
}

/// A nudge that comes right after a failed try is not lost: the next try comes as soon as tries may
/// follow each other (250 ms here), not after the whole wait.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_nudge_right_after_a_failed_try_brings_the_next_one_forward() {
    let local = Local::start().await;
    let (tried, mut tries) = tokio::sync::mpsc::unbounded_channel();
    // A host that takes each connection and drops it.
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let host = tokio::spawn(async move {
        while let Ok((connection, _)) = listener.accept().await {
            drop(connection);
            let _ = tried.send(Instant::now());
        }
    });
    rpc(&local.state, "remote_hosts.add", json!({ "name": "dropping", "address": format!("http://127.0.0.1:{port}"), "token": format!("drop-{}", short_id()) }));
    local.tree_until("failed", 10, |t| state_of(t, "dropping") == "disconnected").await;
    let mut next_try = async || tokio::time::timeout(Duration::from_secs(10), tries.recv()).await.expect("another try").unwrap();
    // Let the backoff grow to its cap (3 s here), then take the start of a wait.
    let grown = Instant::now() + Duration::from_secs(6);
    let mut last = next_try().await;
    while last < grown {
        last = next_try().await;
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    local.state.nudge_remote_hosts();
    let next = next_try().await;
    // The shortest capped wait takes 2.4 s.
    assert!(next - last < Duration::from_millis(2200), "took {:?}", next - last);
    host.abort();
    local.stop();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn waking_or_a_page_opening_retries_a_waiting_host_at_once() {
    let local = Local::start().await;
    let (dir, port, token) = (temp_dir("nudge"), free_port(), format!("nudge-secret-{}", short_id()));
    rpc(&local.state, "remote_hosts.add", json!({ "name": "nudged", "address": format!("http://127.0.0.1:{port}"), "token": token }));
    local.tree_until("failed", 10, |t| state_of(t, "nudged") == "disconnected").await;
    // Let the backoff grow to its cap (3 s here).
    tokio::time::sleep(Duration::from_secs(6)).await;
    let _far = remote_with_session(&dir, port, &token, None, "Nudged").await;
    // Within a capped wait, a nudge (what waking or a network change sends) retries now: well
    // under the 2.4 s the shortest capped wait takes.
    local.state.nudge_remote_hosts();
    let started = Instant::now();
    local.tree_until("nudged", 10, |t| state_of(t, "nudged") == "connected").await;
    assert!(started.elapsed() < Duration::from_millis(2200), "took {:?}", started.elapsed());

    // A page read after a quiet spell (a page just opened) nudges too.
    drop(_far);
    local.tree_until("gone", 10, |t| state_of(t, "nudged") != "connected").await;
    tokio::time::sleep(Duration::from_secs(8)).await; // capped, and no page read for a while
    let _far = remote_with_session(&dir, port, &token, None, "Nudged again").await;
    let started = Instant::now();
    local.tree_until("opened", 10, |t| state_of(t, "nudged") == "connected").await;
    assert!(started.elapsed() < Duration::from_millis(2200), "took {:?}", started.elapsed());

    drop(_far);
    local.stop();
    let _ = std::fs::remove_dir_all(dir);
}
