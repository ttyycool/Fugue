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
    process::{Child, ChildStdout, Command},
    sync::Mutex,
    task::JoinHandle,
    time::{sleep, timeout},
};

mod duplex;
use duplex::Duplex;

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

#[derive(Debug, Clone)]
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
    output: Option<BufReader<ChildStdout>>,
    v2: bool,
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
            || current.protocol_version != manifest.protocol_version
            || current.runtime.lifecycle != manifest.runtime.lifecycle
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
            .env("FUGUE_PLUGIN_PROTOCOL", manifest.protocol_version.to_string())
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
            output: Some(BufReader::new(child.stdout.take().unwrap())),
            v2: manifest.protocol_version == 2,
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
        let limit = if self.v2 { duplex::MAX_LINE } else { MAX_LINE };
        if bytes.len() > limit {
            return Err(RpcError::Protocol);
        }
        let input = self.child.stdin.as_mut().ok_or(RpcError::Unavailable)?;
        input.write_all(&bytes).await?;
        input.flush().await?;
        bytes.clear();
        let output = self.output.as_mut().unwrap();
        let n = (&mut *output).take(limit as u64).read_until(b'\n', &mut bytes).await?;
        if n == 0 || bytes.last() != Some(&b'\n') || (!self.v2 && !output.buffer().is_empty()) {
            return Err(RpcError::Protocol);
        }
        let mut reply: Value = serde_json::from_slice(&bytes).map_err(|_| RpcError::Protocol)?;
        if reply["jsonrpc"] != "2.0"
            || reply.get("method").is_some()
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
        drop(self.child.stdin.take());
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
    }
}

impl Drop for Session {
    fn drop(&mut self) {
        // Dropping a JoinHandle detaches its task, including on handshake failure.
        self.stderr.abort();
    }
}

#[derive(Default)]
struct Slot {
    idle_gen: u64,
    session: Option<Session>,
    idle: Option<JoinHandle<()>>,
}

async fn reap_idle(slot: &Mutex<Slot>, generation: u64) {
    let child = {
        let mut slot = slot.lock().await;
        // An aborted timer can still be running on another worker.
        if slot.idle_gen != generation {
            return;
        }
        slot.idle.take();
        slot.session.take()
    };
    if let Some(child) = child {
        child.stop().await;
    }
}

pub struct StdioJsonRpcHost {
    manifest: PluginManifest,
    data_root: PathBuf,
    initialize: Value,
    slot: Arc<Mutex<Slot>>,
    closed: AtomicBool,
    duplex: Duplex,
}

impl StdioJsonRpcHost {
    pub(crate) fn new(manifest: PluginManifest, data_root: PathBuf, gate: Arc<Mutex<()>>) -> Self {
        let initialize = json!({"protocol_version":1,"host_version":env!("CARGO_PKG_VERSION")});
        Self {
            manifest,
            data_root,
            initialize: Value::Null,
            slot: Arc::default(),
            closed: AtomicBool::new(false),
            duplex: Duplex::new(gate),
        }
        .with_initialize(initialize)
    }
    pub fn with_initialize(mut self, params: Value) -> Self {
        self.initialize = params;
        if self.manifest.protocol_version == 2 {
            self.initialize["protocol_version"] = json!(2);
            self.initialize["supported_versions"] = json!([1, 2]);
            self.initialize["capabilities"] = json!({"notifications":true});
        }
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
        if self.manifest.protocol_version == 2 {
            return self.duplex_call(method, params, budget, allowed, true).await;
        }
        let mut slot = self.slot.lock().await;
        if self.closed.load(Ordering::Acquire) {
            return Err(RpcError::Unavailable);
        }
        slot.idle_gen = slot.idle_gen.wrapping_add(1);
        let generation = slot.idle_gen;
        if let Some(timer) = slot.idle.take() {
            timer.abort();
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
            return Err(result.unwrap_err());
        }
        let reply = result.map(|v| (v, session.initialized.clone()));
        if self.closed.load(Ordering::Acquire) {
            drop(slot);
            session.stop().await;
            return reply;
        }
        slot.session = Some(session);
        let weak = Arc::downgrade(&self.slot);
        let idle = Duration::from_secs(self.manifest.runtime.idle_timeout_seconds);
        slot.idle = Some(tokio::spawn(async move {
            sleep(idle).await;
            if let Some(slot) = weak.upgrade() {
                reap_idle(&slot, generation).await;
            }
        }));
        drop(slot);
        // A synchronous retire may have missed try_lock while we installed the timer.
        if self.closed.load(Ordering::Acquire) {
            self.shutdown().await;
        }
        reply
    }

    pub async fn shutdown(&self) {
        self.closed.store(true, Ordering::Release);
        self.duplex.close().await;
        let mut slot = self.slot.lock().await;
        if let Some(timer) = slot.idle.take() {
            timer.abort()
        }
        let child = slot.session.take();
        drop(slot);
        if let Some(child) = child {
            child.stop().await;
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
            if let Some(timer) = slot.idle.take() {
                timer.abort();
            }
            slot.session.take();
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::tests::{pid, Fixture};

    async fn wait_for(path: &Path) {
        timeout(Duration::from_secs(4), async {
            while !path.exists() {
                sleep(Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn stale_timer_cannot_take_an_active_session() {
        let fx = Fixture::new();
        let host = fx.host();
        let first = pid(&host).await;
        let old = host.slot.lock().await.idle_gen;
        assert_eq!(pid(&host).await, first);
        // Simulate the old worker reaching the lock after the next RPC completed.
        reap_idle(&host.slot, old).await;
        assert_eq!(pid(&host).await, first);
        host.shutdown().await;
    }

    #[tokio::test]
    async fn idle_shutdown_releases_slot_before_waiting_for_exit() {
        let fx = Fixture::new();
        let host = fx.host();
        let dir = &host.manifest.directory;
        std::fs::write(dir.join("slow_exit"), "").unwrap();
        let first = pid(&host).await;
        let generation = host.slot.lock().await.idle_gen;
        let slot = host.slot.clone();
        let stopping = tokio::spawn(async move { reap_idle(&slot, generation).await });
        wait_for(&dir.join("closing")).await;
        assert!(host.slot.try_lock().is_ok());
        assert_ne!(pid(&host).await, first);
        std::fs::write(dir.join("finish"), "").unwrap();
        stopping.await.unwrap();
        host.shutdown().await;
    }

    #[tokio::test]
    async fn retire_without_a_runtime_during_rpc_does_not_republish_child() {
        let fx = Fixture::new();
        let host = Arc::new(fx.host());
        let active = host.clone();
        let rpc = tokio::spawn(async move { active.call("hold", json!({}), Duration::from_secs(5), |_| true).await });
        wait_for(&host.manifest.directory.join("waiting")).await;
        let retiring = host.clone();
        std::thread::spawn(move || retiring.retire()).join().unwrap();
        std::fs::write(host.manifest.directory.join("release"), "").unwrap();
        rpc.await.unwrap().unwrap();
        let slot = host.slot.lock().await;
        assert!(slot.session.is_none() && slot.idle.is_none());
    }

    #[tokio::test]
    async fn dropping_uninitialized_session_aborts_drain() {
        let fx = Fixture::new();
        let host = fx.host();
        let mut session = Session::spawn(&host.manifest, &host.data_root).unwrap();
        // Model a pipe that never sees EOF, independently of child exit timing.
        session.stderr.abort();
        session.stderr = tokio::spawn(std::future::pending());
        let drain = session.stderr.abort_handle();
        drop(session);
        timeout(Duration::from_secs(1), async {
            while !drain.is_finished() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
    }
}
