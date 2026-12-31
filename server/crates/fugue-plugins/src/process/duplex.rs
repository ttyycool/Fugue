//! The pipe tasks never run application code or wait on a caller. Only initialization
//! holds the slot lock. The process lease also covers retirement of an older host.
use super::*;
use std::{
    collections::HashMap,
    sync::{atomic::AtomicU64, Mutex as Lock},
};
use tokio::{
    process::ChildStdin,
    sync::{mpsc, oneshot, watch},
    time::Instant,
};

pub(super) const MAX_LINE: usize = 512 * 1024;
type Sink = Arc<Lock<Option<mpsc::Sender<Value>>>>;

pub(super) struct Duplex {
    slot: Mutex<Option<Handle>>,
    lease: Arc<Mutex<()>>,
    resident: Arc<AtomicBool>,
    sink: Sink,
    disconnected: watch::Sender<u64>,
}

#[derive(Default)]
struct Pending {
    calls: HashMap<u64, oneshot::Sender<Result<Value>>>,
    late: VecDeque<u64>,
    closed: bool,
    idle_since: Option<Instant>,
}

#[derive(Clone)]
struct Handle {
    initialized: Arc<Value>,
    writer_tx: mpsc::Sender<Vec<u8>>,
    sequence: Arc<AtomicU64>,
    pending: Arc<Lock<Pending>>,
    stop: watch::Sender<bool>,
}

// Cancellation and timeout have identical semantics. A late frame is consumed once.
// Bound tombstones so a broken provider cannot grow memory indefinitely.
struct Registration(Arc<Lock<Pending>>, u64);
impl Drop for Registration {
    fn drop(&mut self) {
        let mut p = self.0.lock().unwrap();
        if p.calls.remove(&self.1).is_some() {
            if p.late.len() == 1024 {
                p.late.pop_front();
            }
            p.late.push_back(self.1);
        }
        if p.calls.is_empty() {
            p.idle_since = Some(Instant::now());
        }
    }
}

async fn writer_task(mut stdin: ChildStdin, mut rx: mpsc::Receiver<Vec<u8>>) -> Result<()> {
    while let Some(bytes) = rx.recv().await {
        stdin.write_all(&bytes).await?;
        stdin.flush().await?;
    }
    Ok(())
}

async fn reader_task(mut stdout: BufReader<ChildStdout>, pending: Arc<Lock<Pending>>, sink: Sink) -> Result<()> {
    let mut bytes = Vec::new();
    let mut dropped = 0u64;
    loop {
        bytes.clear();
        if (&mut stdout).take(MAX_LINE as u64).read_until(b'\n', &mut bytes).await? == 0 {
            return Err(RpcError::Unavailable);
        }
        if bytes.last() != Some(&b'\n') {
            return Err(RpcError::Protocol);
        }
        let mut frame: Value = serde_json::from_slice(&bytes).map_err(|_| RpcError::Protocol)?;
        if frame["jsonrpc"] != "2.0" {
            return Err(RpcError::Protocol);
        }
        if let Some(method) = frame.get("method") {
            if frame.get("id").is_some()
                || frame.get("result").is_some()
                || frame.get("error").is_some()
                || !frame["params"].is_object()
                || !matches!(method.as_str(), Some("inbound.trigger" | "inbound.stop" | "inbound.status"))
            {
                return Err(RpcError::Protocol);
            }
            if let Some(tx) = sink.lock().unwrap().as_ref() {
                if tx.try_send(frame).is_err() {
                    dropped += 1;
                    if dropped.is_power_of_two() {
                        tracing::warn!(dropped, "Plugin notification queue full or closed");
                    }
                }
            }
            continue;
        }
        let id = frame["id"].as_u64().ok_or(RpcError::Protocol)?;
        if frame.get("result").is_some() == frame.get("error").is_some() {
            return Err(RpcError::Protocol);
        }
        let result = if let Some(e) = frame.get("error") {
            if !e["code"].is_i64() || !e["message"].is_string() {
                return Err(RpcError::Protocol);
            }
            Err(RpcError::Remote {
                code: e["data"]["error_code"].as_str().unwrap_or_default().into(),
                message: e["message"].as_str().unwrap().into(),
            })
        } else {
            Ok(frame["result"].take())
        };
        let mut p = pending.lock().unwrap();
        if let Some(tx) = p.calls.remove(&id) {
            let _ = tx.send(result);
        } else if let Some(index) = p.late.iter().position(|n| *n == id) {
            p.late.remove(index);
        } else {
            return Err(RpcError::Protocol);
        }
    }
}

impl Duplex {
    pub(super) fn new(lease: Arc<Mutex<()>>) -> Self {
        Self {
            slot: Mutex::default(),
            lease,
            resident: Arc::default(),
            sink: Arc::default(),
            disconnected: watch::channel(0).0,
        }
    }

    pub(super) async fn close(&self) {
        if let Some(h) = self.slot.lock().await.take() {
            h.stop.send_replace(true);
            h.stop.closed().await;
        }
    }

    async fn connect(&self, host: &StdioJsonRpcHost) -> Result<Handle> {
        let lease = self.lease.clone().lock_owned().await;
        if host.closed.load(Ordering::Acquire) {
            return Err(RpcError::Unavailable);
        }
        let mut session = Session::spawn(&host.manifest, &host.data_root)?;
        let init = session.request("plugin.initialize", &host.initialize, Duration::from_secs(5)).await?;
        if init["protocol_version"] != 2 || init["plugin_id"] != host.manifest.id || !init["capabilities"].is_object() {
            return Err(RpcError::Protocol);
        }
        let stdin = session.child.stdin.take().unwrap();
        let stdout = session.output.take().unwrap();
        let (writer_tx, rx) = mpsc::channel(64);
        let (stop, mut stopping) = watch::channel(false);
        let pending = Arc::new(Lock::new(Pending { idle_since: Some(Instant::now()), ..Default::default() }));
        let handle = Handle {
            initialized: Arc::new(init),
            sequence: Arc::new(AtomicU64::new(2)),
            writer_tx,
            pending: pending.clone(),
            stop,
        };
        let sink = self.sink.clone();
        let resident = self.resident.clone();
        let disconnected = self.disconnected.clone();
        let idle = Duration::from_secs(host.manifest.runtime.idle_timeout_seconds);
        tokio::spawn(async move {
            let _lease = lease;
            let reap = async {
                let mut wait = idle;
                loop {
                    sleep(wait).await;
                    let mut p = pending.lock().unwrap();
                    wait = idle;
                    if resident.load(Ordering::Acquire) || !p.calls.is_empty() {
                        continue;
                    }
                    if let Some(since) = p.idle_since {
                        wait = idle.saturating_sub(since.elapsed());
                        if wait.is_zero() {
                            p.closed = true;
                            break;
                        }
                    }
                }
            };
            let mut pipes = tokio::task::JoinSet::new();
            pipes.spawn(reader_task(stdout, pending.clone(), sink));
            pipes.spawn(writer_task(stdin, rx));
            let outcome = tokio::select! {
                result = pipes.join_next() => result.and_then(|r|r.ok()).unwrap_or(Err(RpcError::Unavailable)),
                _ = stopping.changed() => Ok(()),
                _ = reap => Ok(()),
            };
            let error = outcome.clone().err().unwrap_or(RpcError::Unavailable);
            {
                let mut p = pending.lock().unwrap();
                p.closed = true;
                for (_, tx) in p.calls.drain() {
                    let _ = tx.send(Err(error.clone()));
                }
            }
            // Close stdin even if a write is stalled and the child is waiting for EOF.
            pipes.shutdown().await;
            disconnected.send_modify(|generation| *generation = generation.wrapping_add(1));
            if outcome.is_err() {
                let _ = session.child.kill().await;
            } else {
                session.stop().await;
            }
            drop(stopping);
        });
        Ok(handle)
    }
}

impl StdioJsonRpcHost {
    pub fn notifications(&self) -> mpsc::Receiver<Value> {
        let (tx, rx) = mpsc::channel(256);
        self.duplex.sink.lock().unwrap().replace(tx);
        rx
    }
    pub(crate) fn resident(&self, value: bool) {
        self.duplex.resident.store(value, Ordering::Release);
    }
    pub(crate) fn disconnected(&self) -> watch::Receiver<u64> {
        self.duplex.disconnected.subscribe()
    }
    pub(crate) async fn duplex_call(
        &self,
        method: &str,
        params: Value,
        budget: Duration,
        allowed: impl FnOnce(&Value) -> bool,
        spawn: bool,
    ) -> Result<(Value, Value)> {
        let handle = {
            let mut slot = self.duplex.slot.lock().await;
            if self.closed.load(Ordering::Acquire) {
                return Err(RpcError::Unavailable);
            }
            if slot.as_ref().is_none_or(|h| h.pending.lock().unwrap().closed) {
                if !spawn {
                    return Err(RpcError::Unavailable);
                }
                *slot = Some(self.duplex.connect(self).await?);
            }
            slot.as_ref().unwrap().clone()
        };
        if !allowed(&handle.initialized) {
            return Err(RpcError::Unsupported);
        }
        let id = handle.sequence.fetch_add(1, Ordering::Relaxed);
        let mut bytes = serde_json::to_vec(&json!({"jsonrpc":"2.0","id":id,"method":method,"params":params}))
            .map_err(|_| RpcError::Protocol)?;
        bytes.push(b'\n');
        if bytes.len() > MAX_LINE {
            return Err(RpcError::Protocol);
        }
        let (tx, rx) = oneshot::channel();
        {
            let mut p = handle.pending.lock().unwrap();
            if p.closed {
                return Err(RpcError::Unavailable);
            }
            p.calls.insert(id, tx);
        }
        let _registration = Registration(handle.pending.clone(), id);
        let result = timeout(budget, async {
            // When a pipe closes, the monitor sends the exact failure to every
            // registration, including requests still waiting for writer capacity.
            let _ = handle.writer_tx.send(bytes).await;
            rx.await.map_err(|_| RpcError::Unavailable)?
        })
        .await
        .map_err(|_| RpcError::Timeout)??;
        Ok((result, (*handle.initialized).clone()))
    }
}
