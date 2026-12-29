//! A ConPTY is owned for life by its creating process. Keep that process
//! separate from the restartable server. Only ordered commands and sequenced
//! output cross the per-block local pipe. The existing handoff owns layout,
//! screen snapshots and the byte offset at which the next server resumes.
mod host;
use anyhow::{ensure, Context, Result};
pub(super) use fugue_pty::holder::{
    protocol, socket_path, ExitReport, Hello, HolderMeta, Welcome, FINGERPRINT,
};
use fugue_pty::{
    holder::{meta_path, Message},
    SpawnRequest,
};
pub use host::run;
use protocol::{kind, Resume, SpawnSpec};
use std::{
    fs,
    io::{self, Write},
    os::windows::{io::AsRawHandle, process::CommandExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc,
    thread,
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::windows::named_pipe::ClientOptions,
    sync::mpsc as queue,
};
use windows_sys::Win32::{
    Foundation::CloseHandle,
    System::{
        Pipes::GetNamedPipeServerProcessId,
        Threading::{OpenProcess, WaitForSingleObject, PROCESS_SYNCHRONIZE},
    },
};

pub(super) struct SpawnOptions<'a> {
    pub exe: &'a Path,
    pub socket: &'a Path,
    pub block_id: &'a str,
    pub request: SpawnRequest,
    pub ring_bytes: usize,
    pub orphan_timeout: Duration,
    pub extra: serde_json::Value,
    pub server_version: &'a str,
    pub cap_version: Option<u32>,
    pub hang_up_when_orphaned: bool,
    pub fingerprint_override: Option<String>,
}

pub(super) struct FoundHolder {
    pub meta: HolderMeta,
    pub link: Result<HolderLink>,
}
pub(crate) struct HolderLink {
    pub welcome: Welcome,
    pub socket: PathBuf,
    writer: HolderWriter,
    reader: HolderReader,
}
#[derive(Clone)]
pub(crate) struct HolderWriter(queue::Sender<Message>);
pub(crate) struct HolderReader(queue::Receiver<Message>);

/// Nothing moves the program a holder runs from aside on Windows, so its code alone says whether it
/// is outdated.
pub(super) fn displaced(_pid: i32, _exe: &Path) -> bool {
    false
}

pub(super) fn process_alive(pid: i32) -> bool {
    if pid <= 0 {
        return false;
    }
    unsafe {
        let process = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid as u32);
        if process.is_null() {
            return false;
        }
        let alive = WaitForSingleObject(process, 0) == windows_sys::Win32::Foundation::WAIT_TIMEOUT;
        CloseHandle(process);
        alive
    }
}

fn pipe_name(block: &str, pid: i32) -> Result<String> {
    let id = uuid::Uuid::parse_str(
        block
            .strip_prefix("block:")
            .context("missing block prefix")?,
    )?;
    Ok(format!(r"\\.\pipe\fugue-pty-{id}-{pid}"))
}

// Keep partial frames across select! cancellation. read_exact on the header
// would lose the prefix when input and output arrive at the same time.
async fn receive<R: AsyncRead + Unpin>(r: &mut R, pending: &mut Vec<u8>) -> io::Result<Message> {
    loop {
        if let Some(msg) = protocol::take_message(pending)? {
            return Ok(msg);
        }
        if r.read_buf(pending).await? == 0 {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
    }
}
impl HolderWriter {
    fn send(&self, msg: Message) -> io::Result<()> {
        // Backpressure for large pastes. The pipe runs on a separate thread.
        // A full queue must not silently discard a hangup or an input frame.
        let mut pending = msg;
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            match self.0.try_send(pending) {
                Ok(()) => return Ok(()),
                Err(queue::error::TrySendError::Closed(_)) => {
                    return Err(io::ErrorKind::BrokenPipe.into())
                }
                Err(queue::error::TrySendError::Full(m)) => pending = m,
            }
            if Instant::now() >= deadline {
                return Err(io::ErrorKind::TimedOut.into());
            }
            thread::sleep(Duration::from_millis(1));
        }
    }
    pub fn exit_ack(&self) -> io::Result<()> {
        self.send(Message::empty(kind::EXIT_ACK))
    }
    pub fn detach(&self) -> io::Result<()> {
        self.send(Message::empty(kind::DETACH))
    }
    pub fn hangup(&self) -> io::Result<()> {
        self.send(Message::empty(kind::HANGUP))
    }
    pub fn resize(&self, s: portable_pty::PtySize) -> io::Result<()> {
        self.send(Message::json(
            kind::RESIZE,
            &[s.cols, s.rows, s.pixel_width, s.pixel_height],
        ))
    }
}
impl Write for HolderWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = buf.len().min(64 << 10);
        self.send(Message::new(kind::INPUT, buf[..n].to_vec()))?;
        Ok(n)
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
impl HolderReader {
    pub fn next(&mut self) -> io::Result<Option<Message>> {
        // Only the dedicated pty-holder reader thread waits synchronously.
        Ok(self.0.blocking_recv())
    }
}

// Both directions run on one runtime thread. Waiting synchronously for a
// slow VT consumer here also stops input, resize and detach from reaching
// ConPTY. Keep the output queue bounded, but yield while it is full.
async fn relay(
    pipe: impl AsyncRead + AsyncWrite + Unpin,
    mut pending: Vec<u8>,
    output: queue::Sender<Message>,
    mut commands: queue::Receiver<Message>,
) {
    let (mut reader, mut writer) = tokio::io::split(pipe);
    let read = async {
        while let Ok(m) = receive(&mut reader, &mut pending).await {
            if output.send(m).await.is_err() {
                break;
            }
        }
    };
    let write = async {
        while let Some(m) = commands.recv().await {
            if writer.write_all(&m.encode()).await.is_err() {
                break;
            }
        }
    };
    tokio::select! { _ = read => {}, _ = write => {} }
}

impl HolderLink {
    // RESUME must be the first command after WELCOME. On reattachment the
    // existing block can receive keys and resizes as soon as it gets a writer.
    pub(super) fn resume(self, from_seq: u64) -> io::Result<(Welcome, HolderWriter, HolderReader)> {
        self.writer.send(Message::json(kind::RESUME, &Resume { from_seq }))?;
        Ok((self.welcome, self.writer, self.reader))
    }
    pub fn attach(socket: &Path, hello: &Hello, timeout: Duration) -> Result<Self> {
        let meta: HolderMeta = serde_json::from_slice(&fs::read(meta_path(socket))?)?;
        let name = pipe_name(&meta.block_id, meta.holder_pid)?;
        let hello = hello.clone();
        let (ready, wait) = mpsc::sync_channel(1);
        let (tx, commands) = queue::channel(256);
        let (output, rx) = queue::channel(32);
        thread::Builder::new()
            .name("conpty-link".into())
            .spawn(move || {
                let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                else {
                    return;
                };
                rt.block_on(async move {
                    let mut pending = Vec::with_capacity(65536);
                    let connected = tokio::time::timeout(timeout, async {
                        let mut pipe = loop {
                            match ClientOptions::new().open(&name) {
                                Ok(p) => break p,
                                Err(e) if e.raw_os_error() == Some(231) => {
                                    tokio::time::sleep(Duration::from_millis(20)).await
                                }
                                Err(e) => return Err(e.into()),
                            }
                        };
                        let mut pid = 0;
                        ensure!(
                            unsafe { GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid) }
                                != 0
                                && pid == meta.holder_pid as u32,
                            "unexpected ConPTY host"
                        );
                        pipe.write_all(&Message::json(kind::HELLO, &hello).encode())
                            .await?;
                        let msg = receive(&mut pipe, &mut pending).await?;
                        ensure!(msg.kind == kind::WELCOME, "holder refused this protocol");
                        let w: Welcome = msg.parse_json()?;
                        ensure!(
                            w.block_id == meta.block_id
                                && w.child_pid == meta.child_pid
                                && w.holder_pid == meta.holder_pid
                                && (hello.min_version..=hello.max_version).contains(&w.version),
                            "mismatched holder"
                        );
                        Ok::<_, anyhow::Error>((pipe, w))
                    })
                    .await;
                    let (pipe, w) = match connected {
                        Ok(Ok(value)) => value,
                        Ok(Err(e)) => {
                            let _ = ready.send(Err(e));
                            return;
                        }
                        Err(_) => return,
                    };
                    if ready.send(Ok(w)).is_err() {
                        return;
                    }
                    relay(pipe, pending, output, commands).await;
                });
            })?;
        let welcome = wait.recv_timeout(timeout + Duration::from_millis(100))??;
        Ok(Self {
            welcome,
            socket: socket.into(),
            writer: HolderWriter(tx),
            reader: HolderReader(rx),
        })
    }
}

pub(super) fn spawn_holder(o: SpawnOptions<'_>) -> Result<HolderLink> {
    let hello = Hello::current(o.server_version);
    let spec = SpawnSpec {
        min_version: hello.min_version,
        max_version: hello.max_version,
        server_pid: hello.server_pid,
        server_version: hello.server_version.clone(),
        block_id: o.block_id.into(),
        request: o.request,
        ring_bytes: o.ring_bytes,
        orphan_timeout_ms: o.orphan_timeout.as_millis() as u64,
        extra: o.extra,
        cap_version: o.cap_version,
        hang_up_when_orphaned: o.hang_up_when_orphaned,
        fingerprint_override: o.fingerprint_override,
    };
    let bytes = serde_json::to_vec(&spec)?;
    let mut child = Command::new(o.exe)
        .arg("pty-holder")
        .arg(o.socket)
        .creation_flags(0x08000000)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    let mut attach = || -> Result<HolderLink> {
        child
            .stdin
            .take()
            .context("holder stdin")?
            .write_all(&bytes)?;
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            ensure!(
                child.try_wait()?.is_none(),
                "ConPTY host exited before startup"
            );
            if fs::read(meta_path(o.socket))
                .ok()
                .and_then(|b| serde_json::from_slice::<HolderMeta>(&b).ok())
                .is_some_and(|m| m.holder_pid == child.id() as i32)
            {
                return HolderLink::attach(o.socket, &hello, Duration::from_secs(3));
            }
            ensure!(Instant::now() < deadline, "ConPTY host startup timed out");
            thread::sleep(Duration::from_millis(10));
        }
    };
    let result = attach();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

pub(super) fn scan(dir: &Path, hello: &Hello, timeout: Duration) -> Vec<FoundHolder> {
    let Ok(files) = fs::read_dir(dir) else {
        return Vec::new();
    };
    files
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            if path.extension()?.to_str()? != "json" {
                return None;
            }
            let meta: HolderMeta = serde_json::from_slice(&fs::read(&path).ok()?).ok()?;
            let socket = socket_path(dir, &meta.block_id);
            if meta_path(&socket) != path {
                return None;
            }
            if !process_alive(meta.holder_pid) {
                let _ = fs::remove_file(path);
                return None;
            }
            let link = HolderLink::attach(&socket, hello, timeout);
            Some(FoundHolder { meta, link })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipe_address_is_local_and_scoped_to_block_and_owner_process() {
        let id = format!("block:{}", uuid::Uuid::new_v4());
        assert!(pipe_name(&id, 40)
            .unwrap()
            .starts_with(r"\\.\pipe\fugue-pty-"));
        assert_ne!(pipe_name(&id, 40).unwrap(), pipe_name(&id, 41).unwrap());
        assert!(pipe_name("block:../invalid", 40).is_err());
        assert!(process_alive(std::process::id() as i32));
        assert!(!process_alive(0));
    }

    #[tokio::test]
    async fn partial_header_survives_a_concurrent_resize() {
        let (mut a, mut b) = tokio::io::duplex(1024);
        let output = Message::output(918, b"kept");
        let bytes = output.encode();
        a.write_all(&bytes[..5]).await.unwrap();
        let mut pending = Vec::new();
        assert!(
            tokio::time::timeout(Duration::from_millis(20), receive(&mut b, &mut pending))
                .await
                .is_err()
        );
        assert_eq!(pending.len(), 5);
        a.write_all(&bytes[5..]).await.unwrap();
        a.write_all(&Message::empty(kind::DETACH).encode())
            .await
            .unwrap();
        assert_eq!(receive(&mut b, &mut pending).await.unwrap(), output);
        assert_eq!(
            receive(&mut b, &mut pending).await.unwrap().kind,
            kind::DETACH
        );
    }

    #[tokio::test]
    async fn paused_output_consumer_does_not_block_commands_or_lose_frames() {
        let (mut host, pipe) = tokio::io::duplex(1024);
        let (output, mut frames) = queue::channel(1);
        let (input, commands) = queue::channel(4);
        let first = Message::output(1, b"first");
        let second = Message::output(6, b"second");
        // WELCOME and the start of the next frame may share a pipe read.
        let mut pending = first.encode();
        pending.extend(second.encode());
        let task = tokio::spawn(relay(pipe, pending, output, commands));
        tokio::time::timeout(Duration::from_secs(2), async {
            while frames.is_empty() {
                tokio::task::yield_now().await;
            }
            let mut buf = Vec::new();
            for command in [
                Message::new(kind::INPUT, b"j".to_vec()),
                Message::json(kind::RESIZE, &[100, 40, 900, 800]),
            ] {
                input.send(command.clone()).await.unwrap();
                assert_eq!(receive(&mut host, &mut buf).await.unwrap(), command);
            }
            assert_eq!(frames.recv().await, Some(first));
            assert_eq!(frames.recv().await, Some(second));
            host.write_all(&Message::output(12, b"more").encode())
                .await
                .unwrap();
            host.write_all(&Message::output(16, b"again").encode())
                .await
                .unwrap();
            while frames.is_empty() {
                tokio::task::yield_now().await;
            }
            input.send(Message::empty(kind::DETACH)).await.unwrap();
            drop(input);
            assert_eq!(
                receive(&mut host, &mut buf).await.unwrap().kind,
                kind::DETACH
            );
            task.await.unwrap();
        })
        .await
        .expect("holder control stalled behind terminal output");
    }

    fn reconnect(tx: queue::Sender<Message>) -> super::super::holders::Attach {
        super::super::holders::Attach {
            link: HolderLink {
                socket: PathBuf::new(),
                welcome: serde_json::from_value(serde_json::json!({
                    "version": protocol::VERSION, "holder_pid": 5, "child_pid": 6,
                    "block_id": "block:fixture", "start_seq": 10, "end_seq": 80
                })).unwrap(),
                writer: HolderWriter(tx),
                reader: HolderReader(queue::channel(1).1),
            },
            resume_from: 34,
            catchup_end: 0,
            replay: false,
        }
    }

    #[test]
    fn failed_resume_does_not_publish_a_writer() {
        let (tx, rx) = queue::channel(1);
        drop(rx);
        assert!(reconnect(tx).open().is_err());
    }

    #[test]
    fn input_resize_then_handoff_keeps_order() {
        let (tx, mut rx) = queue::channel(8);
        let (mut parts, _start) = reconnect(tx).open().unwrap();
        // Exercise both handles before the reader thread starts.
        parts.writer.write_all(b"abc").unwrap();
        parts.master
            .resize(portable_pty::PtySize {
                cols: 90,
                rows: 25,
                pixel_width: 720,
                pixel_height: 500,
            })
            .unwrap();
        parts.master.detach().unwrap();
        let first = rx.try_recv().unwrap();
        assert_eq!(first.kind, kind::RESUME);
        assert_eq!(first.parse_json::<Resume>().unwrap().from_seq, 34);
        assert_eq!(
            rx.try_recv().unwrap(),
            Message::new(kind::INPUT, b"abc".to_vec())
        );
        assert_eq!(
            rx.try_recv().unwrap().parse_json::<[u16; 4]>().unwrap(),
            [90, 25, 720, 500]
        );
        assert_eq!(rx.try_recv().unwrap().kind, kind::DETACH);
    }
}
