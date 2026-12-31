//! A dedicated shared Host for hosted Agent backends. Unlike the proxy
//! listener in Server, a running upstream can outlive a Server restart.
pub use super::keeper_types::*;
use crate::state::windows_holder::{host, receive, shared};
use anyhow::{ensure, Context, Result};
use fugue_pty::holder::{Message, FINGERPRINT};
use std::{
    fs, io,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    path::{Path, PathBuf},
    process::Stdio,
    sync::mpsc,
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::windows::named_pipe::ClientOptions,
    sync::{mpsc as queue, oneshot},
    time::{sleep, timeout},
};
use windows_sys::Win32::System::{JobObjects::*, Pipes::GetNamedPipeServerProcessId};

pub struct KeeperLink {
    pub welcome: KeeperWelcome,
    pub stream: Control,
}

pub struct Control {
    commands: queue::UnboundedSender<(u8, mpsc::Sender<io::Result<()>>)>,
    exit: Option<oneshot::Receiver<Option<i32>>>,
}

impl Control {
    pub fn try_clone(&self) -> io::Result<Self> {
        Ok(Self {
            commands: self.commands.clone(),
            exit: None,
        })
    }
}

pub fn tell(control: &Control, keep: bool) -> io::Result<()> {
    let (done, wait) = mpsc::channel();
    let cmd = if keep { kind::DETACH } else { kind::STOP };
    control
        .commands
        .send((cmd, done))
        .map_err(|_| io::ErrorKind::BrokenPipe)?;
    wait.recv_timeout(Duration::from_secs(2))
        .map_err(io::Error::other)?
}

pub async fn wait_exit(mut stream: Control) -> Option<Option<i32>> {
    stream.exit.take()?.await.ok()
}

pub fn spawn(exe: &Path, paths: &KeeperPaths, spec: &StartSpec) -> io::Result<KeeperLink> {
    let dir = paths.record.parent().ok_or(io::ErrorKind::InvalidInput)?;
    let request = Message::json(kind::START, &(std::process::id(), spec));
    let wait = Duration::from_millis(spec.start_timeout_ms) + Duration::from_secs(5);
    let pid = shared::start(dir, exe, "app-servers", request, wait).map_err(io::Error::other)?;
    let record = read_record(&paths.record)
        .filter(|r| r.keeper_pid == pid && r.proxy_port == spec.proxy_port)
        .ok_or_else(|| io::Error::other("missing or stale app-server host record"))?;
    attach(&record, Duration::from_secs(3))
}

pub fn recover(
    _: &KeeperConfig,
    _: &KeeperPaths,
    welcome: &KeeperWelcome,
) -> io::Result<KeeperLink> {
    // Broken control channel: rejoin a living worker. If Host itself died,
    // its job closed too and the normal endpoint supervisor will relaunch.
    attach(welcome, Duration::from_secs(2))
}

pub fn attach(record: &KeeperWelcome, wait: Duration) -> io::Result<KeeperLink> {
    if !record.keeper_socket.starts_with(r"\\.\pipe\fugue-keeper-") || record.keeper_pid <= 0 {
        return Err(io::ErrorKind::InvalidData.into());
    }
    let record = record.clone();
    let (ready, started) = mpsc::sync_channel(1);
    let (commands, mut requests) = queue::unbounded_channel::<(u8, mpsc::Sender<io::Result<()>>)>();
    let (exited, exit) = oneshot::channel();
    // Separate from the server runtime so the final Stop/Detach is flushed
    // even when shutdown is already winding down its executor.
    std::thread::Builder::new().name("fugue-keeper-link".into()).spawn(move || {
        let Ok(rt) = tokio::runtime::Builder::new_current_thread().enable_all().build() else { return };
        rt.block_on(async move {
            let mut buf = Vec::new();
            let handshake = timeout(wait, async {
                let mut pipe = loop {
                    match ClientOptions::new().open(&record.keeper_socket) {
                        Ok(pipe) => break pipe,
                        Err(e) if e.raw_os_error() == Some(231) => sleep(Duration::from_millis(25)).await,
                        Err(e) => return Err(e.into()),
                    }
                };
                let mut pid = 0;
                ensure!(unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid) } != 0
                    && pid == record.keeper_pid as u32, "wrong keeper");
                pipe.write_u8(VERSION as u8).await?;
                let reply = receive(&mut pipe, &mut buf).await?;
                ensure!(reply.kind == kind::WELCOME, "keeper refused handshake");
                let w: KeeperWelcome = reply.parse_json()?;
                ensure!(w.version == VERSION && w.keeper_pid == record.keeper_pid
                    && w.app_server_pid == record.app_server_pid && w.provider == record.provider
                    && w.proxy_port == record.proxy_port && w.home == record.home
                    && w.token_file == record.token_file && w.url == record.url, "keeper mismatch");
                Ok::<_,anyhow::Error>((pipe, w))
            }).await;
            let (mut pipe, welcome) = match handshake {
                Ok(Ok(pair)) => pair,
                Ok(Err(e)) => { let _ = ready.send(Err(io::Error::other(e))); return; }
                Err(_) => return,
            };
            if ready.send(Ok(welcome)).is_err() { return; }
            tokio::select! {
                command = requests.recv() => {
                    if let Some((cmd, done)) = command {
                        let result = timeout(Duration::from_secs(2), async {
                            pipe.write_u8(cmd).await?;
                            if pipe.read_u8().await? != cmd { return Err(io::ErrorKind::InvalidData.into()); }
                            Ok(())
                        }).await.unwrap_or_else(|_| Err(io::ErrorKind::TimedOut.into()));
                        let _ = done.send(result);
                    }
                }
                result = receive(&mut pipe, &mut buf) => {
                    if let Ok(m) = result {
                        if m.kind == kind::EXIT {
                            if let Ok(info) = m.parse_json::<ExitInfo>() { let _ = exited.send(info.code); }
                        }
                    }
                }
            }
        });
    })?;
    let welcome = started
        .recv_timeout(wait + Duration::from_millis(200))
        .map_err(io::Error::other)??;
    Ok(KeeperLink {
        welcome,
        stream: Control {
            commands,
            exit: Some(exit),
        },
    })
}

// A .cmd shim can start more processes. Closing this worker's job must
// terminate its entire tree without touching a sibling app-server.
fn child_job(process: std::os::windows::io::RawHandle) -> io::Result<OwnedHandle> {
    unsafe {
        let h = CreateJobObjectW(std::ptr::null(), std::ptr::null());
        if h.is_null() {
            return Err(io::Error::last_os_error());
        }
        let job = OwnedHandle::from_raw_handle(h);
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = std::mem::zeroed();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if SetInformationJobObject(
            h,
            JobObjectExtendedLimitInformation,
            (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
            std::mem::size_of_val(&limits) as u32,
        ) == 0
            || AssignProcessToJobObject(h, process) == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(job)
    }
}

pub(crate) async fn worker(
    request: Message,
    dir: PathBuf,
    peer: u32,
    ready: oneshot::Sender<()>,
) -> Result<()> {
    let (server, spec): (u32, StartSpec) = request.parse_json()?;
    ensure!(
        server == peer && (spec.min_version..=spec.max_version).contains(&VERSION),
        "invalid keeper launch"
    );
    let record = Path::new(&spec.record);
    let log = Path::new(&spec.log);
    ensure!(
        record.parent() == Some(&dir) && log.parent() == Some(&dir),
        "invalid keeper directory"
    );
    let name = format!(r"\\.\pipe\fugue-keeper-{}", uuid::Uuid::new_v4());
    let mut pipe = host::listen(&name, true, false)?;
    let file = fs::OpenOptions::new().append(true).create(true).open(log)?;
    if file.metadata()?.len() > LOG_MAX {
        file.set_len(0)?;
    }
    let offset = file.metadata()?.len();
    let mut command = super::supervisor::watchdog_command(Path::new(&spec.program), &spec.args);
    for key in &spec.env_remove {
        command.env_remove(key);
    }
    for (key, value) in &spec.env {
        command.env(key, value);
    }
    if let Some(path) = spec.cwd.as_ref().filter(|p| Path::new(p).is_dir()) {
        command.current_dir(path);
    }
    let mut child = command
        .stdin(Stdio::null())
        .stdout(file.try_clone()?)
        .stderr(file.try_clone()?)
        .creation_flags(0x08000000)
        .kill_on_drop(true)
        .spawn()?;
    let _job = child_job(child.raw_handle().context("missing app-server handle")?)?;
    let start = Instant::now();
    let url = loop {
        ensure!(
            child.try_wait()?.is_none(),
            "app-server exited before listening"
        );
        if let Some(url) = listening_since(log, offset) {
            let port = url
                .strip_prefix("ws://127.0.0.1:")
                .and_then(|p| p.parse::<u16>().ok());
            ensure!(port.is_some_and(|p| p > 0), "invalid local app-server URL");
            break url;
        }
        ensure!(
            start.elapsed() < Duration::from_millis(spec.start_timeout_ms),
            "app-server start timed out"
        );
        sleep(Duration::from_millis(40)).await;
    };
    let welcome = KeeperWelcome {
        version: VERSION,
        keeper_pid: std::process::id() as i32,
        app_server_pid: child.id().context("missing app-server pid")? as i32,
        process_start_us: None,
        host_fingerprint: Some(FINGERPRINT.into()),
        own_host: true,
        url,
        started_at_ms: chrono::Utc::now().timestamp_millis(),
        provider: spec.provider,
        home: spec.home,
        proxy_port: spec.proxy_port,
        token_file: spec.token_file,
        log: spec.log.clone(),
        keeper_socket: name,
        keeper_version: crate::state::SERVER_VERSION.into(),
    };
    let temp = record.with_extension(format!("{}.writing", uuid::Uuid::new_v4()));
    fs::write(&temp, serde_json::to_vec(&welcome)?)?;
    fs::rename(temp, record)?;
    let outcome = async {
        ready.send(()).map_err(|_| anyhow::anyhow!("keeper launcher disconnected"))?;
        let mut orphan = Some(Instant::now());
        let mut check = tokio::time::interval(LOG_CHECK);
        loop {
            tokio::select! {
                status = child.wait() => {
                    let info = ExitInfo { code: status?.code(), signal: None };
                    if orphan.is_none() {
                        let _ = timeout(Duration::from_secs(1), pipe.write_all(&Message::json(kind::EXIT, &info).encode())).await;
                    }
                    break;
                }
                _ = check.tick() => {
                    if file.metadata().is_ok_and(|m| m.len() > LOG_MAX) { let _ = file.set_len(0); }
                }
                _ = sleep(Duration::from_millis(spec.orphan_timeout_ms).saturating_sub(
                        orphan.map_or(Duration::ZERO, |since| since.elapsed()))), if orphan.is_some() => break,
                event = async {
                    if orphan.is_some() {
                        pipe.connect().await?;
                        let hello = timeout(Duration::from_secs(3), pipe.read_u8()).await?;
                        ensure!(hello? == VERSION as u8, "invalid hello");
                        pipe.write_all(&Message::json(kind::WELCOME, &welcome).encode()).await?;
                        Ok::<_,anyhow::Error>(kind::HELLO)
                    } else {
                        Ok(pipe.read_u8().await?)
                    }
                } => {
                    match event {
                        Ok(kind::HELLO) => orphan = None,
                        command => {
                            let stop = matches!(command, Ok(kind::STOP));
                            if let Ok(cmd @ (kind::STOP | kind::DETACH)) = command {
                                let _ = pipe.write_u8(cmd).await;
                                let _ = timeout(Duration::from_secs(1), pipe.read_u8()).await;
                            }
                            let _ = pipe.disconnect();
                            if stop { break; }
                            orphan.get_or_insert_with(Instant::now);
                        }
                    }
                }
            }
        }
        Ok::<_,anyhow::Error>(())
    }.await;
    if read_record(record).is_some_and(|r| r.keeper_socket == welcome.keeper_socket) {
        let _ = fs::remove_file(record);
    }
    let _ = child.kill().await;
    outcome
}
