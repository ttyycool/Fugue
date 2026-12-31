//! SSH remote hosts, dialled by this server the way the Fugue app dials them
//! (`apps/macos/Sources/Terminal/ServerClient.swift`: `connectSSH`, `probeOrStartRemoteSSHServer`,
//! `sshControlMasterArgs`, `reapOrphanedSSHTunnels`), so the Web Shell reaches the same hosts.
//!
//! - The user's own SSH setup: the system `ssh` (`/usr/bin/ssh` on macOS, `ssh` from `PATH`
//!   elsewhere), `~/.ssh/config`, keys and agent. `BatchMode=yes`: ssh never prompts; a host that
//!   wants a password or has an unknown host key fails with ssh's reason.
//! - Probe: one ssh command finds the host's fugue-server socket (`~/.local/state/fugue`,
//!   `$XDG_RUNTIME_DIR/fugue`, `/tmp/fugue-$(id -u)`), starting an installed `fugue-server` when
//!   none runs (the app's script, unchanged). Then `ssh -N -L <local sock>:<remote sock>`, and the
//!   link talks to the host over the local socket as it does to a socket host.
//! - ControlMaster multiplexing (`ControlPersist=120`): the tunnel reuses the probe's connection,
//!   and its forward then lives in that master. The master checks its connection
//!   (`ServerAliveInterval=15`, `ServerAliveCountMax=3`) and ends on a dead one; a link whose
//!   host stops answering pings ends the master itself (`remote_web`) before it tries again. Closing a link cancels its forward
//!   (`ssh -O cancel`); removing the host or stopping the server ends the master (`ssh -O exit`).
//!   A stop first ends the ssh processes that are still connecting, and lets no other start: each
//!   of them would leave a master of its own behind. So would a master asked something while it
//!   ends, if ssh had its way (`ask_master`).
//! - Files, in the server's runtime directory, never the app's (`/tmp/fugue-<uid>/cm-*`,
//!   `/tmp/fg-ssh-*`): `<runtime>/ssh/` (0700) holds the control sockets `cm-%C`, the local ends
//!   `t-<id>.sock` and `tunnels.json`, the tunnels this and earlier runs made. At startup the
//!   tunnels of a server that is gone are ended (the app's ledger, with the master's pid too).
//!   A runtime directory too long for a socket path uses `/tmp/fugue-ssh-<uid>-<hash>` instead.
//! - Environment: ssh gets the login shell's `PATH` (for `ProxyCommand` helpers) and the user
//!   session's agent. A server started by the menu bar helper or launchd may lack `SSH_AUTH_SOCK`:
//!   it is taken from this server's environment, else the login shell's, else launchd's (macOS) or
//!   the usual `$XDG_RUNTIME_DIR` agent sockets (Linux).
//! - Tests: debug builds take `FUGUE_SSH_CONFIG`, an ssh config file passed as `ssh -F` (a scratch
//!   key, port and known-hosts file), and then never look for an agent. Release builds ignore it.

use serde::{Deserialize, Serialize};
use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::time::Duration;

/// How long the probe may take (the app's `connectSSH` timeout).
pub const PROBE_TIMEOUT: Duration = Duration::from_secs(15);
/// How long the forwarded socket may take to answer (`min(timeout, 10)` in the app).
pub const TUNNEL_TIMEOUT: Duration = Duration::from_secs(10);
/// The whole connection: probe, tunnel and the `-O check` after.
pub const CONNECT_TIMEOUT: Duration = Duration::from_secs(27);
const LEDGER_FILE: &str = "tunnels.json";
/// The test-only ssh config (debug builds).
pub const CONFIG_ENV: &str = "FUGUE_SSH_CONFIG";

/// Why a host could not be reached: the page's code (`unreachable`, `timeout`, `auth`, `ssh`) and
/// the app's text for it.
#[derive(Debug, Clone, PartialEq)]
pub struct SshFailure {
    pub code: &'static str,
    pub text: Cow<'static, str>,
}

impl SshFailure {
    fn launch(code: &'static str, detail: &str) -> Self {
        // `FugueServerError.launchFailed(_)` as the app words it.
        Self { code, text: Cow::Owned(format!("Failed to launch fugue-server: {detail}")) }
    }
}

/// `ssh://[user@]host[:port]`, as the registry stores it, split for ssh.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct SshTarget {
    /// `user@host` or `host`: what ssh is given.
    pub destination: String,
    pub port: Option<u16>,
}

impl SshTarget {
    /// The target of a normalized `ssh://` address; `None` for anything ssh could take as an option.
    pub fn parse(address: &str) -> Option<Self> {
        let rest = address.strip_prefix("ssh://")?;
        let (user, hostport) = match rest.rfind('@') {
            Some(i) => (Some(&rest[..i]), &rest[i + 1..]),
            None => (None, rest),
        };
        let (host, port) = if let Some(inner) = hostport.strip_prefix('[') {
            let end = inner.find(']')?;
            let port = match inner[end + 1..].strip_prefix(':') {
                Some(p) => Some(p.parse::<u16>().ok()?),
                None if inner[end + 1..].is_empty() => None,
                None => return None,
            };
            (&inner[..end], port)
        } else {
            match hostport.rsplit_once(':') {
                Some((h, p)) => (h, Some(p.parse::<u16>().ok()?)),
                None => (hostport, None),
            }
        };
        let bad = |s: &str| s.is_empty() || s.starts_with('-') || s.chars().any(|c| c.is_whitespace() || c.is_control());
        if bad(host) || user.is_some_and(bad) {
            return None;
        }
        let destination = match user {
            Some(u) => format!("{u}@{host}"),
            None => host.to_string(),
        };
        Some(Self { destination, port })
    }
}

/// The app's probe (`probeOrStartRemoteSSHServer`), run by the host's shell.
pub const PROBE_SCRIPT: &str = r#"set -eu
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$PATH"
find_sock() {
  for s in "$HOME/.local/state/fugue/server.sock" "${XDG_RUNTIME_DIR:-/nonexistent}/fugue/server.sock" "/tmp/fugue-$(id -u)/server.sock"; do
    if [ -S "$s" ]; then
      printf 'FUGUE_REMOTE_SOCK=%s\n' "$s"
      return 0
    fi
  done
  return 1
}
if find_sock; then exit 0; fi
if command -v fugue-server >/dev/null 2>&1; then
  mkdir -p "$HOME/.local/state/fugue"
  nohup fugue-server --state-dir "$HOME/.local/state/fugue" >>"$HOME/.local/state/fugue/server.log" 2>&1 </dev/null &
  i=0
  while [ "$i" -lt 40 ]; do
    if find_sock; then exit 0; fi
    sleep 0.1
    i=$((i + 1))
  done
  echo "FUGUE_ERR=fugue-server started but socket did not appear" >&2
  exit 1
fi
echo "FUGUE_ERR=fugue-server not found on remote host (install at ~/.local/bin/fugue-server)" >&2
exit 1"#;

/// `script` as one word for the host's shell: `sh -c '<script>'`. (The app hands ssh `sh`, `-c`
/// and the script as separate words, which ssh joins with spaces; quoting keeps the script whole
/// whatever the login shell.)
pub fn remote_command(script: &str) -> String {
    format!("sh -c '{}'", script.replace('\'', r"'\''"))
}

/// The host's socket from the probe's output, or why there is none.
pub fn probe_result(stdout: &str, stderr: &str, destination: &str) -> Result<String, SshFailure> {
    if let Some(sock) = stdout
        .lines()
        .find_map(|l| l.strip_prefix("FUGUE_REMOTE_SOCK="))
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return Ok(sock.to_string());
    }
    Err(classify(stderr, &format!("Could not reach fugue-server on {destination}")))
}

/// ssh's (or the probe's) complaint as the app shows it, with the page's code. Only the probe's
/// own `FUGUE_ERR=` lines and ssh's known diagnostics are shown; other output (a login shell's
/// noise) is not.
pub fn classify(stderr: &str, fallback: &str) -> SshFailure {
    const AUTH: &[&str] = &[
        "permission denied",
        "host key verification failed",
        "too many authentication failures",
        "no matching host key type",
        "remote host identification has changed",
        "no supported authentication methods",
    ];
    const TIMEOUT: &[&str] = &["timed out", "timeout"];
    const UNREACHABLE: &[&str] = &[
        "connection refused",
        "could not resolve hostname",
        "no route to host",
        "network is unreachable",
        "host is down",
        "connection closed",
        "connection reset",
        "nodename nor servname",
        "name or service not known",
        "temporary failure in name resolution",
        "kex_exchange_identification",
    ];
    let clean = |line: &str| -> String {
        let text: String = line.chars().filter(|c| !c.is_control()).collect();
        text.trim().chars().take(200).collect()
    };
    if let Some(err) = stderr.lines().find_map(|l| l.split_once("FUGUE_ERR=").map(|(_, e)| clean(e))) {
        return SshFailure::launch("ssh", &err);
    }
    let lines: Vec<&str> = stderr.lines().map(str::trim).filter(|l| !l.is_empty()).collect();
    for (code, needles) in [("auth", AUTH), ("timeout", TIMEOUT), ("unreachable", UNREACHABLE)] {
        if let Some(line) = lines.iter().rev().find(|l| {
            let lower = l.to_ascii_lowercase();
            needles.iter().any(|n| lower.contains(n))
        }) {
            return SshFailure::launch(code, &clean(line));
        }
    }
    SshFailure::launch("ssh", fallback)
}

/// The `SSH_AUTH_SOCK` ssh should get: this server's own when it is a socket, else the login
/// shell's, else the first of `others` (launchd's, the session's usual sockets) that is one.
pub fn agent_socket(own: Option<&str>, login: Option<&str>, others: &[String], is_socket: &dyn Fn(&str) -> bool) -> Option<String> {
    own.into_iter()
        .chain(login)
        .chain(others.iter().map(String::as_str))
        .map(str::trim)
        .find(|s| !s.is_empty() && is_socket(s))
        .map(String::from)
}

/// Where this server keeps its ssh files for `runtime_dir`.
pub fn ssh_dir(runtime_dir: &Path) -> PathBuf {
    let preferred = runtime_dir.join("ssh");
    // `cm-` + 40 hex characters (`%C`) + the `.` and 16 characters ssh adds while it binds must
    // fit a Unix socket address (104 bytes on macOS, 108 on Linux).
    if preferred.as_os_str().len() + 4 + 40 + 17 < 100 {
        return preferred;
    }
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in runtime_dir.as_os_str().to_string_lossy().as_bytes() {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    PathBuf::from(format!("/tmp/fugue-ssh-{}-{:08x}", uid(), hash as u32))
}

#[cfg(unix)]
fn uid() -> u32 {
    unsafe { libc::getuid() }
}

#[cfg(not(unix))]
fn uid() -> u32 {
    0
}

/// One tunnel in `tunnels.json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LedgerEntry {
    pub owner_pid: u32,
    pub ssh_pid: u32,
    /// The ControlMaster process holding the forward (`ssh -O check`), when known.
    #[serde(default)]
    pub master_pid: u32,
    pub socket_path: String,
}

#[cfg(unix)]
pub use unix::*;

#[cfg(unix)]
mod unix {
    use super::*;
    use parking_lot::Mutex;
    use std::collections::BTreeMap;
    use std::io::Read;
    use std::os::unix::fs::PermissionsExt;
    use std::os::unix::net::UnixStream;
    use std::process::{Child, Command, Stdio};
    use std::sync::Arc;
    use std::time::Instant;

    static LEDGER_LOCK: Mutex<()> = Mutex::new(());

    /// The ssh processes this process runs that connect to a host, by the ssh directory of the
    /// server they belong to.
    static RUNNING: Mutex<BTreeMap<PathBuf, Running>> = Mutex::new(BTreeMap::new());

    #[derive(Default)]
    struct Running {
        ssh: Vec<(SshTarget, Arc<Mutex<Child>>)>,
        /// Every login one was started for: its master may still be there.
        logins: Vec<SshTarget>,
        /// The server has stopped (`shutdown`): no other starts.
        stopped: bool,
    }

    /// An ssh process that connects to a host, listed in `RUNNING` until this is dropped.
    struct Ssh {
        dir: PathBuf,
        child: Arc<Mutex<Child>>,
    }

    impl Ssh {
        fn start(dir: &Path, target: &SshTarget, cmd: &mut Command) -> Result<Self, SshFailure> {
            // Held while it starts: a stop finds it listed, or it does not start.
            let mut running = RUNNING.lock();
            let here = running.entry(dir.to_path_buf()).or_default();
            if here.stopped {
                return Err(SshFailure::launch("ssh", "the server is stopping"));
            }
            let child = cmd.spawn().map_err(|e| SshFailure::launch("ssh", &format!("ssh could not run: {e}")))?;
            let child = Arc::new(Mutex::new(child));
            here.ssh.push((target.clone(), Arc::clone(&child)));
            if !here.logins.contains(target) {
                here.logins.push(target.clone());
            }
            Ok(Self { dir: dir.to_path_buf(), child })
        }

        fn end(&self) {
            end(&self.child);
        }
    }

    impl Drop for Ssh {
        fn drop(&mut self) {
            if let Some(here) = RUNNING.lock().get_mut(&self.dir) {
                here.ssh.retain(|(_, child)| !Arc::ptr_eq(child, &self.child));
            }
        }
    }

    fn end(child: &Mutex<Child>) {
        let mut child = child.lock();
        let _ = child.kill();
        let _ = child.wait();
    }

    fn program() -> &'static str {
        if cfg!(target_os = "macos") {
            "/usr/bin/ssh"
        } else {
            "ssh"
        }
    }

    /// The test-only ssh config (`FUGUE_SSH_CONFIG`), read only in debug builds.
    pub fn test_config() -> Option<PathBuf> {
        if !cfg!(debug_assertions) {
            return None;
        }
        std::env::var_os(CONFIG_ENV).filter(|v| !v.is_empty()).map(PathBuf::from)
    }

    fn is_socket(path: &str) -> bool {
        use std::os::unix::fs::FileTypeExt;
        std::fs::metadata(path).is_ok_and(|m| m.file_type().is_socket())
    }

    #[cfg(target_os = "macos")]
    fn session_agents() -> Vec<String> {
        // The agent launchd gives the user's login session (`com.openssh.ssh-agent`).
        Command::new("/bin/launchctl")
            .args(["getenv", "SSH_AUTH_SOCK"])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .output()
            .ok()
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty())
            .into_iter()
            .collect()
    }

    #[cfg(not(target_os = "macos"))]
    fn session_agents() -> Vec<String> {
        let Some(run) = std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from) else { return Vec::new() };
        ["ssh-agent.socket", "openssh_agent", "gcr/ssh", "keyring/ssh"]
            .iter()
            .map(|p| run.join(p).to_string_lossy().into_owned())
            .collect()
    }

    /// The environment changes ssh runs with: the login `PATH`, the agent, never a prompt.
    fn environment() -> Vec<(&'static str, Option<String>)> {
        let mut env: Vec<(&'static str, Option<String>)> = vec![("SSH_ASKPASS_REQUIRE", Some("never".into()))];
        if let Some(path) = crate::terminal_env::terminal_path() {
            env.push(("PATH", Some(path.to_string_lossy().into_owned())));
        }
        if test_config().is_some() {
            // Tests reach their scratch sshd with their scratch key only.
            env.push(("SSH_AUTH_SOCK", None));
            return env;
        }
        let own = std::env::var("SSH_AUTH_SOCK").ok();
        let login = crate::terminal_env::login_environment()
            .into_iter()
            .find(|(k, _)| k == "SSH_AUTH_SOCK")
            .map(|(_, v)| v);
        let found = if own.as_deref().is_some_and(is_socket) {
            own
        } else {
            agent_socket(None, login.as_deref(), &session_agents(), &is_socket)
        };
        if let Some(sock) = found {
            env.push(("SSH_AUTH_SOCK", Some(sock)));
        }
        env
    }

    fn quoted(value: &str) -> String {
        if value.chars().any(char::is_whitespace) {
            format!("\"{value}\"")
        } else {
            value.to_string()
        }
    }

    /// The app's `sshControlMasterArgs`, with this server's directory. Whichever ssh becomes the
    /// ControlMaster (the probe, usually) checks its connection every 15 s and gives up after
    /// three unanswered checks: a master on a dead connection (the Mac slept, the network
    /// changed) ends within a minute instead of holding every later try.
    pub fn control_args(dir: &Path) -> Vec<String> {
        vec![
            "-o".into(),
            "ControlMaster=auto".into(),
            "-o".into(),
            format!("ControlPath={}", quoted(&format!("{}/cm-%C", dir.display()))),
            "-o".into(),
            "ControlPersist=120".into(),
            "-o".into(),
            "ServerAliveInterval=15".into(),
            "-o".into(),
            "ServerAliveCountMax=3".into(),
        ]
    }

    /// `ssh [-F test config] <options> <control options> [-p port] <tail>`.
    pub fn command(dir: &Path, target: &SshTarget, options: &[&str], tail: &[String]) -> Command {
        let mut cmd = Command::new(program());
        if let Some(config) = test_config() {
            cmd.arg("-F").arg(config);
        }
        cmd.args(options).args(control_args(dir));
        if let Some(port) = target.port {
            cmd.arg("-p").arg(port.to_string());
        }
        cmd.args(tail);
        for (key, value) in environment() {
            match value {
                Some(v) => cmd.env(key, v),
                None => cmd.env_remove(key),
            };
        }
        cmd.stdin(Stdio::null());
        cmd
    }

    /// Makes `dir` (0700, ours, not a link).
    pub fn ensure_dir(dir: &Path) -> std::io::Result<()> {
        std::fs::create_dir_all(dir)?;
        let meta = std::fs::symlink_metadata(dir)?;
        use std::os::unix::fs::MetadataExt;
        if !meta.is_dir() || meta.uid() != uid() {
            return Err(std::io::Error::new(std::io::ErrorKind::PermissionDenied, "ssh directory is not this user's"));
        }
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
    }

    fn alive(pid: u32) -> bool {
        if pid <= 1 {
            return false;
        }
        let rc = unsafe { libc::kill(pid as libc::pid_t, 0) };
        rc == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
    }

    #[cfg(target_os = "macos")]
    fn executable(pid: u32) -> Option<PathBuf> {
        let mut buf = vec![0u8; 4096];
        let len = unsafe { libc::proc_pidpath(pid as libc::c_int, buf.as_mut_ptr().cast(), buf.len() as u32) };
        (len > 0).then(|| PathBuf::from(String::from_utf8_lossy(&buf[..len as usize]).into_owned()))
    }

    #[cfg(not(target_os = "macos"))]
    fn executable(pid: u32) -> Option<PathBuf> {
        std::fs::read_link(format!("/proc/{pid}/exe")).ok()
    }

    /// Whether `pid` runs ssh (the app's `isSSHProcess`): a pid reused by anything else is left alone.
    pub fn is_ssh_process(pid: u32) -> bool {
        pid > 1 && executable(pid).is_some_and(|p| p.file_name().is_some_and(|n| n == "ssh"))
    }

    fn terminate(pid: u32) {
        if alive(pid) && is_ssh_process(pid) {
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGTERM);
            }
        }
    }

    pub fn read_ledger(dir: &Path) -> Vec<LedgerEntry> {
        std::fs::read(dir.join(LEDGER_FILE))
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default()
    }

    fn write_ledger(dir: &Path, entries: &[LedgerEntry]) {
        if let Ok(bytes) = serde_json::to_vec(entries) {
            let _ = fugue_conversations::private_file::write_private_file(&dir.join(LEDGER_FILE), &bytes);
        }
    }

    fn update_ledger(dir: &Path, change: impl FnOnce(&mut Vec<LedgerEntry>)) {
        let _guard = LEDGER_LOCK.lock();
        let mut entries = read_ledger(dir);
        let before = entries.clone();
        change(&mut entries);
        if entries != before {
            write_ledger(dir, &entries);
        }
    }

    /// Ends the tunnels earlier servers left behind (the app's `reapOrphanedSSHTunnels`): a
    /// tunnel whose server is gone loses its ssh processes and socket; one whose processes are
    /// gone loses its socket. Returns how many entries went.
    pub fn reap_orphans(dir: &Path) -> usize {
        let me = std::process::id();
        let _guard = LEDGER_LOCK.lock();
        let entries = read_ledger(dir);
        let mut kept = Vec::new();
        for entry in &entries {
            let owner_gone = entry.owner_pid != me && !alive(entry.owner_pid);
            let ssh_gone = !alive(entry.ssh_pid) && !alive(entry.master_pid);
            if owner_gone {
                terminate(entry.ssh_pid);
                terminate(entry.master_pid);
                let _ = std::fs::remove_file(&entry.socket_path);
            } else if ssh_gone {
                let _ = std::fs::remove_file(&entry.socket_path);
            } else {
                kept.push(entry.clone());
            }
        }
        let reaped = entries.len() - kept.len();
        if reaped > 0 {
            write_ledger(dir, &kept);
            tracing::info!(reaped, "remote hosts: ended ssh tunnels a previous server left");
        }
        reaped
    }

    /// Runs `child` to its end within `timeout`, with its output; `None` when it took longer
    /// (it is then killed).
    fn finish(child: &Mutex<Child>, timeout: Duration) -> Option<(std::process::ExitStatus, String, String)> {
        let take = |pipe: Option<Box<dyn Read + Send>>| {
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let mut out = Vec::new();
                if let Some(mut pipe) = pipe {
                    let _ = pipe.read_to_end(&mut out);
                }
                let _ = tx.send(out);
            });
            rx
        };
        let (stdout, stderr) = {
            let mut child = child.lock();
            (child.stdout.take(), child.stderr.take())
        };
        let out = take(stdout.map(|p| Box::new(p) as Box<dyn Read + Send>));
        let err = take(stderr.map(|p| Box::new(p) as Box<dyn Read + Send>));
        let deadline = Instant::now() + timeout;
        let mut step = Duration::from_millis(5);
        let status = loop {
            let ended = child.lock().try_wait();
            match ended {
                Ok(Some(status)) => break status,
                Ok(None) if Instant::now() < deadline => {
                    std::thread::sleep(step);
                    step = (step * 3 / 2).min(Duration::from_millis(40));
                }
                _ => {
                    end(child);
                    return None;
                }
            }
        };
        // A ControlMaster that went to the background lets go of the pipes; never wait long.
        let text = |rx: std::sync::mpsc::Receiver<Vec<u8>>| {
            rx.recv_timeout(Duration::from_secs(2)).map(|b| String::from_utf8_lossy(&b).into_owned()).unwrap_or_default()
        };
        Some((status, text(out), text(err)))
    }

    /// Finds (or starts) the host's fugue-server: its socket path on the host.
    pub fn probe(dir: &Path, target: &SshTarget, timeout: Duration) -> Result<String, SshFailure> {
        let tail = [target.destination.clone(), remote_command(PROBE_SCRIPT)];
        let mut cmd = command(dir, target, &["-o", "BatchMode=yes", "-o", "ConnectTimeout=8"], &tail);
        let ssh = Ssh::start(dir, target, cmd.stdout(Stdio::piped()).stderr(Stdio::piped()))?;
        match finish(&ssh.child, timeout) {
            None => Err(SshFailure::launch("timeout", &format!("Timed out reaching {} over SSH", target.destination))),
            Some((_, stdout, stderr)) => probe_result(&stdout, &stderr, &target.destination),
        }
    }

    /// A forward from a local socket to the host's server, ended when dropped.
    pub struct Tunnel {
        dir: PathBuf,
        target: SshTarget,
        remote: String,
        local: PathBuf,
        ssh: Mutex<Option<Ssh>>,
        stopped: std::sync::atomic::AtomicBool,
    }

    impl Tunnel {
        pub fn local_path(&self) -> &Path {
            &self.local
        }

        /// Ends the forward: its ssh, the master's copy of it (`-O cancel`), its socket, its entry.
        pub fn stop(&self) {
            if self.stopped.swap(true, std::sync::atomic::Ordering::AcqRel) {
                return;
            }
            if let Some(ssh) = self.ssh.lock().take() {
                ssh.end();
            }
            let forward = format!("{}:{}", self.local.display(), self.remote);
            ask_master(&self.dir, &self.target, &["cancel", "-L", &forward]);
            let _ = std::fs::remove_file(&self.local);
            let local = self.local.to_string_lossy().into_owned();
            update_ledger(&self.dir, |entries| entries.retain(|e| e.socket_path != local));
        }
    }

    impl Drop for Tunnel {
        fn drop(&mut self) {
            if self.stopped.load(std::sync::atomic::Ordering::Acquire) {
                return;
            }
            // Off the async runtime: ssh -O cancel waits for the master's answer.
            let tunnel = Tunnel {
                dir: self.dir.clone(),
                target: self.target.clone(),
                remote: self.remote.clone(),
                local: self.local.clone(),
                ssh: Mutex::new(self.ssh.lock().take()),
                stopped: std::sync::atomic::AtomicBool::new(false),
            };
            self.stopped.store(true, std::sync::atomic::Ordering::Release);
            std::thread::spawn(move || tunnel.stop());
        }
    }

    fn run_quietly(mut cmd: Command) -> Option<String> {
        let child = cmd.stdout(Stdio::null()).stderr(Stdio::piped()).spawn().ok()?;
        finish(&Mutex::new(child), Duration::from_secs(5)).map(|(_, _, err)| err)
    }

    /// `ssh -O <request>` to the login's master, and what ssh said.
    ///
    /// A master that ends at this very moment takes the request and does not answer. ssh does not
    /// give up then: it goes on as if there was no `-O`, logs in to the host and leaves a master of
    /// its own (OpenSSH 9.6 to 10.2, `muxclient`). These options, which go before `control_args`
    /// and so win, let no such login succeed, nor leave a master.
    fn ask_master(dir: &Path, target: &SshTarget, request: &[&str]) -> Option<String> {
        let options = [
            "-o",
            "BatchMode=yes",
            "-o",
            "ControlMaster=no",
            "-o",
            "ControlPersist=no",
            "-o",
            "PreferredAuthentications=none",
        ];
        let mut tail = vec!["-O".to_string()];
        tail.extend(request.iter().map(|r| r.to_string()));
        tail.push(target.destination.clone());
        run_quietly(command(dir, target, &options, &tail))
    }

    fn short_id() -> String {
        uuid::Uuid::new_v4().simple().to_string()[..8].to_string()
    }

    /// `ssh -N -L <local>:<remote>` (the app's options), and a connection to the local end once it
    /// answers. Through a ControlMaster the ssh asks the master to forward and ends at once; on
    /// its own it stays and holds the forward.
    pub fn open_tunnel(dir: &Path, target: &SshTarget, remote: &str, timeout: Duration) -> Result<(Tunnel, UnixStream), SshFailure> {
        let local = dir.join(format!("t-{}.sock", short_id()));
        let _ = std::fs::remove_file(&local);
        let forward = format!("{}:{remote}", local.display());
        let options = [
            "-N",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=8",
            "-o",
            "ExitOnForwardFailure=yes",
            "-o",
            "StreamLocalBindUnlink=yes",
        ];
        let tail = ["-L".to_string(), forward, target.destination.clone()];
        let mut cmd = command(dir, target, &options, &tail);
        let ssh = Ssh::start(dir, target, cmd.stdout(Stdio::null()).stderr(Stdio::piped()))?;
        let local_text = local.to_string_lossy().into_owned();
        let entry = LedgerEntry { owner_pid: std::process::id(), ssh_pid: ssh.child.lock().id(), master_pid: 0, socket_path: local_text.clone() };
        update_ledger(dir, |entries| {
            entries.retain(|e| e.socket_path != local_text);
            entries.push(entry);
        });
        let tunnel = Tunnel {
            dir: dir.to_path_buf(),
            target: target.clone(),
            remote: remote.to_string(),
            local: local.clone(),
            ssh: Mutex::new(None),
            stopped: std::sync::atomic::AtomicBool::new(false),
        };
        let deadline = Instant::now() + timeout;
        let mut step = Duration::from_millis(5);
        let mut exited: Option<(std::process::ExitStatus, Instant)> = None;
        let stream = loop {
            if let Ok(stream) = UnixStream::connect(&local) {
                break stream;
            }
            if exited.is_none() {
                exited = ssh.child.lock().try_wait().ok().flatten().map(|s| (s, Instant::now()));
            }
            // Ended with an error, or ended well (its master took the forward) and the forward
            // still does not answer a second later.
            if let Some((status, at)) = exited {
                if !status.success() || at.elapsed() > Duration::from_secs(1) {
                    let mut err = String::new();
                    let complaints = ssh.child.lock().stderr.take();
                    if let Some(mut pipe) = complaints {
                        let _ = pipe.read_to_string(&mut err);
                    }
                    tunnel.stop();
                    return Err(classify(&err, "SSH tunnel exited before connecting"));
                }
            }
            if Instant::now() >= deadline {
                ssh.end();
                tunnel.stop();
                return Err(SshFailure::launch("timeout", &format!("Timed out opening SSH tunnel to {}", target.destination)));
            }
            std::thread::sleep(step);
            step = (step * 8 / 5).min(Duration::from_millis(40));
        };
        // Drain its complaints so a long-lived ssh never blocks on a full pipe.
        let complaints = ssh.child.lock().stderr.take();
        if let Some(mut pipe) = complaints {
            std::thread::spawn(move || {
                let mut sink = Vec::new();
                let _ = pipe.read_to_end(&mut sink);
            });
        }
        let runs_on = exited.is_none() && ssh.child.lock().try_wait().ok().flatten().is_none();
        *tunnel.ssh.lock() = runs_on.then_some(ssh);
        // The master that holds the forward, so a later start can end it if this server dies.
        if let Some(pid) = ask_master(dir, target, &["check"]).and_then(|t| master_pid(&t)) {
            update_ledger(dir, |entries| {
                if let Some(e) = entries.iter_mut().find(|e| e.socket_path == local_text) {
                    e.master_pid = pid;
                }
            });
        }
        Ok((tunnel, stream))
    }

    /// `Master running (pid=123)` → 123.
    pub fn master_pid(check_output: &str) -> Option<u32> {
        let start = check_output.find("pid=")? + 4;
        let digits: String = check_output[start..].chars().take_while(char::is_ascii_digit).collect();
        digits.parse().ok()
    }

    /// Probe, then tunnel: a connection to the host's server.
    pub fn connect(runtime_dir: &Path, target: &SshTarget) -> Result<(Tunnel, UnixStream), SshFailure> {
        let dir = ssh_dir(runtime_dir);
        ensure_dir(&dir).map_err(|e| SshFailure::launch("ssh", &format!("cannot use {}: {e}", dir.display())))?;
        reap_orphans(&dir);
        let remote = probe(&dir, target, PROBE_TIMEOUT)?;
        open_tunnel(&dir, target, &remote, TUNNEL_TIMEOUT)
    }

    /// Ends the host's ControlMaster (`ssh -O exit`): its host was removed.
    pub fn stop_master(runtime_dir: &Path, target: &SshTarget) {
        let dir = ssh_dir(runtime_dir);
        if !dir.is_dir() {
            return;
        }
        ask_master(&dir, target, &["exit"]);
    }

    /// The server is stopping: every tunnel it made ends, with the masters of `targets` and of
    /// every other login it used (a host removed since, one that was not saved), and no other
    /// starts.
    pub fn shutdown(runtime_dir: &Path, targets: &[SshTarget]) {
        let dir = ssh_dir(runtime_dir);
        // One that is still connecting becomes a master, or leaves one, once it has: it has to end
        // before the masters do.
        let (running, logins) = {
            let mut running = RUNNING.lock();
            let here = running.entry(dir.clone()).or_default();
            here.stopped = true;
            (std::mem::take(&mut here.ssh), std::mem::take(&mut here.logins))
        };
        for (_, child) in running {
            end(&child);
        }
        let mut targets = targets.to_vec();
        for login in logins {
            if !targets.contains(&login) {
                targets.push(login);
            }
        }
        if !dir.is_dir() {
            return;
        }
        let me = std::process::id();
        let mine: Vec<LedgerEntry> = read_ledger(&dir).into_iter().filter(|e| e.owner_pid == me).collect();
        for target in &targets {
            stop_master(runtime_dir, target);
        }
        for entry in &mine {
            terminate(entry.ssh_pid);
            terminate(entry.master_pid);
            let _ = std::fs::remove_file(&entry.socket_path);
        }
        update_ledger(&dir, |entries| entries.retain(|e| e.owner_pid != me));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn targets_are_the_registrys_ssh_addresses_and_never_an_option() {
        let t = SshTarget::parse("ssh://me@10.0.0.1:2222").unwrap();
        assert_eq!((t.destination.as_str(), t.port), ("me@10.0.0.1", Some(2222)));
        let t = SshTarget::parse("ssh://box").unwrap();
        assert_eq!((t.destination.as_str(), t.port), ("box", None));
        let t = SshTarget::parse("ssh://me@[::1]:22").unwrap();
        assert_eq!((t.destination.as_str(), t.port), ("me@::1", Some(22)));
        assert_eq!(SshTarget::parse("ssh://-oProxyCommand=x"), None);
        assert_eq!(SshTarget::parse("ssh://-x@box"), None);
        assert_eq!(SshTarget::parse("ssh://me@box:99999"), None);
        assert_eq!(SshTarget::parse("http://box"), None);
    }

    #[test]
    fn the_probe_script_reaches_the_host_whole() {
        let cmd = remote_command("printf 'a'; echo \"$HOME\"");
        assert_eq!(cmd, r#"sh -c 'printf '\''a'\''; echo "$HOME"'"#);
        assert!(PROBE_SCRIPT.contains("FUGUE_REMOTE_SOCK=%s\\n"));
        assert!(PROBE_SCRIPT.contains("nohup fugue-server --state-dir \"$HOME/.local/state/fugue\""));
    }

    #[test]
    fn the_probes_answer_and_sshs_complaints_read_as_the_app_shows_them() {
        assert_eq!(probe_result("noise\nFUGUE_REMOTE_SOCK=/home/me/.local/state/fugue/server.sock\n", "", "me@box"), Ok("/home/me/.local/state/fugue/server.sock".into()));
        let f = probe_result("", "FUGUE_ERR=fugue-server not found on remote host (install at ~/.local/bin/fugue-server)\n", "me@box").unwrap_err();
        assert_eq!(f.code, "ssh");
        assert_eq!(f.text, "Failed to launch fugue-server: fugue-server not found on remote host (install at ~/.local/bin/fugue-server)");
        let f = probe_result("", "me@box: Permission denied (publickey).\r\n", "me@box").unwrap_err();
        assert_eq!((f.code, f.text.as_ref()), ("auth", "Failed to launch fugue-server: me@box: Permission denied (publickey)."));
        assert_eq!(classify("Host key verification failed.", "x").code, "auth");
        assert_eq!(classify("ssh: connect to host box port 22: Operation timed out", "x").code, "timeout");
        assert_eq!(classify("ssh: connect to host 127.0.0.1 port 9: Connection refused", "x").code, "unreachable");
        assert_eq!(classify("ssh: Could not resolve hostname devbox.invalid: nodename nor servname provided, or not known", "x").code, "unreachable");
        // A login shell's noise is never shown.
        let f = probe_result("", "welcome, your token is s3cret\n", "me@box").unwrap_err();
        assert_eq!((f.code, f.text.as_ref()), ("ssh", "Failed to launch fugue-server: Could not reach fugue-server on me@box"));
    }

    #[test]
    fn the_agent_is_the_servers_else_the_login_shells_else_the_sessions() {
        let socks = ["/s/login", "/s/launchd"];
        let is = |p: &str| socks.contains(&p);
        assert_eq!(agent_socket(Some("/s/gone"), Some("/s/login"), &[], &is).as_deref(), Some("/s/login"));
        assert_eq!(agent_socket(None, None, &["/s/launchd".into()], &is).as_deref(), Some("/s/launchd"));
        assert_eq!(agent_socket(Some(""), Some("/s/gone"), &["/x".into()], &is), None);
    }

    #[test]
    fn the_ssh_folder_is_the_servers_and_fits_a_socket_path() {
        assert_eq!(ssh_dir(Path::new("/tmp/fugue-501")), PathBuf::from("/tmp/fugue-501/ssh"));
        let long = PathBuf::from(format!("/private/tmp/{}", "x".repeat(60)));
        let dir = ssh_dir(&long);
        assert!(dir.starts_with("/tmp") && dir.to_string_lossy().starts_with("/tmp/fugue-ssh-"), "{}", dir.display());
        assert_ne!(dir, ssh_dir(&long.join("other")));
        assert!(dir.as_os_str().len() + 4 + 40 + 17 < 100);
    }

    #[cfg(unix)]
    #[test]
    fn the_master_pid_comes_from_ssh_o_check() {
        assert_eq!(master_pid("Master running (pid=52949)\r\n"), Some(52949));
        assert_eq!(master_pid("Control socket connect(/x): No such file or directory"), None);
    }

    #[cfg(unix)]
    #[test]
    fn a_dead_servers_tunnels_are_reaped_and_a_live_ones_kept() {
        let dir = std::env::temp_dir().join(format!("fugue-ssh-ledger-{}", uuid::Uuid::new_v4().simple()));
        ensure_dir(&dir).unwrap();
        let sock = |n: &str| dir.join(n).to_string_lossy().into_owned();
        for n in ["a.sock", "b.sock", "c.sock"] {
            std::fs::write(dir.join(n), b"").unwrap();
        }
        // A pid that is surely gone: a child that has been waited for.
        let mut gone = std::process::Command::new("/bin/sh").args(["-c", "exit 0"]).spawn().unwrap();
        let gone_pid = gone.id();
        gone.wait().unwrap();
        // A live process that is not ssh: never signalled.
        let mut sleeper = std::process::Command::new("/bin/sleep").arg("30").spawn().unwrap();
        let me = std::process::id();
        let entries = vec![
            LedgerEntry { owner_pid: gone_pid, ssh_pid: sleeper.id(), master_pid: 0, socket_path: sock("a.sock") },
            LedgerEntry { owner_pid: me, ssh_pid: gone_pid, master_pid: 0, socket_path: sock("b.sock") },
            LedgerEntry { owner_pid: me, ssh_pid: sleeper.id(), master_pid: 0, socket_path: sock("c.sock") },
        ];
        std::fs::write(dir.join(LEDGER_FILE), serde_json::to_vec(&entries).unwrap()).unwrap();
        assert_eq!(reap_orphans(&dir), 2);
        assert_eq!(read_ledger(&dir), vec![entries[2].clone()]);
        assert!(!dir.join("a.sock").exists() && !dir.join("b.sock").exists() && dir.join("c.sock").exists());
        assert!(sleeper.try_wait().unwrap().is_none(), "a process that is not ssh is left alone");
        let _ = sleeper.kill();
        let _ = sleeper.wait();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
