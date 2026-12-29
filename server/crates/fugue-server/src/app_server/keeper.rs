//! Hosted app-servers that outlive their server in Fugue Host.
//!
//! A keeper is one worker in this runtime directory's app-server host, a Fugue Host process
//! apart from the one the terminals are in. It is the `codex app-server` / TRAE app-server's
//! parent, sends its output to `<runtime>/app-server/<stem>-<port>.log`, and keeps it for the
//! servers that come and go:
//!
//! - **real stop** (`server.shutdown`, SIGTERM/SIGINT, logout): the server says `Stop`; the keeper
//!   ends the app-server (SIGTERM, SIGKILL after 3 s) and exits its worker. Only an
//!   older server's dedicated keeper handles these signals directly.
//! - **restart keeping the terminals** (`server.restart {keep_terminals}`, SIGUSR1/SIGUSR2): the
//!   server says `Detach`; the app-server runs on, a turn in flight included.
//! - **crash**: the server's connection ends without a word; the same as `Detach`.
//! - **adoption**: the next server finds the keeper's record, connects, says `Hello`, gets
//!   `Welcome` (the app-server's URL and pid) and proxies to the same app-server; its CLIs, which
//!   reconnect by themselves with the same token, get their threads back with `thread/resume`.
//! - **orphan timeout**: a keeper no server has spoken to for `orphan_timeout_ms` (15 min by
//!   default) ends its app-server and exits.
//! - **the app-server exits**: the keeper reports its exit to its server (which starts a new one
//!   as before) and exits.
//!
//! The protocol reuses the holders' framing (`fugue_pty::holder::protocol`): JSON payloads, the
//! server offers a version range, fields are only ever added.

use fugue_pty::holder::protocol::{self as framing, Message};
use serde::{Deserialize, Serialize};
use fugue_pty::holder::ExitWatch;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicI32, Ordering};
use std::time::{Duration, Instant};

/// The subcommand of the server binary that runs a keeper.
pub const SUBCOMMAND: &str = "app-server-keeper";
/// The keeper protocol this build speaks, and the oldest it still speaks.
pub const VERSION: u32 = 1;
pub const MIN_VERSION: u32 = 1;
/// How long a keeper waits for a server before it ends its app-server. A restart or an update
/// takes seconds and the apps start the server again on demand, so a crashed server is normally
/// back within a minute; the Codex CLI stops reconnecting after about 120 s and then waits for the
/// user's "Try again", which is when a later server still finds the turn. Fifteen minutes also lets
/// a long turn finish for whoever comes back, without leaving a model-running process behind for
/// good when nobody does.
pub const DEFAULT_ORPHAN_TIMEOUT: Duration = Duration::from_secs(15 * 60);
/// `FUGUE_APP_SERVER_KEEPER`: `0`/`off`/`false`/`no` runs app-servers under the old watchdog (they
/// end with the server), `1`/`on`/`true`/`yes` under keepers; unset, the platform default (as for
/// PTY holders: macOS).
pub const KEEPER_ENV: &str = "FUGUE_APP_SERVER_KEEPER";
/// `FUGUE_APP_SERVER_ORPHAN_SECS`: the orphan timeout in seconds (fractions allowed; tests).
pub const ORPHAN_ENV: &str = "FUGUE_APP_SERVER_ORPHAN_SECS";
/// See [`KeeperConfig::for_tests_from_environment`].
pub const TEST_EXE_ENV: &str = "FUGUE_TEST_APP_SERVER_KEEPER_EXE";

/// How long a stopped app-server has before SIGKILL.
const STOP_GRACE: Duration = Duration::from_secs(3);
/// The app-server's log is emptied once it grows past this (checked every minute): its writes
/// go on at the new end (the file is open for appending), so the log stays bounded however long
/// the app-server runs.
const LOG_MAX: u64 = 8 << 20;
const LOG_CHECK: Duration = Duration::from_secs(60);
/// How long the start spec may take to arrive.
const SPEC_TIMEOUT: Duration = Duration::from_secs(10);

pub mod kind {
    /// server → keeper: `Hello` (the holders' type).
    pub const HELLO: u8 = 1;
    /// keeper → server: `KeeperWelcome`.
    pub const WELCOME: u8 = 2;
    /// keeper → server: no version in common.
    pub const REFUSE: u8 = 3;
    /// server → keeper (first message on its socket pair): `StartSpec`.
    pub const START: u8 = 4;
    /// keeper → server: `StartFailed`.
    pub const START_FAILED: u8 = 5;
    /// keeper → server: the app-server exited (`ExitInfo`); the keeper exits too.
    pub const EXIT: u8 = 6;
    /// server → keeper: end the app-server and exit (a real stop).
    pub const STOP: u8 = 7;
    /// server → keeper: this server lets go; keep the app-server for the next one.
    pub const DETACH: u8 = 8;
    /// New host only: supervise a live upstream whose host died.
    pub const RECOVER: u8 = 9;
}

/// Whether and with what the server starts keepers.
#[derive(Debug, Clone)]
pub struct KeeperConfig {
    /// The server binary used to locate the shared host for this install.
    pub exe: PathBuf,
    pub orphan_timeout: Duration,
}

impl KeeperConfig {
    pub fn new(exe: PathBuf) -> Self {
        Self { exe, orphan_timeout: DEFAULT_ORPHAN_TIMEOUT }
    }

    /// Tests: `FUGUE_TEST_APP_SERVER_KEEPER_EXE=<fugue-server binary>` makes every hub created in
    /// the process run its app-servers under keepers of that binary (with
    /// [`ORPHAN_ENV`] as their orphan timeout when set), so the existing suites can run on keepers.
    pub fn for_tests_from_environment() -> Option<Self> {
        let exe = std::env::var_os(TEST_EXE_ENV).filter(|v| !v.is_empty())?;
        let mut config = Self::new(PathBuf::from(exe));
        if let Some(secs) = std::env::var(ORPHAN_ENV).ok().and_then(|v| v.trim().parse::<f64>().ok()).filter(|s| *s > 0.0) {
            config.orphan_timeout = Duration::from_secs_f64(secs);
        }
        Some(config)
    }

    /// The keepers the server binary starts: itself (links resolved), unless [`KEEPER_ENV`] or
    /// the platform default says no.
    pub fn from_environment() -> Option<Self> {
        let wanted = match std::env::var(KEEPER_ENV).ok().map(|v| v.trim().to_ascii_lowercase()).as_deref() {
            Some("0" | "off" | "false" | "no") => false,
            Some("1" | "on" | "true" | "yes") => true,
            _ => crate::state::HOLDERS_ON_BY_DEFAULT,
        };
        if !wanted {
            return None;
        }
        let exe = std::env::current_exe().ok()?;
        let mut config = Self::new(std::fs::canonicalize(&exe).unwrap_or(exe));
        if let Some(secs) = std::env::var(ORPHAN_ENV).ok().and_then(|v| v.trim().parse::<f64>().ok()).filter(|s| *s > 0.0) {
            config.orphan_timeout = Duration::from_secs_f64(secs);
        }
        Some(config)
    }
}

/// server → keeper: start this app-server.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartSpec {
    pub min_version: u32,
    pub max_version: u32,
    pub provider: String,
    #[serde(default)]
    pub home: Option<String>,
    /// The server's proxy port for it (part of the record's name).
    pub proxy_port: u16,
    pub program: String,
    pub args: Vec<String>,
    /// Variables set on top of the keeper's environment (which is the server's).
    #[serde(default)]
    pub env: Vec<(String, String)>,
    /// Variables removed from it.
    #[serde(default)]
    pub env_remove: Vec<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    /// Where the app-server's stdout and stderr go (appended).
    pub log: String,
    /// The app-server's capability-token file (`--ws-token-file`).
    pub token_file: String,
    /// Where the keeper writes its record.
    pub record: String,
    pub start_timeout_ms: u64,
    pub orphan_timeout_ms: u64,
}

/// keeper → server, and the record's content (`<stem>-<port>.keeper.json`, 0600).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeeperWelcome {
    pub version: u32,
    pub keeper_pid: i32,
    pub app_server_pid: i32,
    /// The OS process start time distinguishes a surviving app-server from a
    /// recycled PID. Absent in records written by standalone keepers.
    #[serde(default)]
    pub process_start_us: Option<u64>,
    #[serde(default)]
    pub host_fingerprint: Option<String>,
    /// Its host runs no terminals. False in records of builds that put both in one host
    /// (`upgrade.rs` moves those).
    #[serde(default)]
    pub own_host: bool,
    /// Where the app-server listens (`ws://127.0.0.1:PORT`).
    pub url: String,
    pub started_at_ms: i64,
    pub provider: String,
    #[serde(default)]
    pub home: Option<String>,
    pub proxy_port: u16,
    pub token_file: String,
    pub log: String,
    #[serde(default)]
    pub keeper_socket: String,
    #[serde(default)]
    pub keeper_version: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartFailed {
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExitInfo {
    #[serde(default)]
    pub code: Option<i32>,
    #[serde(default)]
    pub signal: Option<i32>,
}

/// A keeper's files for an endpoint: `<dir>/<stem>-<port>.keeper.{json,sock}` and the
/// app-server's `<dir>/<stem>-<port>.log`.
#[derive(Debug, Clone)]
pub struct KeeperPaths {
    pub record: PathBuf,
    pub socket: PathBuf,
    pub log: PathBuf,
}

impl KeeperPaths {
    pub fn new(dir: &Path, stem: &str, port: u16) -> Self {
        Self {
            record: dir.join(format!("{stem}-{port}.keeper.json")),
            socket: dir.join(format!("{stem}-{port}.keeper.sock")),
            log: dir.join(format!("{stem}-{port}.log")),
        }
    }
}

// MARK: - The server's end

/// A keeper this server has spoken to.
pub struct KeeperLink {
    pub welcome: KeeperWelcome,
    pub stream: UnixStream,
}

/// Starts a keeper and its app-server; returns once the app-server listens (blocking).
pub fn spawn(exe: &Path, paths: &KeeperPaths, spec: &StartSpec) -> io::Result<KeeperLink> {
    let runtime = paths.socket.parent().and_then(Path::parent).ok_or_else(|| io::Error::other("no runtime directory"))?;
    let channel = fugue_pty::holder::connect_keeper(runtime, exe)?;
    framing::write_all(channel.as_raw_fd(), &Message::json(kind::START, spec).encode())?;
    let timeout = Duration::from_millis(spec.start_timeout_ms) + Duration::from_secs(10);
    // A rejected launch must never kill a host that owns other workers.
    handshake(channel, timeout)
}

fn process_start_us(pid: i32) -> Option<u64> {
    if pid <= 1 { return None; }
    fugue_pty::process_cwd_and_start_time(pid, 0).1.map(|s| (s * 1_000_000.0) as u64)
}

#[derive(Serialize, Deserialize)]
struct RecoverSpec {
    record: PathBuf,
    pid: i32,
    start_us: u64,
    orphan_timeout_ms: u64,
}

/// The app-server can outlive even a killed host. Reclaim it without replacing
/// its socket, token or in-flight turn. A normal Stop or Detach never comes here.
pub fn recover(config: &KeeperConfig, paths: &KeeperPaths, welcome: &KeeperWelcome) -> io::Result<KeeperLink> {
    let start_us = welcome.process_start_us.ok_or_else(|| io::Error::other("no app-server process identity"))?;
    let pid = welcome.app_server_pid;
    if process_start_us(pid) != Some(start_us) {
        return Err(io::Error::other("app-server already exited"));
    }
    if let Ok(link) = attach(&paths.socket, Duration::from_secs(2)) {
        return Ok(link);
    }
    let runtime = paths.socket.parent().and_then(Path::parent).ok_or_else(|| io::Error::other("no runtime directory"))?;
    let channel = fugue_pty::holder::connect_keeper(runtime, &config.exe)?;
    let spec = RecoverSpec {
        record: paths.record.clone(), pid, start_us,
        orphan_timeout_ms: config.orphan_timeout.as_millis().min(u64::MAX as u128) as u64,
    };
    framing::write_all(channel.as_raw_fd(), &Message::json(kind::RECOVER, &spec).encode())?;
    handshake(channel, Duration::from_secs(5))
}

/// Runs one provider on its own channel. Only the dedicated legacy process
/// installs process-wide signal handlers and closes inherited descriptors.
pub fn run_shared(channel: UnixStream, holders: &Path) -> io::Result<()> {
    let runtime = holders.parent().ok_or_else(|| io::Error::other("no host runtime"))?;
    Keeper::start(channel, Destination::Shared(runtime.join("app-server")))?.run();
    Ok(())
}

enum Destination {
    Dedicated(PathBuf),
    Shared(PathBuf),
}

/// Connects to a running keeper (an earlier server's) and says `Hello` (blocking).
pub fn attach(socket: &Path, timeout: Duration) -> io::Result<KeeperLink> {
    let stream = UnixStream::connect(socket)?;
    framing::no_sigpipe(stream.as_raw_fd());
    let hello = framing::Hello::current(crate::state::SERVER_VERSION);
    let hello = framing::Hello { min_version: MIN_VERSION, max_version: VERSION, ..hello };
    framing::write_all(stream.as_raw_fd(), &Message::json(kind::HELLO, &hello).encode())?;
    handshake(stream, timeout)
}

fn handshake(stream: UnixStream, timeout: Duration) -> io::Result<KeeperLink> {
    framing::set_read_timeout(&stream, Some(timeout));
    let mut pending = Vec::new();
    let mut fds = Vec::new();
    let message = framing::read_message(stream.as_raw_fd(), &mut pending, &mut fds)?
        .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "the keeper closed before it answered"))?;
    framing::set_read_timeout(&stream, None);
    match message.kind {
        kind::WELCOME => {
            let welcome: KeeperWelcome = message.parse_json()?;
            if !(MIN_VERSION..=VERSION).contains(&welcome.version) {
                return Err(io::Error::other(format!("the keeper chose version {}", welcome.version)));
            }
            Ok(KeeperLink { welcome, stream })
        }
        kind::START_FAILED => Err(io::Error::other(message.parse_json::<StartFailed>().map(|f| f.error).unwrap_or_default())),
        kind::REFUSE => Err(io::Error::other("the keeper speaks no version this server does")),
        other => Err(io::Error::other(format!("unexpected keeper message kind {other}"))),
    }
}

/// Sends `Stop` or `Detach` (blocking; a few bytes).
pub fn tell(stream: &UnixStream, keep_running: bool) -> io::Result<()> {
    let kind = if keep_running { kind::DETACH } else { kind::STOP };
    framing::write_all(stream.as_raw_fd(), &Message::empty(kind).encode())
}

/// Reads the keeper's messages until the app-server's exit (`Some(code)`) or the end of the
/// connection (`None`).
pub async fn wait_exit(stream: tokio::net::UnixStream) -> Option<Option<i32>> {
    use tokio::io::AsyncReadExt;
    let mut stream = stream;
    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    loop {
        while let Ok(Some(message)) = framing::take_message(&mut buf) {
            if message.kind == kind::EXIT {
                return Some(message.parse_json::<ExitInfo>().ok().and_then(|e| e.code));
            }
        }
        match stream.read(&mut chunk).await {
            Ok(0) | Err(_) => return None,
            Ok(n) => buf.extend_from_slice(&chunk[..n]),
        }
    }
}

/// A record left by a keeper, when it parses.
pub fn read_record(path: &Path) -> Option<KeeperWelcome> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

/// The last `n` lines of the app-server's log (`app_server.status`).
pub fn log_tail(path: &Path, n: usize) -> Vec<String> {
    let Ok(mut file) = std::fs::File::open(path) else { return Vec::new() };
    use std::io::{Seek, SeekFrom};
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = file.seek(SeekFrom::Start(len.saturating_sub(16 * 1024)));
    let mut text = String::new();
    let _ = file.read_to_string(&mut text);
    let lines: Vec<String> = text.lines().map(String::from).collect();
    lines[lines.len().saturating_sub(n)..].to_vec()
}

// MARK: - The keeper process

static SIGNAL_FD: AtomicI32 = AtomicI32::new(-1);

extern "C" fn on_signal(_: libc::c_int) {
    let fd = SIGNAL_FD.load(Ordering::Relaxed);
    if fd >= 0 {
        unsafe { libc::write(fd, b"s".as_ptr().cast(), 1) };
    }
}

fn log(line: &str) {
    let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0);
    eprintln!("{}.{:03} app-server-keeper[{}]: {line}", ms / 1000, ms % 1000, std::process::id());
}

fn now_ms() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0)
}

/// Runs a keeper; `args` follow the subcommand. Returns the process's exit code.
pub fn main(args: &[String]) -> i32 {
    let mut socket = None;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        if arg == "--socket" {
            socket = it.next().map(PathBuf::from);
        }
    }
    let Some(socket) = socket else {
        eprintln!("fugue app-server-keeper: --socket is required");
        return 2;
    };
    unsafe {
        if libc::getsid(0) != libc::getpid() {
            libc::setsid();
        }
    }
    if let Ok(entries) = std::fs::read_dir("/dev/fd") {
        let fds: Vec<RawFd> = entries.filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok()).filter(|fd| *fd > 3).collect();
        for fd in fds {
            unsafe { libc::close(fd) };
        }
    }
    let _ = std::env::set_current_dir("/");
    set_cloexec(3);
    // SAFETY: descriptor 3 is the socket pair the server gave this process.
    let channel = unsafe { UnixStream::from_raw_fd(3) };
    match Keeper::start(channel, Destination::Dedicated(socket)) {
        Ok(keeper) => keeper.run(),
        Err(err) => {
            log(&format!("could not start: {err}"));
            1
        }
    }
}

fn set_cloexec(fd: RawFd) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}

fn pipe() -> io::Result<(std::fs::File, std::fs::File)> {
    let mut fds = [0; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    set_cloexec(fds[0]);
    set_cloexec(fds[1]);
    Ok(unsafe { (std::fs::File::from_raw_fd(fds[0]), std::fs::File::from_raw_fd(fds[1])) })
}

struct Conn {
    stream: UnixStream,
    inbuf: Vec<u8>,
}

impl Conn {
    /// Reads what is there (the socket was polled readable). Err at the end of the stream.
    fn read_in(&mut self) -> io::Result<()> {
        let mut chunk = [0u8; 4096];
        match (&self.stream).read(&mut chunk) {
            Ok(0) => Err(io::Error::new(io::ErrorKind::UnexpectedEof, "closed")),
            Ok(n) => {
                self.inbuf.extend_from_slice(&chunk[..n]);
                Ok(())
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted || e.kind() == io::ErrorKind::WouldBlock => Ok(()),
            Err(e) => Err(e),
        }
    }

    fn send(&self, message: &Message) -> io::Result<()> {
        framing::write_all(self.stream.as_raw_fd(), &message.encode())
    }
}

struct Keeper {
    record: PathBuf,
    welcome: KeeperWelcome,
    socket: PathBuf,
    listener: UnixListener,
    exit_rx: ExitWatch,
    signal_rx: Option<std::fs::File>,
    active: Option<Conn>,
    pending: Vec<Conn>,
    orphan_since: Option<Instant>,
    orphan_timeout: Duration,
    log_checked: Instant,
}

impl Keeper {
    fn start(channel: UnixStream, destination: Destination) -> io::Result<Self> {
        framing::no_sigpipe(channel.as_raw_fd());
        framing::set_read_timeout(&channel, Some(SPEC_TIMEOUT));
        let mut pending = Vec::new();
        let mut fds = Vec::new();
        let message = framing::read_message(channel.as_raw_fd(), &mut pending, &mut fds)?
            .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "no start spec"))?;
        framing::set_read_timeout(&channel, None);
        let fail = |error: String| {
            let _ = framing::write_all(channel.as_raw_fd(), &Message::json(kind::START_FAILED, &StartFailed { error: error.clone() }).encode());
            io::Error::other(error)
        };
        if message.kind == kind::RECOVER {
            if let Destination::Shared(dir) = &destination {
                return Self::recover(channel, dir, message.parse_json()?);
            }
        }
        if message.kind != kind::START {
            return Err(fail(format!("expected a start spec, got kind {}", message.kind)));
        }
        let spec: StartSpec = message.parse_json()?;
        let Some(version) = framing::negotiate(spec.min_version, spec.max_version, MIN_VERSION, VERSION) else {
            return Err(fail("no keeper protocol version in common".into()));
        };

        let (socket, signal_rx) = match destination {
            Destination::Dedicated(socket) => {
                let (rx, tx) = pipe()?;
                SIGNAL_FD.store(tx.as_raw_fd(), Ordering::Relaxed);
                std::mem::forget(tx);
                for signal in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
                    unsafe { libc::signal(signal, on_signal as *const () as libc::sighandler_t) };
                }
                (socket, Some(rx))
            }
            Destination::Shared(dir) => {
                let record = Path::new(&spec.record);
                if record.parent() != Some(&dir) || Path::new(&spec.log).parent() != Some(&dir)
                    || Path::new(&spec.token_file).parent() != Some(&dir)
                    || !spec.record.ends_with(".keeper.json")
                {
                    return Err(fail("unexpected keeper path".into()));
                }
                (record.with_extension("sock"), None)
            }
        };
        let _ = std::fs::remove_file(&socket);
        let listener = UnixListener::bind(&socket).map_err(|e| fail(format!("bind {}: {e}", socket.display())))?;
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600));
        }

        let log_file = {
            let mut options = std::fs::OpenOptions::new();
            options.create(true).append(true);
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
            options.open(&spec.log).map_err(|e| fail(format!("log {}: {e}", spec.log)))?
        };
        if log_file.metadata().is_ok_and(|m| m.len() > LOG_MAX) {
            let _ = log_file.set_len(0);
        }
        let offset = log_file.metadata().map(|m| m.len()).unwrap_or(0);
        let mut cmd = std::process::Command::new(&spec.program);
        cmd.args(&spec.args);
        for key in &spec.env_remove {
            cmd.env_remove(key);
        }
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        if let Some(cwd) = spec.cwd.as_ref().filter(|c| Path::new(c).is_dir()) {
            cmd.current_dir(cwd);
        }
        cmd.stdin(std::process::Stdio::null())
            .stdout(log_file.try_clone().map_err(|e| fail(e.to_string()))?)
            .stderr(log_file);
        let child = cmd.spawn().map_err(|e| fail(format!("could not start {}: {e}", spec.program)))?;
        let app_pid = child.id() as i32;

        let mut exit_rx = ExitWatch::new(app_pid, false).map_err(|err| {
            let mut child = child;
            let _ = child.kill();
            let _ = child.wait();
            fail(err.to_string())
        })?;

        // Where it listens: the line it writes once it does.
        let deadline = Instant::now() + Duration::from_millis(spec.start_timeout_ms);
        let url = loop {
            if let Some(url) = listening_since(Path::new(&spec.log), offset) {
                break url;
            }
            let mut p = libc::pollfd { fd: exit_rx.fd(), events: libc::POLLIN, revents: 0 };
            if unsafe { libc::poll(&mut p, 1, 50) } > 0 {
                let _ = exit_rx.status();
                return Err(fail(format!("{} app-server exited before it listened: {}", spec.provider, log_tail(Path::new(&spec.log), 10).join("\n"))));
            }
            if Instant::now() >= deadline {
                unsafe { libc::kill(app_pid, libc::SIGKILL) };
                return Err(fail(format!("{} app-server did not start: {}", spec.provider, log_tail(Path::new(&spec.log), 10).join("\n"))));
            }
        };
        let welcome = KeeperWelcome {
            version,
            keeper_pid: std::process::id() as i32,
            app_server_pid: app_pid,
            process_start_us: process_start_us(app_pid),
            host_fingerprint: signal_rx.is_none().then(|| fugue_pty::holder::FINGERPRINT.to_owned()),
            own_host: signal_rx.is_none(),
            url,
            started_at_ms: now_ms(),
            provider: spec.provider.clone(),
            home: spec.home.clone(),
            proxy_port: spec.proxy_port,
            token_file: spec.token_file.clone(),
            log: spec.log.clone(),
            keeper_socket: socket.to_string_lossy().into_owned(),
            keeper_version: env!("CARGO_PKG_VERSION").to_string(),
        };
        let record = serde_json::to_vec_pretty(&welcome).unwrap_or_default();
        if let Err(err) = fugue_feishu::private_file::write_private_file(Path::new(&spec.record), &record) {
            // No reconnectable record exists. The shared host keeps running
            // for other workers, so this startup failure must reap its child.
            unsafe { libc::kill(app_pid, libc::SIGKILL) };
            let _ = std::fs::remove_file(&socket);
            return Err(fail(err.to_string()));
        }
        let conn = Conn { stream: channel, inbuf: Vec::new() };
        // If the server vanished during startup, keep serving the saved
        // record until a replacement attaches or the orphan timeout expires.
        let active = conn.send(&Message::json(kind::WELCOME, &welcome)).ok().map(|_| conn);
        log(&format!("started {} app-server pid {app_pid} at {}", spec.provider, welcome.url));
        Ok(Self {
            orphan_timeout: Duration::from_millis(spec.orphan_timeout_ms.max(1)),
            record: PathBuf::from(spec.record),
            welcome,
            socket,
            listener,
            exit_rx,
            signal_rx,
            active,
            pending: Vec::new(),
            orphan_since: None,
            log_checked: Instant::now(),
        })
    }

    fn recover(channel: UnixStream, dir: &Path, spec: RecoverSpec) -> io::Result<Self> {
        if spec.record.parent() != Some(dir) || !spec.record.to_string_lossy().ends_with(".keeper.json") {
            return Err(io::Error::other("unexpected recovery path"));
        }
        let mut welcome = read_record(&spec.record).ok_or_else(|| io::Error::other("missing keeper record"))?;
        let socket = spec.record.with_extension("sock");
        if welcome.app_server_pid != spec.pid || welcome.process_start_us != Some(spec.start_us)
            || process_start_us(spec.pid) != Some(spec.start_us) || socket != Path::new(&welcome.keeper_socket)
            || Path::new(&welcome.log).parent() != Some(dir) || UnixStream::connect(&socket).is_ok()
        {
            return Err(io::Error::other("app-server identity changed"));
        }
        let exit_rx = ExitWatch::new(spec.pid, true)?;
        let _ = std::fs::remove_file(&socket);
        let listener = UnixListener::bind(&socket)?;
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))?;
        welcome.keeper_pid = std::process::id() as i32;
        welcome.host_fingerprint = Some(fugue_pty::holder::FINGERPRINT.to_owned());
        welcome.own_host = true;
        let record = serde_json::to_vec_pretty(&welcome)?;
        fugue_feishu::private_file::write_private_file(&spec.record, &record).map_err(io::Error::other)?;
        let conn = Conn { stream: channel, inbuf: Vec::new() };
        // If the server vanished during startup, keep serving the saved
        // record until a replacement attaches or the orphan timeout expires.
        let active = conn.send(&Message::json(kind::WELCOME, &welcome)).ok().map(|_| conn);
        Ok(Self {
            record: spec.record, welcome, socket, listener, exit_rx, signal_rx: None,
            active, pending: Vec::new(), orphan_since: None,
            orphan_timeout: Duration::from_millis(spec.orphan_timeout_ms.max(1)), log_checked: Instant::now(),
        })
    }

    /// Empties the app-server's log when it has grown past [`LOG_MAX`].
    fn cap_log(&mut self) {
        if self.log_checked.elapsed() < LOG_CHECK {
            return;
        }
        self.log_checked = Instant::now();
        if std::fs::metadata(&self.welcome.log).is_ok_and(|m| m.len() > LOG_MAX) {
            if let Ok(file) = std::fs::OpenOptions::new().write(true).open(&self.welcome.log) {
                let _ = file.set_len(0);
                log("emptied the app-server's log");
            }
        }
    }

    fn run(mut self) -> i32 {
        loop {
            if self.active.is_none() && self.orphan_since.is_none() {
                self.orphan_since = Some(Instant::now());
            }
            if let Some(since) = self.orphan_since {
                if since.elapsed() >= self.orphan_timeout {
                    log("no server came back; ending the app-server");
                    self.stop_app_server();
                    return self.finish();
                }
            }
            let mut fds = vec![
                libc::pollfd { fd: self.exit_rx.fd(), events: libc::POLLIN, revents: 0 },
                libc::pollfd { fd: self.signal_rx.as_ref().map_or(-1, AsRawFd::as_raw_fd), events: libc::POLLIN, revents: 0 },
                libc::pollfd { fd: self.listener.as_raw_fd(), events: libc::POLLIN, revents: 0 },
            ];
            let active_at = self.active.as_ref().map(|c| {
                fds.push(libc::pollfd { fd: c.stream.as_raw_fd(), events: libc::POLLIN, revents: 0 });
                fds.len() - 1
            });
            let pending_from = fds.len();
            for c in &self.pending {
                fds.push(libc::pollfd { fd: c.stream.as_raw_fd(), events: libc::POLLIN, revents: 0 });
            }
            self.cap_log();
            let orphan = self
                .orphan_since
                .map(|since| (since + self.orphan_timeout).saturating_duration_since(Instant::now()).as_millis().min(i32::MAX as u128 - 1) as i32 + 1);
            let timeout = orphan.map_or(LOG_CHECK.as_millis() as i32, |t| t.min(LOG_CHECK.as_millis() as i32));
            if unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, timeout) } < 0 {
                if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                    std::thread::sleep(Duration::from_millis(50));
                }
                continue;
            }
            if fds[0].revents != 0 {
                let code = self.read_exit();
                log(&format!("the app-server exited: {code:?}"));
                if let Some(conn) = &self.active {
                    let _ = conn.send(&Message::json(kind::EXIT, &code));
                }
                return self.finish();
            }
            if fds[1].revents != 0 {
                log("signalled; ending the app-server");
                self.stop_app_server();
                return self.finish();
            }
            let pending_ready: Vec<bool> = (0..self.pending.len()).map(|i| fds[pending_from + i].revents != 0).collect();
            if fds[2].revents != 0 {
                if let Ok((stream, _)) = self.listener.accept() {
                    framing::no_sigpipe(stream.as_raw_fd());
                    if self.pending.len() < 8 {
                        self.pending.push(Conn { stream, inbuf: Vec::new() });
                    }
                }
            }
            if let Some(at) = active_at {
                if fds[at].revents != 0 {
                    match self.read_active() {
                        Some(true) => {
                            log("stopped by its server");
                            self.stop_app_server();
                            return self.finish();
                        }
                        Some(false) => {}
                        None => {
                            self.active = None;
                        }
                    }
                }
            }
            let mut keep = Vec::new();
            let pending = std::mem::take(&mut self.pending);
            let polled = pending_ready.len();
            for (i, mut conn) in pending.into_iter().enumerate() {
                if i >= polled || !pending_ready[i] {
                    keep.push(conn);
                    continue;
                }
                if conn.read_in().is_err() {
                    continue;
                }
                match framing::take_message(&mut conn.inbuf) {
                    Ok(Some(m)) if m.kind == kind::HELLO => {
                        let Ok(hello) = m.parse_json::<framing::Hello>() else { continue };
                        match framing::negotiate(hello.min_version, hello.max_version, MIN_VERSION, VERSION) {
                            Some(version) => {
                                let welcome = KeeperWelcome { version, ..self.welcome.clone() };
                                if conn.send(&Message::json(kind::WELCOME, &welcome)).is_ok() {
                                    log(&format!("adopted by server {}", hello.server_pid));
                                    self.active = Some(conn);
                                    self.orphan_since = None;
                                }
                            }
                            None => {
                                let _ = conn.send(&Message::empty(kind::REFUSE));
                            }
                        }
                    }
                    Ok(None) => keep.push(conn),
                    _ => {}
                }
            }
            self.pending = keep;
        }
    }

    /// The active server's messages: Some(true) for `Stop`, Some(false) to carry on, None when it
    /// let go (`Detach`, or its connection ended).
    fn read_active(&mut self) -> Option<bool> {
        let conn = self.active.as_mut()?;
        if conn.read_in().is_err() {
            log("its server went away");
            return None;
        }
        while let Ok(Some(m)) = framing::take_message(&mut conn.inbuf) {
            match m.kind {
                kind::STOP => return Some(true),
                kind::DETACH => {
                    log("its server detached");
                    return None;
                }
                _ => {}
            }
        }
        Some(false)
    }

    fn read_exit(&mut self) -> ExitInfo {
        let status = self.exit_rx.status().unwrap_or(framing::UNKNOWN_STATUS);
        if status == framing::UNKNOWN_STATUS { return ExitInfo { code: None, signal: None }; }
        if libc::WIFEXITED(status) {
            ExitInfo { code: Some(libc::WEXITSTATUS(status)), signal: None }
        } else if libc::WIFSIGNALED(status) {
            ExitInfo { code: None, signal: Some(libc::WTERMSIG(status)) }
        } else {
            ExitInfo { code: None, signal: None }
        }
    }

    /// SIGTERM, then SIGKILL after [`STOP_GRACE`], and the reap.
    fn stop_app_server(&mut self) {
        let pid = self.welcome.app_server_pid;
        if self.welcome.process_start_us.is_some_and(|at| process_start_us(pid) != Some(at)) {
            return;
        }
        unsafe { libc::kill(pid, libc::SIGTERM) };
        let mut p = libc::pollfd { fd: self.exit_rx.fd(), events: libc::POLLIN, revents: 0 };
        if unsafe { libc::poll(&mut p, 1, STOP_GRACE.as_millis() as i32) } <= 0 {
            unsafe { libc::kill(pid, libc::SIGKILL) };
            unsafe { libc::poll(&mut p, 1, 2000) };
        }
        if p.revents != 0 { let _ = self.exit_rx.status(); }
    }

    fn finish(self) -> i32 {
        let _ = std::fs::remove_file(&self.record);
        let _ = std::fs::remove_file(&self.socket);
        log("exiting");
        0
    }
}

/// `listening on: ws://…` in the log after `offset`. Only from a finished line: the app-server
/// writes it in pieces, and half of it is another address (`ws://127.0`).
fn listening_since(log: &Path, offset: u64) -> Option<String> {
    use std::io::{Seek, SeekFrom};
    let mut file = std::fs::File::open(log).ok()?;
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut text = String::new();
    file.read_to_string(&mut text).ok()?;
    text.split_inclusive('\n').filter(|l| l.ends_with('\n')).find_map(super::supervisor::listening_url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_keepers_files_are_named_after_the_endpoint_and_its_port() {
        let paths = KeeperPaths::new(Path::new("/tmp/fugue-501/app-server"), "codex", 61234);
        assert_eq!(paths.record, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.keeper.json"));
        assert_eq!(paths.socket, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.keeper.sock"));
        assert_eq!(paths.log, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.log"));
    }

    #[test]
    fn the_url_is_read_from_the_log_after_the_app_servers_start_and_the_tail_is_kept() {
        let dir = std::env::temp_dir().join(format!("fg-keeper-unit-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("codex-1.log");
        std::fs::write(&log, "old run\n  listening on: ws://127.0.0.1:1111\n").unwrap();
        let offset = std::fs::metadata(&log).unwrap().len();
        assert_eq!(listening_since(&log, offset), None, "an earlier run's line does not count");
        use std::io::Write;
        std::fs::OpenOptions::new().append(true).open(&log).unwrap().write_all(b"  listening on: ws://127.0").unwrap();
        assert_eq!(listening_since(&log, offset), None, "not while the line is being written");
        std::fs::write(&log, "old run\n  listening on: ws://127.0.0.1:1111\n").unwrap();
        std::fs::OpenOptions::new().append(true).open(&log).unwrap().write_all(b"starting\n  listening on: ws://127.0.0.1:2222\n").unwrap();
        assert_eq!(listening_since(&log, offset).as_deref(), Some("ws://127.0.0.1:2222"));
        assert_eq!(log_tail(&log, 2), vec!["starting".to_string(), "  listening on: ws://127.0.0.1:2222".to_string()]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_record_round_trips_and_tolerates_fields_it_does_not_know() {
        let record: KeeperWelcome = serde_json::from_value(serde_json::json!({
            "version": 1, "keeper_pid": 5, "app_server_pid": 6, "url": "ws://127.0.0.1:9", "started_at_ms": 1,
            "provider": "codex", "proxy_port": 61234, "token_file": "/t", "log": "/l", "from_the_future": true,
        }))
        .unwrap();
        assert_eq!((record.keeper_pid, record.app_server_pid, record.home.clone()), (5, 6, None));
        let back: KeeperWelcome = serde_json::from_slice(&serde_json::to_vec(&record).unwrap()).unwrap();
        assert_eq!(back.url, "ws://127.0.0.1:9");
    }
}
