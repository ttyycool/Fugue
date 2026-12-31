use crate::{manifest::load_manifest, PluginManifest};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    path::{Path, PathBuf},
    process::Stdio,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::{Child, ChildStdin, ChildStdout, Command},
    sync::Mutex,
    task::JoinHandle,
    time::{sleep, timeout},
};

const MAX_LINE: usize = 256 * 1024;
const ENV: &[&str] = &[
    "PATH",
    "HOME",
    "USER",
    "LANG",
    "LC_ALL",
    "TMPDIR",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "ALL_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "all_proxy",
    "no_proxy",
];

#[derive(Debug)]
pub enum RpcError {
    Unavailable,
    Protocol,
    Timeout,
    Unsupported,
    Remote { code: String, message: String },
}

impl From<std::io::Error> for RpcError {
    fn from(_: std::io::Error) -> Self {
        Self::Unavailable
    }
}

type Result<T> = std::result::Result<T, RpcError>;

struct Session {
    child: Child,
    input: ChildStdin,
    output: BufReader<ChildStdout>,
    stderr: JoinHandle<()>,
    diagnostics: Arc<std::sync::Mutex<VecDeque<u8>>>,
    initialized: Value,
    sequence: u64,
}

fn private_dir(path: &Path) -> Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(path)?;
    if !path.symlink_metadata()?.is_dir() {
        return Err(RpcError::Unavailable);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

impl Session {
    fn spawn(manifest: &PluginManifest, root: &Path) -> Result<Self> {
        // A plugin may have been upgraded or replaced since discovery. Never
        // launch with permissions or capabilities from a different manifest.
        let current = load_manifest(manifest.directory.parent().ok_or(RpcError::Unavailable)?, &manifest.id)
            .map_err(|_| RpcError::Unavailable)?;
        if current.entrypoint != manifest.entrypoint
            || current.runtime.args != manifest.runtime.args
            || current.contributes != manifest.contributes
            || current.version != manifest.version
        {
            return Err(RpcError::Unavailable);
        }
        let data = root.join(&manifest.id);
        private_dir(root)?;
        private_dir(&data)?;
        let mut cmd = Command::new(&current.entrypoint);
        cmd.args(&manifest.runtime.args).current_dir(&manifest.directory).env_clear();
        for key in ENV {
            if let Some(val) = std::env::var_os(key) {
                cmd.env(key, val);
            }
        }
        #[cfg(unix)]
        {
            let mut paths: Vec<_> = std::env::var_os("PATH")
                .as_deref()
                .map(std::env::split_paths)
                .into_iter()
                .flatten()
                .filter(|p| p.is_absolute())
                .collect();
            for base in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
                if !paths.iter().any(|p| p == Path::new(base)) {
                    paths.push(base.into());
                }
            }
            cmd.env("PATH", std::env::join_paths(paths).map_err(|_| RpcError::Unavailable)?);
        }
        let mut child = cmd
            .env("FUGUE_PLUGIN_ID", &manifest.id)
            .env("FUGUE_PLUGIN_DIR", &manifest.directory)
            .env("FUGUE_PLUGIN_DATA_DIR", data.canonicalize()?)
            .env("FUGUE_PLUGIN_PROTOCOL", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        let mut errors = child.stderr.take().unwrap();
        let diagnostics = Arc::new(std::sync::Mutex::new(VecDeque::with_capacity(4096)));
        let sink = diagnostics.clone();
        let stderr = tokio::spawn(async move {
            let mut buf = [0; 4096];
            while let Ok(n) = errors.read(&mut buf).await {
                if n == 0 {
                    break;
                }
                let mut tail = sink.lock().unwrap();
                let discard = (tail.len() + n).saturating_sub(4096);
                tail.drain(..discard);
                tail.extend(&buf[..n]);
            }
        });
        Ok(Self {
            input: child.stdin.take().unwrap(),
            output: BufReader::new(child.stdout.take().unwrap()),
            child,
            stderr,
            diagnostics,
            initialized: Value::Null,
            sequence: 0,
        })
    }

    async fn request(&mut self, method: &str, params: &Value, budget: Duration) -> Result<Value> {
        let result = timeout(budget, self.exchange(method, params)).await.unwrap_or(Err(RpcError::Timeout));
        // A tail may start halfway through an unlabelled credential. Fully
        // redact diagnostics, including on timeout and during initialization.
        let mut tail = self.diagnostics.lock().unwrap();
        if !tail.is_empty() {
            tracing::debug!(bytes = tail.len(), "Plugin stderr [redacted]");
            tail.clear();
        }
        result
    }

    async fn exchange(&mut self, method: &str, params: &Value) -> Result<Value> {
        self.sequence += 1;
        let mut bytes =
            serde_json::to_vec(&json!({"jsonrpc":"2.0","id":self.sequence,"method":method,"params":params}))
                .map_err(|_| RpcError::Protocol)?;
        bytes.push(b'\n');
        if bytes.len() > MAX_LINE {
            return Err(RpcError::Protocol);
        }
        self.input.write_all(&bytes).await?;
        self.input.flush().await?;
        bytes.clear();
        let n = (&mut self.output).take(MAX_LINE as u64).read_until(b'\n', &mut bytes).await?;
        if n == 0 || bytes.last() != Some(&b'\n') || !self.output.buffer().is_empty() {
            return Err(RpcError::Protocol);
        }
        let mut reply: Value = serde_json::from_slice(&bytes).map_err(|_| RpcError::Protocol)?;
        if reply["jsonrpc"] != "2.0"
            || reply["id"] != self.sequence
            || reply.get("result").is_some() == reply.get("error").is_some()
        {
            return Err(RpcError::Protocol);
        }
        if let Some(e) = reply.get("error") {
            if !e["code"].is_i64() || !e["message"].is_string() {
                return Err(RpcError::Protocol);
            }
            return Err(RpcError::Remote {
                code: e["data"]["error_code"].as_str().unwrap_or_default().into(),
                message: e["message"].as_str().unwrap().into(),
            });
        }
        Ok(reply["result"].take())
    }

    async fn stop(mut self) {
        drop(self.input);
        if timeout(Duration::from_secs(2), self.child.wait()).await.is_err() {
            #[cfg(unix)]
            if let Some(pid) = self.child.id() {
                // We own this unreaped child, so its PID cannot have been reused.
                unsafe {
                    libc::kill(pid as libc::pid_t, libc::SIGTERM);
                }
            }
            if timeout(Duration::from_secs(3), self.child.wait()).await.is_err() {
                let _ = self.child.kill().await;
            }
        }
        self.stderr.abort();
    }
}

#[derive(Default)]
struct Slot {
    session: Option<Session>,
    idle: Option<JoinHandle<()>>,
}

pub struct StdioJsonRpcHost {
    manifest: PluginManifest,
    data_root: PathBuf,
    initialize: Value,
    slot: Arc<Mutex<Slot>>,
    closed: AtomicBool,
}

impl StdioJsonRpcHost {
    pub(crate) fn new(manifest: PluginManifest, data_root: PathBuf) -> Self {
        let initialize = json!({"protocol_version":1,"host_version":env!("CARGO_PKG_VERSION")});
        Self { manifest, data_root, initialize, slot: Arc::default(), closed: AtomicBool::new(false) }
    }
    pub fn with_initialize(mut self, params: Value) -> Self {
        self.initialize = params;
        self
    }

    pub fn manifest(&self) -> &PluginManifest {
        &self.manifest
    }

    /// Test negotiated capabilities inside the same lock as the request.
    /// Taking the session out of the slot makes cancellation kill the child
    /// instead of leaving a late response in the next caller's stream.
    pub async fn call(
        &self,
        method: &str,
        params: Value,
        budget: Duration,
        allowed: impl FnOnce(&Value) -> bool,
    ) -> Result<(Value, Value)> {
        let mut slot = self.slot.lock().await;
        if self.closed.load(Ordering::Acquire) {
            return Err(RpcError::Unavailable);
        }
        if let Some(timer) = slot.idle.take() {
            timer.abort()
        }
        let mut existing = slot.session.take();
        if let Some(s) = existing.as_mut() {
            if s.child.try_wait()?.is_some() {
                existing = None
            }
        }
        let mut session = match existing {
            Some(s) => s,
            _ => {
                let mut s = Session::spawn(&self.manifest, &self.data_root)?;
                let init = s.request("plugin.initialize", &self.initialize, Duration::from_secs(5)).await?;
                if init["protocol_version"] != 1
                    || init["plugin_id"] != self.manifest.id
                    || !init["capabilities"].is_object()
                {
                    return Err(RpcError::Protocol);
                }
                s.initialized = init;
                s
            }
        };
        if self.closed.load(Ordering::Acquire) {
            return Err(RpcError::Unavailable);
        }
        let result = if allowed(&session.initialized) {
            session.request(method, &params, budget).await
        } else {
            Err(RpcError::Unsupported)
        };
        if matches!(result, Err(RpcError::Timeout | RpcError::Protocol | RpcError::Unavailable)) {
            let _ = session.child.kill().await;
            session.stderr.abort();
            return Err(result.unwrap_err());
        }
        let reply = result.map(|v| (v, session.initialized.clone()));
        slot.session = Some(session);
        let weak = Arc::downgrade(&self.slot);
        let idle = Duration::from_secs(self.manifest.runtime.idle_timeout_seconds);
        slot.idle = Some(tokio::spawn(async move {
            sleep(idle).await;
            if let Some(slot) = weak.upgrade() {
                let mut slot = slot.lock().await;
                if let Some(child) = slot.session.take() {
                    child.stop().await;
                }
            }
        }));
        reply
    }

    pub async fn shutdown(&self) {
        self.closed.store(true, Ordering::Release);
        let mut slot = self.slot.lock().await;
        if let Some(timer) = slot.idle.take() {
            timer.abort()
        }
        if let Some(s) = slot.session.take() {
            s.stop().await
        }
    }

    /// Synchronous config updates must retire the handle before releasing their lock.
    pub fn retire(self: Arc<Self>) {
        self.closed.store(true, Ordering::Release);
        if let Ok(runtime) = tokio::runtime::Handle::try_current() {
            runtime.spawn(async move {
                self.shutdown().await;
            });
        } else if let Ok(mut slot) = self.slot.try_lock() {
            slot.session.take();
        }
    }
}
