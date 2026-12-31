//! One hosted app-server: its proxy listener (bound at once, on the port it had last time when
//! that port is free, so terminals that kept the endpoint in their environment still reach it)
//! and the `<cli> app-server` process behind it, started on first use and restarted whenever it
//! exits until the server stops.

use super::{AppServerHub, EndpointKey, Provider};
use crate::agent_launch::locate::{self, LocateEnv};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::VecDeque;
#[cfg(any(unix, windows))]
use std::path::Path;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::{Arc, Weak};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::oneshot;
use tracing::{info, warn};

/// How long an app-server may take to say where it listens.
pub const START_TIMEOUT: Duration = Duration::from_secs(30);
/// Restart delays after a crash: doubling from the first, at most the last.
const RESTART_MIN: Duration = Duration::from_secs(1);
const RESTART_MAX: Duration = Duration::from_secs(30);
/// An app-server that ran this long before exiting restarts after the shortest delay again.
const STABLE_UPTIME: Duration = Duration::from_secs(60);
/// Codex's variable naming the client it presents itself as to OpenAI.
pub const ORIGINATOR_ENV: &str = "CODEX_INTERNAL_ORIGINATOR_OVERRIDE";
/// Extra `app-server` arguments, a JSON array of strings in the server's environment (e.g.
/// `["-c", "projects={\"/x\"={trust_level=\"trusted\"}}"]`, `["--enable", "feature"]`).
pub const EXTRA_ARGS_ENV: &str = "FUGUE_APP_SERVER_ARGS_JSON";

fn extra_args() -> Vec<String> {
    std::env::var(EXTRA_ARGS_ENV)
        .ok()
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .unwrap_or_default()
}

/// Stderr lines kept for `app_server.status`.
const STDERR_LINES: usize = 20;

/// What to run as the app-server (tests run a fake one).
#[derive(Debug, Clone)]
pub struct Launch {
    pub program: PathBuf,
    /// Arguments before `app-server --listen …`.
    pub prefix_args: Vec<String>,
    pub env: Vec<(String, String)>,
}

/// The running app-server.
struct Upstream {
    url: String,
    token: String,
    pid: Option<u32>,
    /// The watchdog's: end it (an app-server under a keeper is told through `Endpoint::control`).
    kill: Option<oneshot::Sender<()>>,
}

/// Tests (the server binary started by a test): what to run as the app-server, a `Launch` as
/// JSON (`{"program", "prefix_args", "env": [[k, v]…]}`), never the provider's CLI.
pub const TEST_LAUNCH_ENV: &str = "FUGUE_TEST_APP_SERVER_LAUNCH";

pub struct Endpoint {
    hub: Weak<AppServerHub>,
    pub key: EndpointKey,
    port: u16,
    upstream: tokio::sync::Mutex<Option<Upstream>>,
    /// The URL and token of the running app-server, for the synchronous status.
    current: Mutex<Option<(String, Option<u32>)>>,
    pub(crate) connections: AtomicUsize,
    restarts: AtomicU32,
    crash_streak: AtomicU32,
    stderr: Mutex<VecDeque<String>>,
    last_error: Mutex<Option<String>>,
    stopped: std::sync::atomic::AtomicBool,
    /// The proxy's accept loop: ended with `stop`, which frees the port at once (for a next
    /// server in this process, or one started while this process is still going).
    accept_task: Mutex<Option<tokio::task::AbortHandle>>,
    /// The keeper of the running app-server (`keeper.rs`): where `stop` says `Stop` or `Detach`,
    /// its pid, and the app-server's log.
    #[cfg(any(unix, windows))]
    control: Mutex<KeeperControl>,
    #[cfg(any(unix, windows))]
    kept: Mutex<Option<(i32, PathBuf)>>,
}

// A stop can race a slow launch or a recovery after the host crashed.
// Remember whether a late worker should detach or actually end its child.
#[cfg(any(unix, windows))]
#[derive(Default)]
struct KeeperControl {
    #[cfg(unix)]
    stream: Option<std::os::unix::net::UnixStream>,
    #[cfg(windows)]
    stream: Option<super::keeper::Control>,
    stop: Option<bool>,
}

fn port_file(hub: &AppServerHub, key: &EndpointKey) -> PathBuf {
    let suffix = key.home.as_ref().map(|h| {
        let s: String = h.to_string_lossy().chars().map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect();
        format!("-{}", &s[s.len().saturating_sub(40)..])
    });
    hub.dir.join(format!("{}{}.port", key.provider.id(), suffix.unwrap_or_default()))
}

/// A loopback listener on `port` (0: any). A saved port is bound with `SO_REUSEADDR` on Unix, so
/// the port a previous server listened on is free again at once: the connections it closed as it
/// stopped wait out TIME_WAIT on it, and Linux refuses a plain bind then; the CLIs in the terminals
/// it handed over, which kept `ws://127.0.0.1:<port>` in their command lines, could not reconnect.
/// (Two listeners still cannot share the port: that takes `SO_REUSEPORT`.) A new port is bound
/// plainly, as before: macOS then picks ports a plain bind elsewhere is less likely to want.
pub(crate) fn bind_loopback(port: u16) -> std::io::Result<std::net::TcpListener> {
    if port == 0 {
        return std::net::TcpListener::bind(("127.0.0.1", 0));
    }
    #[cfg(unix)]
    {
        use std::os::fd::FromRawFd;
        unsafe {
            let fd = libc::socket(libc::AF_INET, libc::SOCK_STREAM, 0);
            if fd < 0 {
                return Err(std::io::Error::last_os_error());
            }
            let listener = std::net::TcpListener::from_raw_fd(fd);
            let flags = libc::fcntl(fd, libc::F_GETFD);
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
            let one: libc::c_int = 1;
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_REUSEADDR,
                (&one as *const libc::c_int).cast(),
                std::mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
            let mut addr: libc::sockaddr_in = std::mem::zeroed();
            #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
            {
                addr.sin_len = std::mem::size_of::<libc::sockaddr_in>() as u8;
            }
            addr.sin_family = libc::AF_INET as libc::sa_family_t;
            addr.sin_port = port.to_be();
            addr.sin_addr = libc::in_addr { s_addr: u32::from(std::net::Ipv4Addr::LOCALHOST).to_be() };
            if libc::bind(fd, (&addr as *const libc::sockaddr_in).cast(), std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t) != 0
                || libc::listen(fd, 128) != 0
            {
                return Err(std::io::Error::last_os_error());
            }
            Ok(listener)
        }
    }
    #[cfg(not(unix))]
    {
        std::net::TcpListener::bind(("127.0.0.1", port))
    }
}

impl Endpoint {
    pub(crate) fn bind(hub: &Arc<AppServerHub>, key: EndpointKey, runtime: &tokio::runtime::Handle) -> anyhow::Result<Arc<Self>> {
        let saved = std::fs::read_to_string(port_file(hub, &key)).ok().and_then(|s| s.trim().parse::<u16>().ok());
        let listener = saved
            .and_then(|p| bind_loopback(p).ok())
            .map_or_else(|| bind_loopback(0), Ok)?;
        listener.set_nonblocking(true)?;
        let port = listener.local_addr()?.port();
        let _ = std::fs::write(port_file(hub, &key), port.to_string());
        let ep = Arc::new(Self {
            hub: Arc::downgrade(hub),
            key,
            port,
            upstream: tokio::sync::Mutex::new(None),
            current: Mutex::new(None),
            connections: AtomicUsize::new(0),
            restarts: AtomicU32::new(0),
            crash_streak: AtomicU32::new(0),
            stderr: Mutex::new(VecDeque::new()),
            last_error: Mutex::new(None),
            stopped: std::sync::atomic::AtomicBool::new(false),
            accept_task: Mutex::new(None),
            #[cfg(any(unix, windows))]
            control: Mutex::new(KeeperControl::default()),
            #[cfg(any(unix, windows))]
            kept: Mutex::new(None),
        });
        let accept_ep = Arc::clone(&ep);
        let accept = runtime.spawn(async move {
            let _guard = ();
            let listener = match tokio::net::TcpListener::from_std(listener) {
                Ok(l) => l,
                Err(err) => {
                    warn!(error = %err, "app-server proxy listener failed");
                    return;
                }
            };
            info!(provider = accept_ep.key.provider.id(), port = accept_ep.port, "app-server proxy listening");
            loop {
                let Ok((stream, _)) = listener.accept().await else { continue };
                if accept_ep.stopped.load(Ordering::Acquire) {
                    break;
                }
                let ep = Arc::clone(&accept_ep);
                tokio::spawn(async move { super::proxy::serve(ep, stream).await });
            }
        });
        *ep.accept_task.lock() = Some(accept.abort_handle());
        // An app-server an earlier server left running under a keeper, for this endpoint.
        #[cfg(any(unix, windows))]
        if hub.keeper_config().is_some() {
            ep.adopt(runtime);
        }
        Ok(ep)
    }

    /// The keeper's files for this endpoint.
    #[cfg(any(unix, windows))]
    fn keeper_paths(&self, hub: &AppServerHub) -> super::keeper::KeeperPaths {
        let port_file = port_file(hub, &self.key);
        let stem = port_file.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| self.key.provider.id().to_string());
        super::keeper::KeeperPaths::new(&hub.dir, &stem, self.port)
    }

    /// Takes over the app-server an earlier server's keeper runs for this endpoint, when its
    /// record is there and the keeper answers. Otherwise nothing: the first CLI starts a new one,
    /// as before (a record whose keeper is gone is removed).
    #[cfg(any(unix, windows))]
    fn adopt(self: &Arc<Self>, runtime: &tokio::runtime::Handle) {
        let Some(hub) = self.hub() else { return };
        let paths = self.keeper_paths(&hub);
        let Some(record) = super::keeper::read_record(&paths.record) else { return };
        let same = super::Provider::parse(&record.provider) == Some(self.key.provider)
            && record.home.as_deref().map(PathBuf::from) == self.key.home
            && record.proxy_port == self.port;
        let link = if same {
            #[cfg(unix)]
            let link = super::keeper::attach(Path::new(&record.keeper_socket), Duration::from_secs(2));
            #[cfg(windows)]
            let link = super::keeper::attach(&record, Duration::from_secs(2));
            link
        } else {
            Err(std::io::Error::other("the record is another endpoint's"))
        };
        let token = std::fs::read_to_string(&record.token_file).map(|t| t.trim().to_string());
        match (link, token) {
            (Ok(link), Ok(token)) => {
                // A keeper this process started before it relaunched in place is still its child.
                #[cfg(unix)]
                fugue_pty::holder::watch_child(link.welcome.keeper_pid);
                let started = record_uptime(link.welcome.started_at_ms);
                match self.install_kept(link, token, started, runtime) {
                    Ok(up) => {
                        info!(provider = self.key.provider.id(), url = %up.url, pid = ?up.pid, "took over the app-server an earlier server left running");
                        *self.current.lock() = Some((up.url.clone(), up.pid));
                        if let Ok(mut slot) = self.upstream.try_lock() {
                            *slot = Some(up);
                        }
                    }
                    Err(err) => warn!(error = %err, "could not take over the earlier app-server"),
                }
            }
            (Err(err), _) => {
                warn!(provider = self.key.provider.id(), error = %err, "the earlier app-server's keeper does not answer; a new one starts when needed");
                #[cfg(unix)]
                let alive = fugue_pty::holder::process_alive(record.keeper_pid);
                #[cfg(windows)]
                let alive = crate::state::windows_holder::process_alive(record.keeper_pid);
                if !alive {
                    let _ = std::fs::remove_file(&paths.record);
                    let _ = std::fs::remove_file(&paths.socket);
                }
            }
            (Ok(link), Err(err)) => {
                warn!(error = %err, "the earlier app-server's token is gone; ending it");
                let _ = super::keeper::tell(&link.stream, false);
            }
        }
    }

    /// The keeper's connection as this endpoint's upstream: `control` for `Stop`/`Detach`, and a
    /// task that waits for the app-server's exit (then restarts it, as for the watchdog's).
    #[cfg(any(unix, windows))]
    fn install_kept(
        self: &Arc<Self>,
        link: super::keeper::KeeperLink,
        token: String,
        started: std::time::Instant,
        runtime: &tokio::runtime::Handle,
    ) -> std::io::Result<Upstream> {
        let up = Upstream { url: link.welcome.url.clone(), token, pid: Some(link.welcome.app_server_pid as u32), kill: None };
        self.monitor_kept(link, started, runtime)?;
        Ok(up)
    }

    #[cfg(any(unix, windows))]
    fn monitor_kept(
        self: &Arc<Self>,
        link: super::keeper::KeeperLink,
        started: std::time::Instant,
        runtime: &tokio::runtime::Handle,
    ) -> std::io::Result<()> {
        let super::keeper::KeeperLink { welcome, stream } = link;
        {
            let mut control = self.control.lock();
            if let Some(keep_running) = control.stop {
                super::keeper::tell(&stream, keep_running)?;
                return Err(std::io::Error::other("app-server endpoint is stopping"));
            }
            control.stream = Some(stream.try_clone()?);
        }
        *self.kept.lock() = Some((welcome.keeper_pid, PathBuf::from(&welcome.log)));
        #[cfg(unix)]
        stream.set_nonblocking(true)?;
        let monitor = Arc::downgrade(self);
        runtime.spawn(async move {
            #[cfg(windows)]
            let code = super::keeper::wait_exit(stream).await;
            #[cfg(unix)]
            let code = match tokio::net::UnixStream::from_std(stream) {
                Ok(stream) => super::keeper::wait_exit(stream).await,
                Err(_) => None,
            };
            let Some(ep) = monitor.upgrade() else { return };
            ep.control.lock().stream.take();
            if code.is_none() && !ep.stopped.load(Ordering::Acquire) {
                if let Some(hub) = ep.hub() {
                    if let Some(config) = hub.keeper_config() {
                        let paths = ep.keeper_paths(&hub);
                        let recovered = tokio::task::spawn_blocking(move || super::keeper::recover(&config, &paths, &welcome)).await;
                        if let Ok(Ok(link)) = recovered {
                            if ep.monitor_kept(link, started, &tokio::runtime::Handle::current()).is_ok() {
                                return;
                            }
                        }
                    }
                }
            }
            ep.exited(code.flatten(), started.elapsed()).await;
        });
        Ok(())
    }

    pub fn provider(&self) -> Provider {
        self.key.provider
    }

    /// The data directory it runs with (None: the server's environment decides).
    pub fn home(&self) -> Option<&PathBuf> {
        self.key.home.as_ref()
    }

    pub(crate) fn hub(&self) -> Option<Arc<AppServerHub>> {
        self.hub.upgrade()
    }

    /// Where CLIs connect: the proxy.
    pub fn url(&self) -> String {
        format!("ws://127.0.0.1:{}", self.port)
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    /// The running app-server's URL and token, starting it first when none runs.
    pub(crate) async fn ensure_running(self: &Arc<Self>) -> anyhow::Result<(String, String)> {
        let mut slot = self.upstream.lock().await;
        if let Some(up) = slot.as_ref() {
            return Ok((up.url.clone(), up.token.clone()));
        }
        let up = self.start().await.inspect_err(|e| {
            *self.last_error.lock() = Some(e.to_string());
        })?;
        let pair = (up.url.clone(), up.token.clone());
        *self.current.lock() = Some((up.url.clone(), up.pid));
        *slot = Some(up);
        Ok(pair)
    }

    fn launch(&self) -> anyhow::Result<Launch> {
        let hub = self.hub().ok_or_else(|| anyhow::anyhow!("server stopping"))?;
        if let Some(l) = hub.launch_for(self.key.provider) {
            return Ok(l);
        }
        if let Ok(raw) = std::env::var(TEST_LAUNCH_ENV) {
            let v: Value = serde_json::from_str(&raw).map_err(|e| anyhow::anyhow!("{TEST_LAUNCH_ENV}: {e}"))?;
            let strings = |key: &str| -> Vec<String> {
                v[key].as_array().map(|a| a.iter().filter_map(|s| s.as_str().map(String::from)).collect()).unwrap_or_default()
            };
            let env = v["env"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|kv| Some((kv.get(0)?.as_str()?.to_string(), kv.get(1)?.as_str()?.to_string())))
                        .collect()
                })
                .unwrap_or_default();
            let program = v["program"].as_str().ok_or_else(|| anyhow::anyhow!("{TEST_LAUNCH_ENV}: no program"))?;
            return Ok(Launch { program: PathBuf::from(program), prefix_args: strings("prefix_args"), env });
        }
        // The terminals' PATH (the login shell's): the CLI a terminal would start, and what the
        // app-server's own commands find.
        let mut env = LocateEnv::current();
        let path = crate::terminal_env::cli_environment()
            .iter()
            .find(|(k, _)| k == "PATH")
            .map(|(_, v)| v.clone())
            .unwrap_or_else(|| locate::search_path_value(&env));
        env.path = Some(path.clone());
        let dirs = locate::search_dirs(&env);
        let program = self
            .key
            .provider
            .executables()
            .iter()
            .find_map(|name| locate::resolve_in(name, &dirs, &env))
            .ok_or_else(|| anyhow::anyhow!("{} is not installed on this machine", self.key.provider.id()))?;
        // The user's full login-shell environment (proxies, LANG, nvm, Homebrew…): the app-server
        // reaches OpenAI through the user's proxy and runs the thread's commands as the TUI would
        // in a terminal. The terminals' PATH replaces the login one.
        let mut vars: Vec<(String, String)> = crate::terminal_env::login_environment()
            .into_iter()
            .filter(|(k, _)| k != "PATH")
            .collect();
        vars.push(("PATH".to_string(), path));
        // A standalone Codex app-server presents itself to OpenAI as `codex_app_server`, and some
        // models are refused to that client on a ChatGPT account ("The 'gpt-…' model is not
        // supported when using Codex with a ChatGPT account"), though the same CLI runs them in
        // its own terminal UI. The CLIs attached here are that terminal UI: present it as such,
        // unless the environment already chose.
        if self.key.provider == Provider::Codex && std::env::var_os(ORIGINATOR_ENV).is_none() {
            vars.push((ORIGINATOR_ENV.to_string(), "codex_tui".to_string()));
        }
        Ok(Launch { program, prefix_args: Vec::new(), env: vars })
    }

    async fn start(self: &Arc<Self>) -> anyhow::Result<Upstream> {
        let hub = self.hub().ok_or_else(|| anyhow::anyhow!("server stopping"))?;
        let launch = self.launch()?;
        let token = uuid::Uuid::new_v4().simple().to_string() + &uuid::Uuid::new_v4().simple().to_string();
        let token_file = hub.dir.join(format!("{}-{}.token", self.key.provider.id(), self.port));
        fugue_conversations::private_file::write_private_file(&token_file, token.as_bytes())?;
        let mut args: Vec<String> = launch.prefix_args.clone();
        args.push("app-server".to_string());
        args.extend(extra_args());
        args.extend([
            "--listen".into(),
            "ws://127.0.0.1:0".into(),
            "--ws-auth".into(),
            "capability-token".into(),
            "--ws-token-file".into(),
            token_file.to_string_lossy().into_owned(),
        ]);
        // Under a keeper when there are keepers and its socket's path fits `sun_path`; else under
        // the watchdog, as before.
        #[cfg(any(unix, windows))]
        if let Some(config) = hub.keeper_config() {
            let socket = self.keeper_paths(&hub).socket;
            #[cfg(unix)]
            let fits = socket.as_os_str().len() <= fugue_pty::holder::max_socket_path_len();
            #[cfg(windows)]
            let fits = true;
            if fits {
                return self.start_kept(&hub, config, launch, args, token, &token_file).await;
            }
            warn!(socket = %socket.display(), "keeper socket path too long; the app-server ends with this server");
        }
        let mut cmd = watchdog_command(&launch.program, &args);
        for key in ["FUGUE_PANE", "FUGUE_BLOCK", "FUGUE_SESSION", super::TOKEN_ENV] {
            cmd.env_remove(key);
        }
        for (k, v) in &launch.env {
            cmd.env(k, v);
        }
        if let (Some(var), Some(home)) = (self.key.provider.home_env(), &self.key.home) {
            cmd.env(var, home);
        }
        if let Some(home) = locate::home_dir() {
            cmd.current_dir(home);
        }
        cmd.stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            // On Unix the watchdog must get a TERM (it then stops the app-server); a KILL from a
            // dropped handle would leave the app-server running.
            .kill_on_drop(cfg!(not(unix)));
        let mut child = cmd.spawn().map_err(|e| anyhow::anyhow!("could not start {}: {e}", launch.program.display()))?;
        let pid = child.id();
        let stderr = child.stderr.take().ok_or_else(|| anyhow::anyhow!("no stderr"))?;
        let (url_tx, url_rx) = oneshot::channel::<String>();
        let reader_ep = Arc::downgrade(self);
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            let mut url_tx = Some(url_tx);
            while let Ok(Some(line)) = lines.next_line().await {
                if let Some(tx) = url_tx.take() {
                    match listening_url(&line) {
                        Some(url) => {
                            let _ = tx.send(url);
                        }
                        None => url_tx = Some(tx),
                    }
                }
                if let Some(ep) = reader_ep.upgrade() {
                    let mut buf = ep.stderr.lock();
                    buf.push_back(line);
                    while buf.len() > STDERR_LINES {
                        buf.pop_front();
                    }
                }
            }
        });
        let url = match tokio::time::timeout(START_TIMEOUT, url_rx).await {
            Ok(Ok(url)) => url,
            _ => {
                terminate(&mut child).await;
                let tail = self.stderr.lock().iter().cloned().collect::<Vec<_>>().join("\n");
                anyhow::bail!("{} app-server did not start: {tail}", self.key.provider.id());
            }
        };
        info!(provider = self.key.provider.id(), %url, pid, "app-server started");
        let (kill_tx, kill_rx) = oneshot::channel::<()>();
        let monitor = Arc::downgrade(self);
        let started = std::time::Instant::now();
        tokio::spawn(async move {
            let status = tokio::select! {
                status = child.wait() => status.ok(),
                _ = kill_rx => {
                    terminate(&mut child).await;
                    return;
                }
            };
            if let Some(ep) = monitor.upgrade() {
                ep.exited(status.and_then(|s| s.code()), started.elapsed()).await;
            }
        });
        Ok(Upstream { url, token, pid, kill: Some(kill_tx) })
    }

    /// `start` under a keeper (`keeper.rs`): the app-server outlives this server on a restart that
    /// keeps the terminals, or a crash, for the next server to adopt.
    #[cfg(any(unix, windows))]
    async fn start_kept(
        self: &Arc<Self>,
        hub: &Arc<AppServerHub>,
        config: super::keeper::KeeperConfig,
        launch: Launch,
        args: Vec<String>,
        token: String,
        token_file: &Path,
    ) -> anyhow::Result<Upstream> {
        let paths = self.keeper_paths(hub);
        let mut env = launch.env.clone();
        if let (Some(var), Some(home)) = (self.key.provider.home_env(), &self.key.home) {
            env.push((var.to_string(), home.to_string_lossy().into_owned()));
        }
        // The keeper starts `program args…`: the prefix came first already.
        let program = launch.program.to_string_lossy().into_owned();
        let spec = super::keeper::StartSpec {
            min_version: super::keeper::MIN_VERSION,
            max_version: super::keeper::VERSION,
            provider: self.key.provider.id().to_string(),
            home: self.key.home.as_ref().map(|h| h.to_string_lossy().into_owned()),
            proxy_port: self.port,
            program,
            args,
            env,
            env_remove: ["FUGUE_PANE", "FUGUE_BLOCK", "FUGUE_SESSION", super::TOKEN_ENV].iter().map(|s| s.to_string()).collect(),
            cwd: locate::home_dir().map(|h| h.to_string_lossy().into_owned()),
            log: paths.log.to_string_lossy().into_owned(),
            token_file: token_file.to_string_lossy().into_owned(),
            record: paths.record.to_string_lossy().into_owned(),
            start_timeout_ms: START_TIMEOUT.as_millis() as u64,
            orphan_timeout_ms: config.orphan_timeout.as_millis().min(u64::MAX as u128) as u64,
        };
        let exe = config.exe.clone();
        let link = tokio::task::spawn_blocking(move || super::keeper::spawn(&exe, &paths, &spec))
            .await
            .map_err(|e| anyhow::anyhow!("{e}"))?
            .map_err(|e| anyhow::anyhow!("{} app-server did not start: {e}", self.key.provider.id()))?;
        let runtime = hub.runtime().cloned().ok_or_else(|| anyhow::anyhow!("no async runtime"))?;
        let up = self.install_kept(link, token, std::time::Instant::now(), &runtime)?;
        info!(provider = self.key.provider.id(), url = %up.url, pid = ?up.pid, "app-server started under a keeper");
        Ok(up)
    }

    /// The app-server exited on its own: forget it and start it again, like the terminals it
    /// serves it outlives its clients (after a delay that grows while it keeps crashing at once).
    /// A boxed future: it starts the app-server whose monitor calls
    /// it, a cycle an `async fn` cannot type.
    fn exited(self: Arc<Self>, code: Option<i32>, uptime: Duration) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>> {
        Box::pin(async move {
            *self.upstream.lock().await = None;
            *self.current.lock() = None;
            if self.stopped.load(Ordering::Acquire) {
                return;
            }
            self.restarts.fetch_add(1, Ordering::AcqRel);
            if uptime > STABLE_UPTIME {
                self.crash_streak.store(0, Ordering::Release);
            }
            let n = self.crash_streak.fetch_add(1, Ordering::AcqRel);
            *self.last_error.lock() = Some(format!("exited with {code:?}"));
            warn!(provider = self.key.provider.id(), ?code, restarts = n + 1, "app-server exited");
            if let Some(state) = self.hub().and_then(|h| h.state()) {
                state.emit_event("app_server.status_changed", None, None, None, json!({ "provider": self.key.provider.id(), "running": false }));
            }
            let delay = RESTART_MIN.saturating_mul(1u32 << n.min(5)).min(RESTART_MAX);
            tokio::time::sleep(delay).await;
            if !self.stopped.load(Ordering::Acquire) {
                if let Err(err) = self.ensure_running().await {
                    warn!(error = %err, "app-server restart failed");
                }
            }
        })
    }

    /// The server is stopping. An app-server under a keeper is ended (`Stop`) or kept for the
    /// next server (`keep_running`: `Detach`); one under the watchdog always ends.
    pub fn stop(&self, keep_running: bool) {
        self.stopped.store(true, Ordering::Release);
        if let Some(accept) = self.accept_task.lock().take() {
            accept.abort();
        }
        #[cfg(any(unix, windows))]
        let stream = {
            let mut control = self.control.lock();
            control.stop = Some(keep_running);
            control.stream.take()
        };
        #[cfg(any(unix, windows))]
        if let Some(control) = stream {
            if let Err(err) = super::keeper::tell(&control, keep_running) {
                warn!(provider = self.key.provider.id(), error = %err, "could not reach the app-server's keeper");
            }
            return;
        }
        let _ = keep_running;
        if let Ok(mut slot) = self.upstream.try_lock() {
            if let Some(up) = slot.as_mut() {
                if let Some(kill) = up.kill.take() {
                    let _ = kill.send(());
                }
            }
        }
    }

    pub fn status_json(&self) -> Value {
        let current = self.current.lock().clone();
        json!({
            "provider": self.key.provider.id(),
            "home": self.key.home.as_ref().map(|h| h.to_string_lossy().into_owned()),
            "url": self.url(),
            "running": current.is_some(),
            "pid": current.as_ref().and_then(|c| c.1),
            "connections": self.connections.load(Ordering::Acquire),
            "restarts": self.restarts.load(Ordering::Acquire),
            "last_error": self.last_error.lock().clone(),
            "stderr_tail": self.stderr_tail(),
            "keeper_pid": self.keeper_pid(),
        })
    }

    /// The app-server's last output lines: from its log under a keeper, else what the watchdog
    /// path kept.
    fn stderr_tail(&self) -> Vec<String> {
        #[cfg(any(unix, windows))]
        if let Some((_, log)) = self.kept.lock().as_ref() {
            return super::keeper::log_tail(log, STDERR_LINES);
        }
        self.stderr.lock().iter().cloned().collect()
    }

    /// The keeper that runs the app-server, when one does.
    pub fn keeper_pid(&self) -> Option<i32> {
        #[cfg(any(unix, windows))]
        {
            self.kept.lock().as_ref().map(|(pid, _)| *pid)
        }
        #[cfg(not(any(unix, windows)))]
        {
            None
        }
    }
}

/// Stops the app-server: TERM to the Unix watchdog (which stops the app-server), then KILL if it
/// is still there after 3 s; a plain kill on Windows.
async fn terminate(child: &mut tokio::process::Child) {
    #[cfg(unix)]
    if let Some(pid) = child.id() {
        // SAFETY: signalling a child process we own by its pid.
        unsafe {
            libc::kill(pid as i32, libc::SIGTERM);
        }
        if tokio::time::timeout(Duration::from_secs(3), child.wait()).await.is_ok() {
            return;
        }
    }
    let _ = child.kill().await;
}

/// `listening on: ws://127.0.0.1:PORT` (what the app-server prints when it listens).
pub fn listening_url(line: &str) -> Option<String> {
    let rest = line.split("listening on:").nth(1)?.trim();
    let url = rest.split_whitespace().next()?;
    url.starts_with("ws://").then(|| url.to_string())
}

/// The app-server's command. On Unix a small shell watchdog runs it and stops it when the
/// server dies however it dies (a socket server does not notice its parent going); on Windows
/// it runs directly (`.cmd`/`.bat` shims through `cmd /C`) and is killed when the server stops.
pub(super) fn watchdog_command(program: &std::path::Path, args: &[String]) -> Command {
    #[cfg(unix)]
    {
        let script = r#""$0" "$@" & child=$!
trap 'kill $child 2>/dev/null; exit 0' TERM INT HUP
while kill -0 $PPID 2>/dev/null && kill -0 $child 2>/dev/null; do sleep 1; done
kill $child 2>/dev/null
wait $child"#;
        let mut cmd = Command::new("/bin/sh");
        cmd.arg("-c").arg(script).arg(program).args(args);
        cmd
    }
    #[cfg(not(unix))]
    {
        let lower = program.to_string_lossy().to_ascii_lowercase();
        if lower.ends_with(".cmd") || lower.ends_with(".bat") {
            let mut cmd = Command::new("cmd");
            cmd.arg("/C").arg(program).args(args);
            cmd
        } else {
            let mut cmd = Command::new(program);
            cmd.args(args);
            cmd
        }
    }
}

/// When an app-server started `started_at_ms` (wall clock) began, as an `Instant` for its uptime.
#[cfg(any(unix, windows))]
fn record_uptime(started_at_ms: i64) -> std::time::Instant {
    let now_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as i64).unwrap_or(0);
    let age = Duration::from_millis(now_ms.saturating_sub(started_at_ms).max(0) as u64);
    std::time::Instant::now().checked_sub(age).unwrap_or_else(std::time::Instant::now)
}
