//! SSH remote hosts dialled by this server as the Fugue app dials them (`remote_ssh`, through the
//! Web Shell's `remote_web`), against a scratch sshd: its own host key, authorized key, port on
//! 127.0.0.1 and a `ForceCommand` that gives each login a scratch `HOME` (chosen by the client's
//! `SetEnv FUGUE_TEST_HOME`) and an `id` that never names this user's real `/tmp/fugue-<uid>`.
//! The client side is a scratch ssh config (`FUGUE_SSH_CONFIG`, debug builds only): a scratch key,
//! no agent, a scratch known-hosts file. Nothing reads or uses `~/.ssh` or the user's agent.
//!
//! Skipped (with a note) where `/usr/sbin/sshd` or `ssh-keygen` is missing.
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
use std::time::Duration;

fn rpc(state: &Arc<ServerState>, method: &str, params: Value) -> Value {
    let resp = handle_rpc(state, RpcRequest { id: "t".into(), method: method.into(), params });
    assert!(resp.ok, "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn short_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..8].to_string()
}

fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

fn user() -> String {
    String::from_utf8(Command::new("/usr/bin/id").arg("-un").output().unwrap().stdout).unwrap().trim().to_string()
}

fn sh(path: &Path, body: &str) {
    std::fs::write(path, body).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

/// A scratch sshd and the client config that reaches it; everything ends when dropped.
struct Sshd {
    dir: PathBuf,
    /// One port per login kind: a ControlMaster is shared by every alias of one host, port and
    /// user (`%C`), so each alias gets its own port.
    port: u16,
    stranger_port: u16,
    empty_port: u16,
    install_port: u16,
    child: Option<Child>,
    config: PathBuf,
    /// Servers the probe started (their pid files).
    started: Vec<PathBuf>,
}

impl Sshd {
    fn available() -> bool {
        Path::new("/usr/sbin/sshd").exists() && Path::new("/usr/bin/ssh-keygen").exists()
    }

    fn start() -> Self {
        let dir = PathBuf::from(format!("/tmp/fg-sshd-{}", short_id()));
        std::fs::create_dir_all(&dir).unwrap();
        let keygen = |name: &str| {
            let ok = Command::new("/usr/bin/ssh-keygen")
                .args(["-q", "-t", "ed25519", "-N", "", "-C", "fugue-scratch", "-f"])
                .arg(dir.join(name))
                .stdin(Stdio::null())
                .status()
                .unwrap()
                .success();
            assert!(ok, "ssh-keygen {name}");
        };
        keygen("host_key");
        keygen("client_key");
        keygen("stranger_key");
        std::fs::copy(dir.join("client_key.pub"), dir.join("authorized_keys")).unwrap();
        // Logins' homes: `home` runs the "remote" server, `empty` has none, `install` has a
        // fugue-server the probe starts.
        for home in ["home", "empty", "install"] {
            let bin = dir.join(home).join(".local/bin");
            std::fs::create_dir_all(&bin).unwrap();
            // `/tmp/fugue-$(id -u)` must never be this user's real runtime directory.
            sh(&bin.join("id"), "#!/bin/sh\nif [ \"$1\" = -u ]; then echo scratch-none; else exec /usr/bin/id \"$@\"; fi\n");
        }
        sh(
            &dir.join("install/.local/bin/fugue-server"),
            &format!(
                "#!/bin/sh\nFUGUE_PTY_HOLDERS=0 exec \"{}\" \"$@\" --http-bind 127.0.0.1:0 --relay none\n",
                env!("CARGO_BIN_EXE_fugue-server")
            ),
        );
        sh(
            &dir.join("login.sh"),
            &format!(
                "#!/bin/sh\nexport HOME=\"{d}/${{FUGUE_TEST_HOME:-home}}\"\nunset XDG_RUNTIME_DIR\nexport PATH=\"$HOME/.local/bin:/usr/bin:/bin\"\nexec /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"\n",
                d = dir.display()
            ),
        );
        let (port, stranger_port, empty_port, install_port) = (free_port(), free_port(), free_port(), free_port());
        let d = dir.display();
        std::fs::write(
            dir.join("sshd_config"),
            format!(
                "Port {port}\nPort {stranger_port}\nPort {empty_port}\nPort {install_port}\nListenAddress 127.0.0.1\nHostKey {d}/host_key\nAuthorizedKeysFile {d}/authorized_keys\n\
                 PidFile {d}/sshd.pid\nStrictModes no\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n\
                 PubkeyAuthentication yes\nAllowStreamLocalForwarding yes\nAcceptEnv FUGUE_TEST_HOME\nForceCommand {d}/login.sh\n"
            ),
        )
        .unwrap();
        let config = dir.join("ssh_config");
        std::fs::write(
            &config,
            format!(
                "Host stranger\n  HostName 127.0.0.1\n  IdentityFile {d}/stranger_key\n\
                 Host emptyhome\n  HostName 127.0.0.1\n  SetEnv FUGUE_TEST_HOME=empty\n\
                 Host installhome\n  HostName 127.0.0.1\n  SetEnv FUGUE_TEST_HOME=install\n\
                 Host * !stranger\n  IdentityFile {d}/client_key\n\
                 Host *\n  IdentitiesOnly yes\n  IdentityAgent none\n\
                 \x20 UserKnownHostsFile {d}/known_hosts\n  GlobalKnownHostsFile /dev/null\n  StrictHostKeyChecking accept-new\n\
                 \x20 PasswordAuthentication no\n  KbdInteractiveAuthentication no\n"
            ),
        )
        .unwrap();
        // OpenSSH 9.8+ shuts out a source after failed logins (the stranger's); older sshd lacks
        // the option and would not start with it.
        let cfg = dir.join("sshd_config");
        let mut with_penalties_off = std::fs::read_to_string(&cfg).unwrap();
        with_penalties_off.push_str("PerSourcePenalties no\n");
        std::fs::write(dir.join("sshd_config.try"), &with_penalties_off).unwrap();
        let takes_it = Command::new("/usr/sbin/sshd")
            .args(["-t", "-f"])
            .arg(dir.join("sshd_config.try"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success());
        if takes_it {
            std::fs::rename(dir.join("sshd_config.try"), &cfg).unwrap();
        }
        let log = std::fs::File::create(dir.join("sshd.log")).unwrap();
        let child = Command::new("/usr/sbin/sshd")
            .args(["-D", "-e", "-f"])
            .arg(dir.join("sshd_config"))
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(log)
            .spawn()
            .unwrap();
        for p in [port, stranger_port, empty_port, install_port] {
            for _ in 0..200 {
                if std::net::TcpStream::connect(("127.0.0.1", p)).is_ok() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        let started = vec![dir.join("install/.local/state/fugue/server.pid")];
        Sshd { dir, port, stranger_port, empty_port, install_port, child: Some(child), config, started }
    }

    fn home(&self) -> PathBuf {
        self.dir.join("home")
    }

    fn log(&self) -> String {
        std::fs::read_to_string(self.dir.join("sshd.log")).unwrap_or_default()
    }
}

impl Drop for Sshd {
    fn drop(&mut self) {
        for pid_file in &self.started {
            if let Some(pid) = std::fs::read_to_string(pid_file).ok().and_then(|p| p.trim().parse::<i32>().ok()) {
                unsafe {
                    libc::kill(pid, libc::SIGTERM);
                }
                for _ in 0..100 {
                    if unsafe { libc::kill(pid, 0) } != 0 {
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(20));
                }
            }
        }
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// The processes whose command line names `needle` (never this test's own).
fn processes_naming(needle: &str) -> Vec<String> {
    let out = Command::new("/bin/ps").args(["-ax", "-o", "pid=,command="]).output().unwrap();
    let me = std::process::id().to_string();
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter(|l| l.contains(needle) && !l.trim_start().starts_with(&me))
        .map(String::from)
        .collect()
}

/// Waits until no process names one of `folders`: a request to a master may still be ending.
async fn none_left(folders: &[&str]) {
    let left = || folders.iter().flat_map(|f| processes_naming(f)).collect::<Vec<_>>();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
    while !left().is_empty() {
        assert!(tokio::time::Instant::now() < deadline, "still run and name the scratch folders: {:#?}", left());
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Ends, when dropped (a failed assertion included), every process naming one of its folders.
struct KillNaming(Vec<String>);

impl Drop for KillNaming {
    fn drop(&mut self) {
        for needle in &self.0 {
            for line in processes_naming(needle) {
                if let Some(pid) = line.split_whitespace().next().and_then(|p| p.parse::<i32>().ok()) {
                    unsafe {
                        libc::kill(pid, libc::SIGTERM);
                    }
                }
            }
        }
    }
}

fn alive(pid: u32) -> bool {
    pid > 1 && unsafe { libc::kill(pid as i32, 0) } == 0
}

async fn until<T>(what: &str, secs: u64, mut probe: impl FnMut() -> Option<T>) -> T {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = probe() {
            return v;
        }
        assert!(tokio::time::Instant::now() < deadline, "never: {what}");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn http() -> reqwest::Client {
    reqwest::Client::builder().redirect(reqwest::redirect::Policy::none()).build().unwrap()
}

async fn nav_get(base: &str, page: &str, owner: &str) -> Value {
    let resp = http().get(format!("{base}/s/{page}/nav")).header("X-Fugue-Token", owner).send().await.unwrap();
    serde_json::from_str::<Value>(&resp.text().await.unwrap()).map(|v| v["tree"].clone()).unwrap_or(Value::Null)
}

async fn nav_post(base: &str, page: &str, owner: &str, body: Value) -> (u16, Value) {
    let resp = http()
        .post(format!("{base}/s/{page}/nav"))
        .header("X-Fugue-Token", owner)
        .header("Origin", base)
        .json(&body)
        .send()
        .await
        .unwrap();
    let status = resp.status().as_u16();
    (status, serde_json::from_str(&resp.text().await.unwrap()).unwrap_or(Value::Null))
}

async fn tree_until(base: &str, page: &str, owner: &str, secs: u64, done: impl Fn(&Value) -> bool) -> Value {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
    loop {
        let tree = nav_get(base, page, owner).await;
        if done(&tree) {
            return tree;
        }
        assert!(tokio::time::Instant::now() < deadline, "the tree never got there: {tree}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn host<'a>(tree: &'a Value, name: &str) -> &'a Value {
    tree["hosts"].as_array().unwrap().iter().find(|h| h["name"] == name).unwrap_or_else(|| panic!("no host {name}: {tree}"))
}

/// Held by the tests that point this process's ssh at their sshd (`FUGUE_SSH_CONFIG` is one
/// variable for the whole process): they run one at a time.
static SSH_CONFIG_ENV: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn ledger(runtime: &Path) -> Vec<fugue_server::remote_ssh::LedgerEntry> {
    fugue_server::remote_ssh::read_ledger(&fugue_server::remote_ssh::ssh_dir(runtime))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn ssh_hosts_are_dialled_with_ssh_as_the_app_does_and_their_ssh_ends_with_them() {
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let _env = SSH_CONFIG_ENV.lock().await;
    let sshd = Sshd::start();
    std::env::set_var(fugue_server::remote_ssh::CONFIG_ENV, &sshd.config);
    let me = user();
    let port = sshd.port;

    // The "remote" server: listening where the probe looks first, `~/.local/state/fugue/server.sock`.
    let far_sock = sshd.home().join(".local/state/fugue/server.sock");
    std::fs::create_dir_all(far_sock.parent().unwrap()).unwrap();
    let far_dir = PathBuf::from(format!("/tmp/fg-far-{}", short_id()));
    std::fs::create_dir_all(&far_dir).unwrap();
    let far = ServerState::new(far_dir.clone(), None);
    far.init_server_config(CliOverrides { http_bind: Some(None), ..Default::default() }).unwrap();
    rpc(&far, "session.create", json!({ "label": "Far", "command": ["/bin/cat"] }));
    let (far_state, far_path) = (Arc::clone(&far), far_sock.clone());
    let far_ipc = tokio::spawn(async move {
        let _ = fugue_server::transport::serve_local_ipc(far_state, &far_path).await;
    });
    until("the far socket", 5, || far_sock.exists().then_some(())).await;

    // This Mac's server, with its Web Shell's owner page.
    let local_dir = PathBuf::from(format!("/tmp/fg-near-{}", short_id()));
    std::fs::create_dir_all(&local_dir).unwrap();
    let local = ServerState::new(local_dir.clone(), None);
    local.init_server_config(CliOverrides::default()).unwrap();
    local.start_http_listener().await.unwrap();
    let base = local.http_base_url().unwrap();
    let _kill = KillNaming(vec![
        fugue_server::remote_ssh::ssh_dir(&local.runtime_dir).to_string_lossy().into_owned(),
        sshd.dir.to_string_lossy().into_owned(),
    ]);
    let here = rpc(&local, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] }));
    let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
    let closed = free_port();
    let add = |name: &str, address: String| {
        rpc(&local, "remote_hosts.add", json!({ "name": name, "address": address }))["host"]["id"].as_str().unwrap().to_string()
    };
    let devbox = add("devbox", format!("ssh://{me}@127.0.0.1:{port}"));
    add("refused", format!("ssh://{me}@127.0.0.1:{closed}"));
    add("stranger", format!("ssh://{me}@stranger:{}", sshd.stranger_port));
    add("empty", format!("ssh://{me}@emptyhome:{}", sshd.empty_port));
    let installed = add("installed", format!("ssh://{me}@installhome:{}", sshd.install_port));
    let url = rpc(&local, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let cookie = entry.headers().get("set-cookie").unwrap().to_str().unwrap().to_string();
    let owner = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap();

    // The hosts as the app shows them: devbox connected over ssh with its session, the others
    // disconnected with the app's reasons.
    let tree = tree_until(&base, &page, &owner, 40, |t| {
        t["hosts"].as_array().is_some_and(|h| h.len() == 5 && h.iter().all(|h| h["state"] != "connecting"))
            && t["sessions"].as_array().is_some_and(|s| s.iter().any(|s| s["name"] == "Far"))
    })
    .await;
    assert_eq!(host(&tree, "devbox")["state"], "connected", "{tree}\n{}", sshd.log());
    assert_eq!(host(&tree, "devbox")["kind"], "ssh");
    let far_session = tree["sessions"].as_array().unwrap().iter().find(|s| s["name"] == "Far").unwrap();
    assert_eq!(far_session["host"], devbox.as_str());
    let reason = |name: &str| host(&tree, name)["reason"].as_str().unwrap_or("").to_string();
    assert!(reason("refused").starts_with("Failed to launch fugue-server: ssh: connect to host 127.0.0.1"), "{}", reason("refused"));
    assert!(reason("refused").ends_with("Connection refused"), "{}", reason("refused"));
    assert!(reason("stranger").starts_with("Failed to launch fugue-server:") && reason("stranger").contains("Permission denied"), "{}", reason("stranger"));
    assert_eq!(reason("empty"), "Failed to launch fugue-server: fugue-server not found on remote host (install at ~/.local/bin/fugue-server)");
    // An installed fugue-server that was not running is started by the probe.
    assert_eq!(host(&tree, "installed")["state"], "connected", "{tree}");
    assert!(sshd.dir.join("install/.local/state/fugue/server.sock").exists());

    // The page's codes for the failures (Reconnect answers at once; the action that waits is
    // New Session on the host).
    for (name, code, status) in [("refused", "unreachable", 502), ("stranger", "auth", 502), ("empty", "ssh", 409)] {
        let id = host(&tree, name)["id"].as_str().unwrap().to_string();
        let (got, body) = nav_post(&base, &page, &owner, json!({ "action": "newSession", "host": id })).await;
        assert_eq!((got, body["error"].as_str()), (status, Some(code)), "{name}: {body}");
    }

    // Through the tunnel: a new session on the host, made from the page.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "newSession", "host": devbox })).await;
    assert_eq!(status, 200, "{body}");
    until("the second far session", 10, || {
        (rpc(&far, "session.list", json!({}))["sessions"].as_array().unwrap().len() == 2).then_some(())
    })
    .await;

    // The ledger: this server's tunnels, each with the master that holds its forward, all ssh.
    let runtime = local.runtime_dir.clone();
    let ssh_dir = fugue_server::remote_ssh::ssh_dir(&runtime);
    assert!(ssh_dir.starts_with(&runtime), "the server's own folder: {}", ssh_dir.display());
    let entries = ledger(&runtime);
    assert!(entries.len() >= 2, "{entries:?}");
    assert!(entries.iter().all(|e| e.owner_pid == std::process::id() && e.master_pid > 1), "{entries:?}");
    assert!(entries.iter().all(|e| fugue_server::remote_ssh::is_ssh_process(e.master_pid)), "{entries:?}");

    // Add Remote Host with an ssh address, from the page: connected first, saved, and its first
    // session opens.
    let masters_before: Vec<u32> = ledger(&runtime).iter().map(|e| e.master_pid).collect();
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "addRemoteHost", "address": format!("{me}@localhost:{port}"), "name": "pasted" })).await;
    assert_eq!(status, 200, "{body}");
    assert!(body["pane"].as_str().unwrap_or("").contains('@'), "{body}");
    let listed = rpc(&local, "remote_hosts.list", json!({}));
    let pasted = listed["hosts"].as_array().unwrap().iter().find(|h| h["name"] == "pasted").unwrap().clone();
    assert_eq!(pasted["address"], format!("ssh://{me}@localhost:{port}"));
    assert_eq!(pasted["kind"], "ssh");
    // A refusing address is not saved, and says why.
    let (status, body) = nav_post(&base, &page, &owner, json!({ "action": "addRemoteHost", "address": format!("ssh://{me}@stranger:{}", sshd.stranger_port), "name": "again" })).await;
    assert_eq!((status, body["error"].as_str()), (502, Some("auth")), "{body}");

    // Removing a host ends its ControlMaster and its tunnel's entry.
    tree_until(&base, &page, &owner, 20, |t| host(t, "pasted")["state"] == "connected").await;
    let pasted_masters: Vec<u32> =
        ledger(&runtime).iter().map(|e| e.master_pid).filter(|p| !masters_before.contains(p)).collect();
    assert!(!pasted_masters.is_empty(), "{:?}", ledger(&runtime));
    let (status, _) = nav_post(&base, &page, &owner, json!({ "action": "removeRemoteHost", "id": pasted["id"] })).await;
    assert_eq!(status, 200);
    until("the removed host's master to end", 10, || pasted_masters.iter().all(|p| !alive(*p)).then_some(())).await;
    until("the removed host's tunnel to leave the ledger", 10, || {
        ledger(&runtime).iter().all(|e| !pasted_masters.contains(&e.master_pid)).then_some(())
    })
    .await;

    // A dropped connection reconnects with backoff, through a new master.
    let devbox_master = {
        let entries = ledger(&runtime);
        let before: Vec<u32> = entries.iter().map(|e| e.master_pid).collect();
        let tree = nav_get(&base, &page, &owner).await;
        assert_eq!(host(&tree, "devbox")["state"], "connected");
        before
    };
    // Find devbox's master: the one `ssh -O check` names for its target.
    let check = Command::new("/usr/bin/ssh")
        .arg("-F")
        .arg(&sshd.config)
        .args(fugue_server::remote_ssh::control_args(&ssh_dir))
        .args(["-o", "BatchMode=yes", "-p", &port.to_string(), "-O", "check", &format!("{me}@127.0.0.1")])
        .stdin(Stdio::null())
        .output()
        .unwrap();
    let master = fugue_server::remote_ssh::master_pid(&String::from_utf8_lossy(&check.stderr)).expect("devbox has a master");
    assert!(devbox_master.contains(&master), "{devbox_master:?} {master}");
    unsafe {
        libc::kill(master as i32, libc::SIGTERM);
    }
    let tree = tree_until(&base, &page, &owner, 30, |t| host(t, "devbox")["state"] != "connected").await;
    assert!(["reconnecting", "connecting"].contains(&host(&tree, "devbox")["state"].as_str().unwrap()), "{tree}");
    tree_until(&base, &page, &owner, 30, |t| {
        host(t, "devbox")["state"] == "connected" && t["sessions"].as_array().is_some_and(|s| s.iter().filter(|s| s["host"] == devbox.as_str()).count() == 2)
    })
    .await;

    // An earlier server's tunnel (its server gone) is ended at startup.
    let mut orphan = Command::new("/usr/bin/ssh")
        .arg("-F")
        .arg(&sshd.config)
        .args(["-N", "-o", "BatchMode=yes", "-o", "ControlMaster=no", "-p", &port.to_string(), &format!("{me}@127.0.0.1")])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut gone = Command::new("/bin/sh").args(["-c", "exit 0"]).spawn().unwrap();
    let gone_pid = gone.id();
    gone.wait().unwrap();
    let orphan_dir = PathBuf::from(format!("/tmp/fg-orphan-{}", short_id()));
    fugue_server::remote_ssh::ensure_dir(&orphan_dir).unwrap();
    std::fs::write(orphan_dir.join("t-old.sock"), b"").unwrap();
    let old = vec![fugue_server::remote_ssh::LedgerEntry {
        owner_pid: gone_pid,
        ssh_pid: orphan.id(),
        master_pid: 0,
        socket_path: orphan_dir.join("t-old.sock").to_string_lossy().into_owned(),
    }];
    std::fs::write(orphan_dir.join("tunnels.json"), serde_json::to_vec(&old).unwrap()).unwrap();
    assert_eq!(fugue_server::remote_ssh::reap_orphans(&orphan_dir), 1);
    let ended = until("the orphan ssh to end", 5, || orphan.try_wait().unwrap()).await;
    assert!(!ended.success() || ended.code().is_none(), "ended by a signal: {ended:?}");
    assert!(!orphan_dir.join("t-old.sock").exists());
    let _ = std::fs::remove_dir_all(&orphan_dir);

    // The server stops: every tunnel and master it made ends with it.
    let masters: Vec<u32> = ledger(&runtime).iter().map(|e| e.master_pid).collect();
    assert!(!masters.is_empty());
    local.shutdown_all();
    until("every master to end", 10, || masters.iter().all(|p| !alive(*p)).then_some(())).await;
    assert!(ledger(&runtime).is_empty(), "{:?}", ledger(&runtime));
    let _ = installed;

    far.shutdown_all();
    far_ipc.abort();
    std::env::remove_var(fugue_server::remote_ssh::CONFIG_ENV);
    let scratch = sshd.dir.to_string_lossy().into_owned();
    let ssh_dir_text = ssh_dir.to_string_lossy().into_owned();
    drop(sshd);
    // Nothing of this test runs on: no ssh, sshd or server naming its folders.
    none_left(&[&scratch, &ssh_dir_text]).await;
    let _ = std::fs::remove_dir_all(&local_dir);
    let _ = std::fs::remove_dir_all(&far_dir);
}

/// One RPC over a server's framed socket.
async fn sock_rpc(path: &Path, method: &str, params: Value) -> Value {
    use fugue_protocol::{Frame, FrameKind};
    // A socket a killed server left answers only once the new server listens on it.
    let mut tries = 0;
    let mut socket = loop {
        match tokio::net::UnixStream::connect(path).await {
            Ok(socket) => break socket,
            Err(e) if tries < 200 => {
                tries += 1;
                let _ = e;
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            Err(e) => panic!("{}: {e}", path.display()),
        }
    };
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

/// The real `fugue-server` binary on a scratch folder, its ssh pointed at the scratch sshd.
fn spawn_server(dir: &Path, ssh_config: &Path) -> Child {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_fugue-server"));
    for (key, _) in std::env::vars_os() {
        if key.to_string_lossy().starts_with("FUGUE_") {
            cmd.env_remove(key);
        }
    }
    cmd.arg("--state-dir")
        .arg(dir)
        .args(["--http-bind", "127.0.0.1:0", "--relay", "none"])
        // Its terminals end with it: no PTY holders outliving the test.
        .env("FUGUE_PTY_HOLDERS", "0")
        .env(fugue_server::remote_ssh::CONFIG_ENV, ssh_config)
        .env_remove("NO_COLOR")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(std::fs::File::create(dir.join("server.err")).unwrap())
        .spawn()
        .unwrap()
}

/// `http://host:port` of a URL.
fn origin(url: &str) -> String {
    let (scheme, rest) = url.split_once("://").unwrap();
    format!("{scheme}://{}", rest.split('/').next().unwrap())
}

async fn wait_exit(child: &mut Child, secs: u64) -> std::process::ExitStatus {
    until("the server to exit", secs, || child.try_wait().unwrap()).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_killed_servers_ssh_is_reaped_at_its_next_start_and_sigterm_ends_it() {
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let sshd = Sshd::start();
    let me = user();
    let far_sock = sshd.home().join(".local/state/fugue/server.sock");
    std::fs::create_dir_all(far_sock.parent().unwrap()).unwrap();
    let far_dir = PathBuf::from(format!("/tmp/fg-far-{}", short_id()));
    std::fs::create_dir_all(&far_dir).unwrap();
    let far = ServerState::new(far_dir.clone(), None);
    far.init_server_config(CliOverrides { http_bind: Some(None), ..Default::default() }).unwrap();
    rpc(&far, "session.create", json!({ "label": "Far", "command": ["/bin/cat"] }));
    let (far_state, far_path) = (Arc::clone(&far), far_sock.clone());
    let far_ipc = tokio::spawn(async move {
        let _ = fugue_server::transport::serve_local_ipc(far_state, &far_path).await;
    });
    until("the far socket", 5, || far_sock.exists().then_some(())).await;

    let dir = PathBuf::from(format!("/tmp/fg-bin-{}", short_id()));
    std::fs::create_dir_all(&dir).unwrap();
    let ssh_dir = fugue_server::remote_ssh::ssh_dir(&dir);
    let _kill = KillNaming(vec![dir.to_string_lossy().into_owned(), sshd.dir.to_string_lossy().into_owned()]);
    let sock = dir.join("server.sock");

    // A server dials the host for its owner page, then is killed outright (no shutdown).
    let mut server = spawn_server(&dir, &sshd.config);
    until("the server's socket", 10, || sock.exists().then_some(())).await;
    sock_rpc(&sock, "remote_hosts.add", json!({ "name": "devbox", "address": format!("ssh://{me}@127.0.0.1:{}", sshd.port) })).await;
    let here = sock_rpc(&sock, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] })).await;
    let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
    let url = sock_rpc(&sock, "webshell.set_enabled", json!({ "enabled": true })).await["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let cookie = entry.headers().get("set-cookie").unwrap().to_str().unwrap().to_string();
    let owner = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap();
    let base = origin(&url);
    tree_until(&base, &page, &owner, 30, |t| t["sessions"].as_array().is_some_and(|s| s.iter().any(|s| s["name"] == "Far"))).await;
    let entries = ledger(&dir);
    assert_eq!(entries.len(), 1, "{entries:?}");
    let master = entries[0].master_pid;
    assert!(fugue_server::remote_ssh::is_ssh_process(master));
    unsafe {
        libc::kill(server.id() as i32, libc::SIGKILL);
    }
    wait_exit(&mut server, 10).await;
    assert!(alive(master), "a killed server leaves its master behind");

    // Started again on the same folder, it ends what the killed one left.
    let mut server = spawn_server(&dir, &sshd.config);
    until("the orphaned master to be reaped", 10, || (!alive(master)).then_some(())).await;
    until("its tunnel to leave the ledger", 10, || ledger(&dir).is_empty().then_some(())).await;
    until("the server's socket", 10, || sock.exists().then_some(())).await;

    // It dials again for its page; SIGTERM (a relaunch) ends its ssh with it.
    let url = sock_rpc(&sock, "webshell.set_enabled", json!({ "enabled": true })).await["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let cookie = entry.headers().get("set-cookie").map(|c| c.to_str().unwrap().to_string());
    let owner = cookie
        .and_then(|c| c.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()))
        .unwrap_or(owner);
    let base = origin(&url);
    let here = sock_rpc(&sock, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] })).await;
    let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
    tree_until(&base, &page, &owner, 30, |t| t["sessions"].as_array().is_some_and(|s| s.iter().any(|s| s["name"] == "Far"))).await;
    let master = ledger(&dir)[0].master_pid;
    assert!(alive(master));
    unsafe {
        libc::kill(server.id() as i32, libc::SIGTERM);
    }
    let status = wait_exit(&mut server, 15).await;
    assert!(status.success(), "{status:?}: {}", std::fs::read_to_string(dir.join("server.err")).unwrap_or_default());
    until("the master to end with the server", 10, || (!alive(master)).then_some(())).await;
    assert!(ledger(&dir).is_empty(), "{:?}", ledger(&dir));
    none_left(&[&ssh_dir.to_string_lossy()]).await;

    far.shutdown_all();
    far_ipc.abort();
    drop(sshd);
    let _ = std::fs::remove_dir_all(&dir);
    let _ = std::fs::remove_dir_all(&far_dir);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_ssh_host_whose_controlmaster_was_killed_reconnects_by_itself() {
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let _env = SSH_CONFIG_ENV.lock().await;
    let sshd = Sshd::start();
    std::env::set_var(fugue_server::remote_ssh::CONFIG_ENV, &sshd.config);
    let me = user();
    let far_sock = sshd.home().join(".local/state/fugue/server.sock");
    std::fs::create_dir_all(far_sock.parent().unwrap()).unwrap();
    let far_dir = PathBuf::from(format!("/tmp/fg-far-{}", short_id()));
    std::fs::create_dir_all(&far_dir).unwrap();
    let far = ServerState::new(far_dir.clone(), None);
    far.init_server_config(CliOverrides { http_bind: Some(None), ..Default::default() }).unwrap();
    rpc(&far, "session.create", json!({ "label": "Far", "command": ["/bin/cat"] }));
    let (far_state, far_path) = (Arc::clone(&far), far_sock.clone());
    let far_ipc = tokio::spawn(async move {
        let _ = fugue_server::transport::serve_local_ipc(far_state, &far_path).await;
    });
    until("the far socket", 5, || far_sock.exists().then_some(())).await;

    let local_dir = PathBuf::from(format!("/tmp/fg-near-{}", short_id()));
    std::fs::create_dir_all(&local_dir).unwrap();
    let local = ServerState::new(local_dir.clone(), None);
    local.init_server_config(CliOverrides { relay: Some(None), ..Default::default() }).unwrap();
    local.start_http_listener().await.unwrap();
    let base = local.http_base_url().unwrap();
    let _kill = KillNaming(vec![
        fugue_server::remote_ssh::ssh_dir(&local.runtime_dir).to_string_lossy().into_owned(),
        sshd.dir.to_string_lossy().into_owned(),
    ]);
    let here = rpc(&local, "session.create", json!({ "label": "Here", "command": ["/bin/cat"] }));
    let page = page_id(here["windows"][0]["blocks"][0]["block_id"].as_str().unwrap());
    rpc(&local, "remote_hosts.add", json!({ "name": "devbox", "address": format!("ssh://{me}@127.0.0.1:{}", sshd.port) }));
    let url = rpc(&local, "webshell.set_enabled", json!({ "enabled": true }))["url"].as_str().unwrap().to_string();
    let entry = http().get(&url).send().await.unwrap();
    let cookie = entry.headers().get("set-cookie").unwrap().to_str().unwrap().to_string();
    let owner = cookie.split(';').next().and_then(|kv| kv.split_once('=')).map(|(_, v)| v.to_string()).unwrap();
    let listed = |t: &Value| {
        t["hosts"].as_array().is_some_and(|h| h.iter().any(|h| h["name"] == "devbox" && h["state"] == "connected"))
            && t["sessions"].as_array().is_some_and(|s| s.iter().any(|s| s["name"] == "Far"))
    };
    tree_until(&base, &page, &owner, 40, listed).await;
    let master = ledger(&local.runtime_dir)[0].master_pid;
    assert!(alive(master), "{:?}", ledger(&local.runtime_dir));

    // Its ControlMaster dies (killed outright): the forward goes with it, the link drops, and the
    // next try makes a new master; the host shows connected again with no Reconnect.
    unsafe {
        libc::kill(master as i32, libc::SIGKILL);
    }
    tree_until(&base, &page, &owner, 15, |t| host(t, "devbox")["state"] != "connected").await;
    let tree = tree_until(&base, &page, &owner, 40, listed).await;
    assert_eq!(host(&tree, "devbox")["kind"], "ssh");
    let again = until("a new master", 10, || ledger(&local.runtime_dir).first().map(|e| e.master_pid).filter(|p| *p != 0)).await;
    assert_ne!(again, master);
    assert!(alive(again));

    local.shutdown_all();
    far.shutdown_all();
    far_ipc.abort();
    drop(sshd);
    let _ = std::fs::remove_dir_all(&local_dir);
    let _ = std::fs::remove_dir_all(&far_dir);
}

/// A server that stops while it is still connecting to a host leaves no ssh behind, however far
/// the connection has come; afterwards it starts none.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_ends_the_ssh_that_is_still_connecting() {
    use fugue_server::remote_ssh as ssh;
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let _env = SSH_CONFIG_ENV.lock().await;
    let sshd = Sshd::start();
    std::env::set_var(ssh::CONFIG_ENV, &sshd.config);
    // A login without a fugue-server: the probe ends by itself, and its master stays for a while.
    let target = ssh::SshTarget::parse(&format!("ssh://{}@emptyhome:{}", user(), sshd.empty_port)).unwrap();
    for wait in (0..=140).step_by(20) {
        let runtime = PathBuf::from(format!("/tmp/fg-stop-{}", short_id()));
        std::fs::create_dir_all(&runtime).unwrap();
        let dir = ssh::ssh_dir(&runtime).to_string_lossy().into_owned();
        let _kill = KillNaming(vec![dir.clone()]);
        let (connecting, host) = (runtime.clone(), target.clone());
        let connecting = std::thread::spawn(move || ssh::connect(&connecting, &host).is_ok());
        tokio::time::sleep(Duration::from_millis(wait)).await;
        ssh::shutdown(&runtime, std::slice::from_ref(&target));
        assert!(!connecting.join().unwrap(), "stopped after {wait} ms");
        assert!(ssh::connect(&runtime, &target).is_err(), "no other try");
        until("the last ssh to end", 5, || processes_naming(&dir).is_empty().then_some(())).await;
        let _ = std::fs::remove_dir_all(&runtime);
    }
    std::env::remove_var(ssh::CONFIG_ENV);
}

/// The master of a login that is no saved host (removed since, or refused when it was added) ends
/// with the server too.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stop_ends_the_master_of_a_host_that_is_not_saved() {
    use fugue_server::remote_ssh as ssh;
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let _env = SSH_CONFIG_ENV.lock().await;
    let sshd = Sshd::start();
    std::env::set_var(ssh::CONFIG_ENV, &sshd.config);
    let target = ssh::SshTarget::parse(&format!("ssh://{}@emptyhome:{}", user(), sshd.empty_port)).unwrap();
    let runtime = PathBuf::from(format!("/tmp/fg-stop-{}", short_id()));
    std::fs::create_dir_all(&runtime).unwrap();
    let dir = ssh::ssh_dir(&runtime).to_string_lossy().into_owned();
    let _kill = KillNaming(vec![dir.clone()]);
    assert!(ssh::connect(&runtime, &target).is_err(), "it has no fugue-server");
    assert!(!processes_naming(&dir).is_empty(), "its master stays for a while");
    ssh::shutdown(&runtime, &[]);
    none_left(&[&dir]).await;
    std::env::remove_var(ssh::CONFIG_ENV);
    let _ = std::fs::remove_dir_all(&runtime);
}

/// A master that ends just as it is asked something: ssh would log in to the host by itself then,
/// and leave a master of its own for two minutes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn asking_a_master_that_is_ending_makes_no_other() {
    use fugue_server::remote_ssh as ssh;
    if !Sshd::available() {
        eprintln!("skipped: no /usr/sbin/sshd or ssh-keygen");
        return;
    }
    let _env = SSH_CONFIG_ENV.lock().await;
    let sshd = Sshd::start();
    std::env::set_var(ssh::CONFIG_ENV, &sshd.config);
    let target = ssh::SshTarget::parse(&format!("ssh://{}@emptyhome:{}", user(), sshd.empty_port)).unwrap();
    let runtime = PathBuf::from(format!("/tmp/fg-ask-{}", short_id()));
    std::fs::create_dir_all(&runtime).unwrap();
    let ssh_dir = ssh::ssh_dir(&runtime);
    let dir = ssh_dir.to_string_lossy().into_owned();
    let _kill = KillNaming(vec![dir.clone()]);
    let logins = || sshd.log().matches("Accepted publickey").count();

    // Where the login's master listens: seen from a real one, which then ends.
    assert!(ssh::connect(&runtime, &target).is_err(), "it has no fugue-server");
    let control = std::fs::read_dir(&ssh_dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .find(|p| p.file_name().unwrap().to_string_lossy().starts_with("cm-"))
        .expect("a master listens");
    ssh::stop_master(&runtime, &target);
    none_left(&[&dir]).await;
    assert_eq!(logins(), 1, "{}", sshd.log());

    // One that takes the request, removes its socket and is gone.
    let _ = std::fs::remove_file(&control);
    let ending = std::os::unix::net::UnixListener::bind(&control).unwrap();
    let path = control.clone();
    let ending = std::thread::spawn(move || {
        let (asked, _) = ending.accept().unwrap();
        std::fs::remove_file(path).unwrap();
        drop(asked);
    });
    ssh::stop_master(&runtime, &target);
    ending.join().unwrap();
    assert_eq!(logins(), 1, "it logged in by itself: {}", sshd.log());
    assert!(!control.exists(), "a new master listens");
    none_left(&[&dir]).await;
    std::env::remove_var(ssh::CONFIG_ENV);
    let _ = std::fs::remove_dir_all(&runtime);
}
