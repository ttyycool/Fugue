use super::*;
use anyhow::{Context as _, Result};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    time::Instant,
};

pub(super) fn digest(path: &Path) -> Result<String> {
    let mut file = File::open(path)?;
    let mut hash = Sha256::new();
    std::io::copy(&mut file, &mut hash)?;
    Ok(format!("{:x}", hash.finalize()))
}

pub(super) fn uptime(seconds: u64) -> String {
    let m = seconds / 60;
    let h = m / 60;
    match seconds {
        0..60 => format!("{seconds}s"),
        60..3600 => format!("{m}m {}s", seconds % 60),
        3600..86400 => format!("{h}h {}m", m % 60),
        _ => format!("{}d {}h", h / 24, h % 24),
    }
}

fn tail(path: &Path) -> std::io::Result<String> {
    let mut file = File::open(path)?;
    file.seek(SeekFrom::Start(
        file.metadata()?.len().saturating_sub(16384),
    ))?;
    let mut bytes = Vec::new();
    file.take(16384).read_to_end(&mut bytes)?;
    Ok(String::from_utf8_lossy(&bytes).into_owned())
}

#[derive(Clone)]
pub(super) struct Service {
    pub exe: PathBuf,
    pub dir: PathBuf,
    pub pipe: String,
    pub(super) isolated: bool,
}

impl Service {
    pub fn new(exe: PathBuf) -> Self {
        if cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some() {
            let dir = FuguePreferences::config_path().with_file_name("diagnostic-server");
            #[cfg(feature = "visual-tests")]
            let exe = std::env::var_os("FUGUE_TEST_SERVER")
                .map(PathBuf::from)
                .unwrap_or(exe);
            let mut service = Self::isolated(exe, dir);
            if let Some(pipe) = crate::remote::dev_server_pipe() {
                service.pipe = pipe;
            }
            return service;
        }
        Self {
            exe,
            dir: dirs::data_local_dir()
                .unwrap_or_default()
                .join(if cfg!(windows) {
                    "Fugue"
                } else {
                    "Fugue/server"
                }),
            pipe: crate::remote::local_endpoint(),
            isolated: false,
        }
    }
    pub fn isolated(exe: PathBuf, dir: PathBuf) -> Self {
        Self {
            exe,
            dir,
            pipe: format!(r"\\.\pipe\fugue-{}-server", Uuid::new_v4()),
            isolated: true,
        }
    }
    fn connect(&self) -> Result<Arc<FugueClient>> {
        #[cfg(windows)]
        let result =
            crate::remote::runtime().block_on(FugueClient::connect_windows_pipe(&self.pipe));
        #[cfg(not(windows))]
        let result = if self.isolated {
            anyhow::bail!("No local server")
        } else {
            FugueClient::connect_local()
        };
        result.map(|v| v.0)
    }
    pub fn refresh(&self, client: &mut Option<Arc<FugueClient>>) -> Snapshot {
        let mut snapshot = self.status(client);
        snapshot.logs = tail(&self.dir.join("server.log")).unwrap_or_default();
        snapshot
    }

    pub(super) fn status(&self, client: &mut Option<Arc<FugueClient>>) -> Snapshot {
        let mut snapshot = Snapshot::default();
        if !client.as_ref().is_some_and(|c| c.is_connected()) {
            *client = None;
            match self.connect() {
                Ok(c) => *client = Some(c),
                Err(e)
                    if e.downcast_ref::<std::io::Error>()
                        .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) => {}
                Err(e) => snapshot.error = Some(e.to_string()),
            }
        }
        if let Some(c) = client {
            match c.call_rpc("server.info", json!({})) {
                Ok(mut v) => {
                    pairing::resolve_legacy(
                        &mut v,
                        fugue_feishu::relay_client::detect_primary_lan_ip,
                    );
                    snapshot.update = self.available_update(&v, false);
                    snapshot.info = v;
                }
                Err(e) => {
                    snapshot.error = Some(e.to_string());
                    *client = None;
                }
            }
        }
        snapshot
    }

    // Only a missing endpoint permits a launch. A busy pipe, denied access
    // or a failed handshake must not start a competing server. Recheck under
    // the lock when a window and the tray requested the same cold start.
    #[cfg(windows)]
    pub(super) fn connect_or_start(&self) -> Result<(Arc<FugueClient>, bool)> {
        static START: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let probe = || match self.connect() {
            Ok(client) => Ok(Some(client)),
            Err(e) if e.downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) => Ok(None),
            Err(e) => Err(e),
        };
        if let Some(client) = probe()? {
            return Ok((client, false));
        }
        let _guard = START.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        // Terminal and Agents can cold-start together. Serialize the launch
        // across processes and re-probe after the first app has connected.
        fs::create_dir_all(&self.dir)?;
        let guard = File::options().create(true).truncate(false).write(true).read(true)
            .open(self.dir.join("frontend-start.lock"))?;
        guard.lock()?;
        if let Some(client) = probe()? {
            return Ok((client, false));
        }
        use windows_sys::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_SHUTTINGDOWN};
        anyhow::ensure!(unsafe { GetSystemMetrics(SM_SHUTTINGDOWN) } == 0, "Windows is shutting down");
        anyhow::ensure!(self.exe.is_file(), "Server executable not found");
        self.launch().map(|client| (client, true))
    }

    fn start(&self) -> Result<()> {
        #[cfg(windows)]
        return self.connect_or_start().map(|_| ());
        #[cfg(not(windows))]
        self.launch().map(|_| ())
    }

    fn launch(&self) -> Result<Arc<FugueClient>> {
        use std::process::{Command, Stdio};
        let mut cmd = Command::new(&self.exe);
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x08000000);
            // The desktop service owns its tray on the main thread. An isolated
            // runtime below must never join or display the desktop tray.
            if !self.isolated {
                cmd.args(["--minimized", "--auto-start"]);
            }
        }
        fs::create_dir_all(&self.dir)?;
        if self.isolated {
            for (key, _) in std::env::vars_os() {
                if key
                    .to_string_lossy()
                    .to_ascii_uppercase()
                    .starts_with("FUGUE_")
                {
                    cmd.env_remove(key);
                }
            }
            cmd.arg("--state-dir").arg(&self.dir).args([
                "--socket",
                &self.pipe,
                "--http-bind",
                "none",
            ]);
        }
        let file = OpenOptions::new()
            .append(true)
            .create(true)
            .open(self.dir.join("server.log"))?;
        let mut child = cmd
            .stdin(Stdio::null())
            .stdout(file.try_clone()?)
            .stderr(file)
            .spawn()?;
        let start = Instant::now();
        while start.elapsed() < Duration::from_secs(10) {
            if let Some(status) = child.try_wait()? {
                anyhow::ensure!(
                    cfg!(windows) && !self.isolated && status.success(),
                    "Server exited during startup ({status})"
                );
            }
            if let Ok(client) = self.connect() {
                return Ok(client);
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        anyhow::bail!("Server startup timed out")
    }
    #[cfg(any(test, feature = "visual-tests"))]
    pub fn perform(&self, action: Action, pid: u64) -> Result<()> {
        self.perform_with_policy(action, pid, false)
    }
    fn checked_server(&self, pid: u64) -> Result<(Arc<FugueClient>, Value)> {
        let c = self.connect()?;
        let info = c.call_rpc("server.info", json!({}))?;
        anyhow::ensure!(
            pid != 0 && info["server_pid"].as_u64() == Some(pid),
            "Server changed. Refresh and try again."
        );
        Ok((c, info))
    }

    // Fetch the list only for an explicit stop or destructive restart. The
    // diagnostics refresh loop doesn't need a snapshot of every terminal.
    pub(super) fn impact(&self, pid: u64) -> Result<Impact> {
        let (client, info) = self.checked_server(pid)?;
        Ok(Self::read_impact(&client, &info))
    }

    fn read_impact(client: &FugueClient, info: &Value) -> Impact {
        let busy = Impact::supports_list(info)
            .then(|| client.call_rpc("server.busy_terminals", json!({})).ok())
            .flatten();
        Impact::read(info, busy.as_ref())
    }

    pub fn perform_with_policy(&self, action: Action, pid: u64, preserve: bool) -> Result<()> {
        let policy = if preserve { Policy::Preserve } else { Policy::Confirmed };
        anyhow::ensure!(self.execute(action, pid, policy, None, None)?.is_none(), "Server changed. Refresh and try again.");
        Ok(())
    }

    // Some(impact) always means nothing was stopped. Only the diagnostics
    // page can collect a new explicit confirmation for this process.
    pub(super) fn execute(
        &self, action: Action, pid: u64, policy: Policy, expected: Option<&Update>,
        restart: Option<&restore::restart::Restart>,
    ) -> Result<Option<Impact>> {
        match action {
            Action::Clear => {
                OpenOptions::new()
                    .write(true)
                    .truncate(true)
                    .open(self.dir.join("server.log"))?;
                return Ok(None);
            }
            Action::Start => return self.start().map(|_| None),
            _ => {}
        }
        let (c, info) = self.checked_server(pid)?;
        anyhow::ensure!(
            restart.is_none_or(|plan| plan.matches(&info)),
            "Server changed. Refresh and try again."
        );
        if action == Action::Update {
            anyhow::ensure!(
                expected.is_some() && self.available_update(&info, true).as_ref() == expected,
                "Server changed. Refresh and try again."
            );
        }
        // A terminal may have appeared since the read, or a restart may no
        // longer preserve PTYs. Neither change grants permission to end it.
        if policy.needs_restart_review(action, pid, &info) {
            return Ok(Some(Self::read_impact(&c, &info)));
        }
        anyhow::ensure!(policy.allows(action, &info), "Server changed. Refresh and try again.");
        if action.restarts() {
            let survives = fugue_protocol::terminals_survive_restart(&info);
            anyhow::ensure!(self.exe.is_file(), "Server executable not found");
            if let Err(error) = c.call_rpc(
                "server.restart",
                json!({"keep_terminals":survives,"relaunch":false,"only_if_empty":policy == Policy::Empty}),
            ) {
                // A direct PTY may have appeared after the preflight. Never
                // retry the mutation. Re-read only on this live connection.
                if policy == Policy::Preserve && c.is_connected() {
                    if let Ok(latest) = c.call_rpc("server.info", json!({})) {
                        if policy.needs_restart_review(action, pid, &latest) {
                            return Ok(Some(Self::read_impact(&c, &latest)));
                        }
                    }
                }
                return Err(error);
            }
        } else {
            c.call_rpc("server.shutdown", json!({"only_if_empty":policy == Policy::Empty}))?;
        }
        let start = Instant::now();
        while c.is_connected() || self.connect().is_ok() {
            anyhow::ensure!(
                start.elapsed() < Duration::from_secs(12),
                "Server did not stop"
            );
            std::thread::sleep(Duration::from_millis(100));
        }
        if action.restarts() {
            if !fugue_protocol::terminals_survive_restart(&info) {
                if let Some(plan) = restart {
                    plan.accept();
                }
            }
            if let Err(error) = self.start() {
                if let Some(plan) = restart {
                    plan.cancel();
                }
                return Err(error).context("Restart failed");
            }
            if let Some(target) = expected {
                let info = self.connect()?.call_rpc("server.info", json!({}))?;
                anyhow::ensure!(target.applied(&info), "The running server does not match the installed update.");
            }
        }
        Ok(None)
    }
}
#[derive(Default)]
pub(super) struct Snapshot {
    pub update: Option<Update>,
    pub info: Value,
    pub logs: String,
    pub error: Option<String>,
}
impl Snapshot {
    pub(super) fn apply(&mut self, mut next: Self, reload_log: bool) {
        if !reload_log {
            next.logs = std::mem::take(&mut self.logs);
        }
        *self = next;
    }
    pub fn survives_restart(&self) -> bool {
        fugue_protocol::terminals_survive_restart(&self.info)
    }
    pub fn pid(&self) -> u64 {
        self.info["server_pid"].as_u64().unwrap_or_default()
    }
}

#[cfg(windows)]
fn memory() -> String {
    use windows_sys::Win32::System::{
        ProcessStatus::*, SystemInformation::*, Threading::GetCurrentProcess,
    };
    let mut text = String::new();
    unsafe {
        let mut mem: MEMORYSTATUSEX = std::mem::zeroed();
        mem.dwLength = std::mem::size_of_val(&mem) as _;
        if GlobalMemoryStatusEx(&mut mem) != 0 {
            text.push_str(&format!(
                "System RAM: {:.1} GiB\n",
                mem.ullTotalPhys as f64 / 1073741824.
            ));
        }
        let mut proc: PROCESS_MEMORY_COUNTERS = std::mem::zeroed();
        let size = std::mem::size_of_val(&proc) as _;
        if GetProcessMemoryInfo(GetCurrentProcess(), &mut proc, size) != 0 {
            text.push_str(&format!(
                "Process working set: {:.1} MiB\n",
                proc.WorkingSetSize as f64 / 1048576.
            ));
        }
        text.push_str(&format!("System uptime: {}s\n", GetTickCount64() / 1000));
    }
    text
}

// Keep only event metadata. Free-form log fields can contain credentials,
// command lines, user paths or terminal output, even with innocuous field names.
use std::{collections::VecDeque, sync::LazyLock};
static EVENTS: LazyLock<Mutex<VecDeque<(Instant, String)>>> = LazyLock::new(Default::default);
pub(crate) struct ProcessLog;
impl<S: tracing::Subscriber> tracing_subscriber::Layer<S> for ProcessLog {
    fn on_event(&self, event: &tracing::Event<'_>, _: tracing_subscriber::layer::Context<'_, S>) {
        let meta = event.metadata();
        let Some(module) = meta.module_path().filter(|m| m.starts_with("fugue_gpui::")) else {
            return;
        };
        if let Ok(mut events) = EVENTS.lock() {
            if events.len() >= 150 {
                events.pop_front();
            }
            events.push_back((
                Instant::now(),
                format!(
                    "{} {} line {}",
                    meta.level(),
                    module,
                    meta.line().unwrap_or_default()
                ),
            ));
        }
    }
}
pub(super) fn report(tools: &Installation, hash: &str, language: Language) -> String {
    let mut text=format!("# Fugue Diagnostics Report (Redacted)\nGenerated: {}\n\n## Application\nVersion: {}\nExecutable SHA-256: {}\nCLI and server ready: {}\nLanguage: {:?}\n\n## Runtime & System\nOS: {} {}\nCPU Cores: {}\n",time::OffsetDateTime::now_utc(),tools.version,hash,tools.ready,language,std::env::consts::OS,std::env::consts::ARCH,std::thread::available_parallelism().map(|n|n.get()).unwrap_or_default());
    #[cfg(windows)]
    text.push_str(&memory());
    text.push_str("\n## Recent Process Logs (event locations only)\n");
    if let Ok(events) = EVENTS.lock() {
        for (at, event) in events.iter().filter(|(at, _)| at.elapsed().as_secs() < 600) {
            text.push_str(&format!("{}s ago - {event}\n", at.elapsed().as_secs()));
        }
    }
    text
}

#[test]
fn periodic_status_keeps_the_log_until_an_explicit_reload() {
    let mut page = Snapshot {
        logs: "first\n第二行".replace("\n", "
"),
        info: json!({"server_pid":123}),
        ..Default::default()
    };
    page.apply(Snapshot { error: Some("reconnecting".into()), ..Default::default() }, false);
    assert_eq!(page.pid(), 0);
    assert!(page.error.is_some());
    page.apply(Snapshot { info: json!({"server_pid":456}), ..Default::default() }, false);
    assert_eq!(page.pid(), 456);
    assert!(page.error.is_none());
    assert_eq!(page.logs, "first
第二行");
    page.apply(Snapshot { logs: "second".into(), ..Default::default() }, true);
    assert_eq!(page.logs, "second");
    page.apply(Snapshot::default(), true);
    assert!(page.logs.is_empty());
}

#[test]
fn bounded_tail_digest_and_private_report() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("server.log");
    fs::write(&path, b"abc").unwrap();
    assert_eq!(
        digest(&path).unwrap(),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    fs::write(&path, "a".repeat(17000) + "end").unwrap();
    let log = tail(&path).unwrap();
    assert_eq!(log.len(), 16384);
    assert!(log.ends_with("end"));
    let tools = Installation::inspect(&dir.path().join("Fugue.exe"), "private-pipe".into());
    use tracing_subscriber::prelude::*;
    let collector = tracing_subscriber::registry().with(ProcessLog);
    tracing::subscriber::with_default(collector, || tracing::warn!("token=secret-user-input"));
    let text = report(&tools, "abc", Language::English);
    assert!(text.contains("WARN fugue_gpui"));
    assert!(
        !text.contains("private-pipe")
            && !text.contains("secret-user-input")
            && !text.contains(&dir.path().display().to_string())
    );
    assert_eq!(uptime(59), "59s");
    assert_eq!(uptime(3610), "1h 0m");
    assert_eq!(uptime(91000), "1d 1h");
}

#[test]
#[cfg(windows)]
fn standard_log_is_in_the_runtime_directory() {
    if std::env::var_os("FUGUE_GPUI_DEV_DIR").is_none() {
        let svc = Service::new("fugue-server.exe".into());
        assert_eq!(svc.dir, dirs::data_local_dir().unwrap().join("Fugue"));
        assert!(!svc.isolated);
    }
}

#[test]
#[cfg(windows)]
#[ignore = "starts only an isolated server from FUGUE_TEST_SERVER"]
fn isolated_service_lifecycle() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let svc = Service::isolated(
        std::env::var_os("FUGUE_TEST_SERVER")
            .context("FUGUE_TEST_SERVER")?
            .into(),
        dir.path().to_owned(),
    );
    let mut c = None;
    assert_eq!(svc.refresh(&mut c).pid(), 0);
    // Both windows discover a missing pipe. Exactly one starts the daemon.
    let other = svc.clone();
    let peer = std::thread::spawn(move || other.connect_or_start());
    let (primary, launched) = svc.connect_or_start()?;
    let (secondary, peer_launched) = peer.join().unwrap()?;
    assert_ne!(launched, peer_launched);
    let first = svc.refresh(&mut c).pid();
    assert_eq!(primary.fetch_info()?.server_pid as u64, first);
    assert_eq!(secondary.fetch_info()?.server_pid as u64, first);
    let session = primary.create_session(Some("Lifecycle"), None, 100, 30)?;
    primary.disconnect();
    secondary.disconnect();
    let (back, started) = svc.connect_or_start()?;
    assert!(!started);
    assert_eq!(back.fetch_state()?.sessions[0].session_id, session.session_id);
    assert!(first > 0);
    assert!(svc.perform(Action::Stop, first + 1).is_err());
    assert!(svc.refresh(&mut c).survives_restart());
    svc.perform_with_policy(Action::Restart, first, true)?;
    let second = svc.refresh(&mut c).pid();
    assert!(second > 0 && second != first);
    let (after, started) = svc.connect_or_start()?;
    assert!(!started);
    assert_eq!(after.fetch_state()?.sessions[0].session_id, session.session_id);
    after.destroy_session(&session.session_id);
    assert!(svc.impact(first).is_err());
    let impact = svc.impact(second)?;
    assert_eq!(impact.automatic(Action::Restart), Some(Policy::Preserve));
    assert_eq!(impact.automatic(Action::Stop), Some(Policy::Empty));
    assert!(svc.execute(Action::Stop, second, Policy::Empty, None, None)?.is_none());
    assert_eq!(svc.refresh(&mut c).pid(), 0);
    svc.perform(Action::Clear, 0)?;
    assert!(svc.refresh(&mut c).logs.is_empty());
    Ok(())
}
