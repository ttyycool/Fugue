//! Hidden ConPTY owner. The server can disappear at any byte boundary.
//! Keep draining output into the ring even when no server is attached.
use super::*;
use fugue_pty::{holder::ring::Ring, PtyHandle};
use parking_lot::Mutex;
use std::{io::Read, sync::Arc};
use tokio::{
    net::windows::named_pipe::{NamedPipeServer, ServerOptions},
    sync::Notify,
    time::timeout,
};
use windows_sys::Win32::{
    Foundation::LocalFree,
    Security::{
        Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1},
        SECURITY_ATTRIBUTES,
    },
};

pub(crate) fn listen(name: &str, first: bool, shared: bool) -> io::Result<NamedPipeServer> {
    // Only the launch listener accepts concurrent connections. Per-block pipes
    // keep their single instance open across server restarts.
    let acl: Vec<_> = "D:P(A;;GA;;;OW)\0".encode_utf16().collect();
    unsafe {
        let mut descriptor = std::ptr::null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            acl.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            std::ptr::null_mut(),
        ) == 0
        {
            return Err(io::Error::last_os_error());
        }
        let mut attrs = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: descriptor,
            bInheritHandle: 0,
        };
        let result = ServerOptions::new()
            .first_pipe_instance(first)
            .max_instances(if shared { 254 } else { 1 })
            .reject_remote_clients(true)
            .create_with_security_attributes_raw(
                name,
                (&mut attrs as *mut SECURITY_ATTRIBUTES).cast(),
            );
        LocalFree(descriptor);
        result
    }
}

struct Output {
    ring: Ring,
    exited: Option<(ExitReport, Instant)>,
}
struct Host {
    meta: HolderMeta,
    output: Arc<Mutex<Output>>,
    change: Arc<Notify>,
    input: queue::Sender<Message>,
    /// Hears when the thread that holds the console let go of it (`input` was dropped).
    let_go: mpsc::Receiver<()>,
    orphan_timeout: Duration,
}

impl Host {
    fn new(spec: SpawnSpec, socket: &Path) -> Result<Self> {
        let req = spec.request;
        let mut meta = HolderMeta {
            protocol: protocol::VERSION,
            holder_version: super::super::SERVER_VERSION.into(),
            block_id: spec.block_id,
            holder_pid: std::process::id() as i32,
            child_pid: 0,
            socket: socket.to_string_lossy().into_owned(),
            created_at_ms: chrono::Utc::now().timestamp_millis(),
            command: None,
            cwd: req.cwd.to_string_lossy().into_owned(),
            cols: req.cols,
            rows: req.rows,
            extra: spec.extra,
            fingerprint: Some(
                spec.fingerprint_override
                    .unwrap_or_else(|| FINGERPRINT.into()),
            ),
        };
        let PtyHandle {
            master,
            mut writer,
            mut reader,
            mut child,
            pid,
        } = PtyHandle::spawn(req)?;
        meta.child_pid = pid;
        let output = Arc::new(Mutex::new(Output {
            ring: Ring::new(spec.ring_bytes.clamp(65536, 64 << 20)),
            exited: None,
        }));
        let change = Arc::new(Notify::new());
        let (data, wake) = (output.clone(), change.clone());
        let (eof, done) = mpsc::channel();
        thread::spawn(move || {
            let mut buf = [0u8; 65536];
            loop {
                match reader.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        data.lock().ring.push(&buf[..n]);
                        wake.notify_one();
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
            let _ = eof.send(());
        });
        let (data, wake) = (output.clone(), change.clone());
        thread::spawn(move || {
            let code = child.wait().map_or(-1, |s| s.exit_code() as i32);
            // The output pipe may stay open while the master exists. Drain
            // the trailing writes before publishing the terminal exit.
            let _ = done.recv_timeout(Duration::from_millis(200));
            let mut state = data.lock();
            state.exited = Some((
                ExitReport {
                    code,
                    signal: None,
                    at_seq: state.ring.end(),
                    unknown: false,
                },
                Instant::now(),
            ));
            wake.notify_one();
        });
        let (input, mut commands) = queue::channel::<Message>(256);
        let (told, let_go) = mpsc::channel();
        thread::spawn(move || {
            while let Some(msg) = commands.blocking_recv() {
                match msg.kind {
                    kind::INPUT => {
                        if writer.write_all(&msg.payload).is_err() {
                            break;
                        }
                    }
                    kind::RESIZE => {
                        if let Ok([cols, rows, pixel_width, pixel_height]) =
                            msg.parse_json::<[u16; 4]>()
                        {
                            let _ = master.resize(portable_pty::PtySize {
                                cols,
                                rows,
                                pixel_width,
                                pixel_height,
                            });
                        }
                    }
                    _ => break,
                }
            }
            drop(writer);
            drop(master);
            let _ = told.send(());
        });
        Ok(Self {
            meta,
            output,
            change,
            input,
            let_go,
            orphan_timeout: Duration::from_millis(spec.orphan_timeout_ms),
        })
    }

    fn welcome(&self, hello: Hello) -> Result<Welcome> {
        let version = protocol::negotiate(
            hello.min_version,
            hello.max_version,
            protocol::MIN_VERSION,
            protocol::VERSION,
        )
        .context("holder protocol mismatch")?;
        let state = self.output.lock();
        Ok(Welcome {
            version,
            holder_pid: self.meta.holder_pid,
            child_pid: self.meta.child_pid,
            block_id: self.meta.block_id.clone(),
            start_seq: state.ring.start(),
            end_seq: state.ring.end(),
            exit: state.exited.as_ref().map(|x| x.0.clone()),
            created_at_ms: self.meta.created_at_ms,
            holder_version: self.meta.holder_version.clone(),
            master_eof: state.exited.is_some(),
            holder_build: None,
            holder_revision: None,
            adopted: false,
            holder_fingerprint: self.meta.fingerprint.clone(),
        })
    }

    async fn serve(&self, pipe: &mut NamedPipeServer) -> Result<bool> {
        let mut buf = Vec::with_capacity(65536);
        let mut seq = timeout(Duration::from_secs(5), async {
            let hello = receive(pipe, &mut buf).await?;
            ensure!(hello.kind == kind::HELLO, "expected hello");
            let welcome = self.welcome(hello.parse_json()?)?;
            pipe.write_all(&Message::json(kind::WELCOME, &welcome).encode())
                .await?;
            let resume = receive(pipe, &mut buf).await?;
            ensure!(resume.kind == kind::RESUME, "expected resume");
            Ok::<_, anyhow::Error>(resume.parse_json::<Resume>()?.from_seq)
        })
        .await??;
        let (mut reader, mut writer) = tokio::io::split(pipe);
        let read = async {
            loop {
                let m = receive(&mut reader, &mut buf).await?;
                match m.kind {
                    kind::INPUT | kind::RESIZE => self
                        .input
                        .send(m)
                        .await
                        .map_err(|_| io::Error::from(io::ErrorKind::BrokenPipe))?,
                    kind::DETACH => return Ok(false),
                    kind::HANGUP => return Ok(true),
                    kind::EXIT_ACK if self.output.lock().exited.is_some() => return Ok(true),
                    _ => anyhow::bail!("invalid control message"),
                }
            }
        };
        let write = async {
            let mut bytes = Vec::with_capacity(65536);
            loop {
                bytes.clear();
                let (start, exit) = {
                    let state = self.output.lock();
                    (
                        state.ring.copy_from(seq, 65536, &mut bytes),
                        state.exited.as_ref().map(|x| x.0.clone()),
                    )
                };
                if !bytes.is_empty() {
                    writer
                        .write_all(&Message::output(start, &bytes).encode())
                        .await?;
                    seq = start + bytes.len() as u64;
                } else if let Some(report) = exit {
                    writer
                        .write_all(&Message::json(kind::EXIT, &report).encode())
                        .await?;
                    return std::future::pending::<Result<bool>>().await;
                } else {
                    self.change.notified().await
                }
            }
        };
        tokio::select! {r=read=>r,r=write=>r}
    }
}

async fn start() -> Result<()> {
    let socket = PathBuf::from(std::env::args_os().nth(2).context("missing socket")?);
    let spec: SpawnSpec =
        serde_json::from_reader(io::stdin().lock().take(protocol::MAX_PAYLOAD as u64))?;
    worker(socket, spec, None).await
}

pub(super) async fn worker(
    socket: PathBuf,
    spec: SpawnSpec,
    ready: Option<tokio::sync::oneshot::Sender<()>>,
) -> Result<()> {
    let name = pipe_name(&spec.block_id, std::process::id() as i32)?;
    let mut pipe = listen(&name, true, false)?;
    let orphan = spec.hang_up_when_orphaned;
    let host = Host::new(spec, &socket)?;
    let path = meta_path(&socket);
    let tmp = path.with_extension("writing");
    fs::write(&tmp, serde_json::to_vec(&host.meta)?)?;
    fs::rename(tmp, &path)?;
    if let Some(ready) = ready {
        if ready.send(()).is_err() {
            let _ = fs::remove_file(&path);
            anyhow::bail!("launcher disconnected before terminal startup");
        }
    }
    let mut first = true;
    loop {
        if let Ok(result) = timeout(Duration::from_secs(1), pipe.connect()).await {
            result?;
        } else {
            if first && chrono::Utc::now().timestamp_millis() - host.meta.created_at_ms > 15000 {
                break;
            }
            if host
                .output
                .lock()
                .exited
                .as_ref()
                .is_some_and(|x| x.1.elapsed() >= host.orphan_timeout)
            {
                break;
            }
            continue;
        }
        let outcome = host.serve(&mut pipe).await;
        let _ = pipe.disconnect();
        match outcome {
            Ok(true) => break,
            Ok(false) => first = false,
            Err(_) if orphan => break,
            Err(_) => first = false,
        }
    }
    let _ = fs::remove_file(path);
    // Let go of the console before this process ends: one that was closed before it was told where
    // the cursor is gets its answer that way, and would stay behind without it.
    drop(host.input);
    let _ = host.let_go.recv_timeout(Duration::from_secs(1));
    Ok(())
}

pub fn run() -> i32 {
    match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) if rt.block_on(start()).is_ok() => 0,
        _ => 1,
    }
}
