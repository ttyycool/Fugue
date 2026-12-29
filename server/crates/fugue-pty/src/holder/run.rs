//! The shared PTY host runs one independent holder per terminal. Each holder reads its
//! spawn spec, binds its own socket (for the servers after this one), starts the program,
//! writes its metadata file and answers `Welcome` with the master descriptor. From then on it:
//!
//! - reads the master and keeps the last `ring_bytes` of output, numbered from the start;
//! - streams output from the sequence number its server asked for, never reading further ahead
//!   of what it could send than [`MAX_UNSENT`] (so a slow server slows the program, as it did when
//!   the server read the PTY itself); with no server it reads freely and the ring keeps the end;
//! - reaps the program and reports its exit (after the output read up to then) to every server
//!   that attaches, until one acknowledges it;
//! - takes a newer server's `Hello` over the connection it had (the old server is gone or going);
//! - exits once the program has exited, a server took the exit and the terminal has no writer
//!   left; when told to hang up (SIGHUP to the program, SIGKILL after [`HANGUP_GRACE`]); or when
//!   its program has exited and no server has come for `orphan_timeout_ms`;
//! - hands everything over to a successor holder that asks (`Takeover`, protocol 2) and exits
//!   without touching the program, which the successor's copy of the master keeps from a hangup.
//!
//! A successor (started with `Adopt` instead of `Spawn`) is not its program's parent: it watches
//! the program with kqueue's `NOTE_EXIT` (macOS) or a pidfd (Linux; polling `kill(pid, 0)` where
//! there is none), and the end of the master as a backstop, and reports an exit whose code it
//! cannot know as `unknown` (code -1). An exit the old holder reaped during the handover is
//! passed on with its code.

use super::protocol::{
    self, kind, AdoptSpec, ExitReport, HandoverState, HolderMeta, Message, SpawnFailed, SpawnSpec, Takeover, Welcome,
};
use super::ring::Ring;
use super::watch::ExitWatch;
use crate::burst::BurstReader;
use crate::pty::SpawnedPty;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// The subcommand of the server binary that runs a holder.
pub const SUBCOMMAND: &str = "pty-holder";
/// The first terminal's connection, passed by the spawning server.
pub const SPAWN_FD: RawFd = 3;
/// How much output a holder reads ahead of what its server has taken.
pub const MAX_UNSENT: u64 = 256 * 1024;
/// How long a hung-up program has between SIGHUP and SIGKILL (what closing a terminal always gave).
pub const HANGUP_GRACE: Duration = Duration::from_millis(200);
/// How long a holder waits for its program to go after SIGKILL.
const KILL_WAIT: Duration = Duration::from_secs(2);
/// How long the spawn spec may take to arrive.
const SPEC_TIMEOUT: Duration = Duration::from_secs(10);
/// The most queued for one connection before output waits for it to drain.
const OUT_HIGH_WATER: usize = 64 * 1024;
/// At most this many connections may be waiting to say `Hello`.
const MAX_PENDING: usize = 8;
/// How long a handover may take before the holder carries on by itself.
const HANDOVER_TIMEOUT: Duration = Duration::from_secs(15);

/// Which build of the server binary this holder runs (read from its bundle by the caller).
#[derive(Debug, Clone, Default)]
pub struct HolderIdentity {
    pub build: Option<String>,
    pub revision: Option<String>,
}

/// Runs a holder; `args` follow the subcommand. Returns the process's exit code.
pub fn main(args: &[String], identity: HolderIdentity, keeper: super::Keeper) -> i32 {
    let mut socket = None;
    let mut block = String::new();
    let mut shared = false;
    let mut it = args.iter();
    while let Some(arg) = it.next() {
        match arg.as_str() {
            "--socket" => socket = it.next().map(PathBuf::from),
            "--shared" => shared = true,
            "--block" => block = it.next().cloned().unwrap_or_default(),
            _ => {}
        }
    }
    let Some(socket) = socket else {
        eprintln!("fugue pty-holder: --socket is required");
        return 2;
    };
    // Its own session with no controlling terminal, out of the server's process group (the
    // spawner asks for that on macOS; this covers the platforms where it cannot).
    unsafe {
        if libc::getsid(0) != libc::getpid() {
            libc::setsid();
        }
    }
    close_inherited_descriptors();
    let _ = std::env::set_current_dir("/");
    protocol::set_cloexec(SPAWN_FD);
    // SAFETY: descriptor 3 is the socket pair the server gave this process (and nothing else).
    let channel = unsafe { UnixStream::from_raw_fd(SPAWN_FD) };
    if shared {
        if let Err(err) = super::host::serve(channel, &socket, identity, keeper) {
            log("host", &format!("could not serve {}: {err}", socket.display()));
            return 1;
        }
        return 0;
    }
    // Older servers can still launch this binary with a dedicated block and socket.
    match Holder::start(channel, socket, Some(&block), identity) {
        Ok(holder) => holder.run(),
        Err(err) => {
            log(&block, &format!("could not start: {err}"));
            1
        }
    }
}

fn log(block: &str, line: &str) {
    let now = chrono_like_now();
    eprintln!("{now} pty-holder[{}] {block}: {line}", std::process::id());
}

fn chrono_like_now() -> String {
    let ms = now_ms();
    format!("{}.{:03}", ms / 1000, ms % 1000)
}

pub(crate) fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Closes every descriptor but 0, 1, 2 and [`SPAWN_FD`]: nothing of the server's stays open here
/// (macOS's spawner closes them already; elsewhere one without close-on-exec could slip through).
fn close_inherited_descriptors() {
    let Ok(entries) = std::fs::read_dir("/dev/fd") else { return };
    let fds: Vec<RawFd> = entries
        .filter_map(|e| e.ok()?.file_name().to_str()?.parse().ok())
        .filter(|fd| *fd > SPAWN_FD)
        .collect();
    for fd in fds {
        unsafe { libc::close(fd) };
    }
}

struct Conn {
    stream: UnixStream,
    inbuf: Vec<u8>,
    out: Vec<u8>,
    version: u32,
    /// The server said where to stream from.
    resumed: bool,
    /// The next byte to queue.
    send_seq: u64,
    exit_sent: bool,
}

impl Conn {
    fn new(stream: UnixStream) -> io::Result<Self> {
        protocol::set_nonblocking(stream.as_raw_fd(), true)?;
        protocol::no_sigpipe(stream.as_raw_fd());
        Ok(Self { stream, inbuf: Vec::new(), out: Vec::new(), version: 0, resumed: false, send_seq: 0, exit_sent: false })
    }

    /// Reads what has come. Err at the end of the stream or on an error.
    fn read_in(&mut self) -> io::Result<()> {
        let mut chunk = [0u8; 4096];
        loop {
            match (&self.stream).read(&mut chunk) {
                Ok(0) => return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "server closed")),
                Ok(n) => self.inbuf.extend_from_slice(&chunk[..n]),
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => return Ok(()),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    }

    /// Writes what it can of the queue.
    fn flush(&mut self) -> io::Result<()> {
        while !self.out.is_empty() {
            let n = unsafe {
                libc::send(self.stream.as_raw_fd(), self.out.as_ptr().cast(), self.out.len(), protocol::send_flags())
            };
            if n < 0 {
                let err = io::Error::last_os_error();
                match err.kind() {
                    io::ErrorKind::WouldBlock => return Ok(()),
                    io::ErrorKind::Interrupted => continue,
                    _ => return Err(err),
                }
            }
            self.out.drain(..n as usize);
        }
        Ok(())
    }
}

struct Hangup {
    kill_at: Instant,
    give_up_at: Option<Instant>,
}

/// A master coming from a live predecessor or from the server's surviving copy.
struct Transfer {
    master: OwnedFd,
    state: HandoverState,
    ring: Vec<u8>,
    previous: Option<(UnixStream, Vec<u8>)>,
}

pub(super) struct Holder {
    block_id: String,
    created_at_ms: i64,
    socket_path: PathBuf,
    meta_path: PathBuf,
    /// None while handing over (the successor binds the path).
    listener: Option<UnixListener>,
    /// What holds the master open (and the child's handle) for as long as the holder runs.
    _keep: Vec<Box<dyn std::any::Any + Send>>,
    master_fd: RawFd,
    reader: BurstReader<Box<dyn Read + Send>>,
    child_pid: i32,
    child_pgid: i32,
    identity: HolderIdentity,
    /// Took over from an earlier holder: the program is not this process's child.
    adopted: bool,
    /// Handing over to a successor since then.
    handing_over: Option<Instant>,
    /// The successor runs: exit without touching the program or the files.
    handed_over: bool,
    ring_bytes: usize,
    meta: HolderMeta,
    /// The holder code's fingerprint it reports (`super::FINGERPRINT`, or a test's override).
    fingerprint: String,
    wait_rx: Option<ExitWatch>,
    ring: Ring,
    active: Option<Conn>,
    pending: Vec<Conn>,
    exit: Option<ExitReport>,
    exit_acked: bool,
    master_eof: bool,
    orphan_timeout: Duration,
    orphan_since: Option<Instant>,
    hangup: Option<Hangup>,
    /// The newest protocol version this holder speaks.
    max_version: u32,
    /// Hang up when the server goes away without detaching (`SpawnSpec::hang_up_when_orphaned`).
    hang_up_when_orphaned: bool,
}

impl Holder {
    pub(super) fn start(channel: UnixStream, socket: PathBuf, block_arg: Option<&str>, identity: HolderIdentity) -> io::Result<Self> {
        protocol::set_read_timeout(&channel, Some(SPEC_TIMEOUT));
        let mut pending = Vec::new();
        let mut fds = Vec::new();
        let message = protocol::read_message(channel.as_raw_fd(), &mut pending, &mut fds)?
            .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "no spawn spec"))?;
        // For a shared host, the server only names a block. Its endpoint must be in
        // this host's own private directory, including when taking over another holder.
        let path_for = |id: &str| match block_arg {
            Some(_) => socket.clone(),
            None => super::socket_path(&socket, id),
        };
        if message.kind == kind::RECOVER && block_arg.is_none() {
            let state: HandoverState = message.parse_json()?;
            let master = fds.pop().ok_or_else(|| io::Error::other("recovery needs a PTY master"))?;
            let socket_path = path_for(&state.block_id);
            if state.child_pid <= 1 || state.meta.child_pid != state.child_pid || state.meta.block_id != state.block_id
                || Path::new(&state.meta.socket) != socket_path || unsafe { libc::isatty(master.as_raw_fd()) } != 1
                || UnixStream::connect(&socket_path).is_ok()
            {
                return Err(io::Error::other("invalid terminal recovery"));
            }
            protocol::set_read_timeout(&channel, None);
            let transfer = Transfer { master, state, ring: Vec::new(), previous: None };
            return Self::from_master(channel, socket_path, identity, protocol::VERSION, transfer);
        }
        if message.kind == kind::ADOPT {
            let spec: AdoptSpec = message.parse_json()?;
            let socket_path = path_for(&spec.block_id);
            if block_arg.is_none() && Path::new(&spec.from_socket) != socket_path {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "unexpected adoption path"));
            }
            protocol::set_read_timeout(&channel, None);
            return Self::adopt(channel, socket_path, spec, identity);
        }
        if message.kind != kind::SPAWN {
            return Err(io::Error::new(io::ErrorKind::InvalidData, format!("expected a spawn spec, got kind {}", message.kind)));
        }
        let spec: SpawnSpec = message.parse_json()?;
        protocol::set_read_timeout(&channel, None);
        let fail = |error: String| {
            let _ = protocol::write_all(channel.as_raw_fd(), &Message::json(kind::SPAWN_FAILED, &SpawnFailed { error: error.clone() }).encode());
            io::Error::other(error)
        };
        let max_version = spec.cap_version.map_or(protocol::VERSION, |cap| cap.clamp(protocol::MIN_VERSION, protocol::VERSION));
        let Some(version) = protocol::negotiate(spec.min_version, spec.max_version, protocol::MIN_VERSION, max_version) else {
            return Err(fail(format!(
                "no holder protocol version in common: server {}..={}, holder {}..={}",
                spec.min_version,
                spec.max_version,
                protocol::MIN_VERSION,
                max_version
            )));
        };
        let block_id = if spec.block_id.is_empty() { block_arg.unwrap_or_default().to_string() } else { spec.block_id.clone() };

        // openpty on macOS can race when several workers allocate the slave at
        // once. Serialize only terminal creation, never their I/O or reattachment.
        static OPEN: std::sync::Mutex<()> = std::sync::Mutex::new(());
        let opening = OPEN.lock().unwrap_or_else(|e| e.into_inner());
        let socket_path = path_for(&block_id);
        if block_arg.is_none() && UnixStream::connect(&socket_path).is_ok() {
            return Err(fail("a terminal already owns this socket".into()));
        }
        let _ = std::fs::remove_file(&socket_path);
        let listener = UnixListener::bind(&socket_path).map_err(|e| fail(format!("bind {}: {e}", socket_path.display())))?;
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&socket_path, std::fs::Permissions::from_mode(0o600));
        }
        listener.set_nonblocking(true)?;

        let handle = match SpawnedPty::spawn(spec.request.clone()) {
            Ok(h) => h,
            Err(err) => {
                let _ = std::fs::remove_file(&socket_path);
                return Err(fail(err.to_string()));
            }
        };
        drop(opening);
        let SpawnedPty { master, reader, child, pid } = handle;
        let wait_rx = Some(ExitWatch::new(pid, false)?);
        let master_fd = master.as_raw_fd().ok_or_else(|| fail("no master descriptor".into()))?;

        let created_at_ms = now_ms();
        let meta_path = socket_path.with_extension("json");
        let meta = HolderMeta {
            protocol: max_version,
            holder_version: env!("CARGO_PKG_VERSION").to_string(),
            block_id: block_id.clone(),
            holder_pid: std::process::id() as i32,
            child_pid: pid,
            socket: socket_path.to_string_lossy().into_owned(),
            created_at_ms,
            command: spec.request.command.clone(),
            cwd: spec.request.cwd.to_string_lossy().into_owned(),
            cols: spec.request.cols,
            rows: spec.request.rows,
            extra: spec.extra.clone(),
            fingerprint: Some(spec.fingerprint_override.clone().unwrap_or_else(|| super::FINGERPRINT.to_string())),
        };
        write_atomically(&meta_path, &serde_json::to_vec_pretty(&meta).unwrap_or_default())?;

        let mut holder = Self {
            block_id,
            created_at_ms,
            socket_path,
            meta_path,
            listener: Some(listener),
            _keep: vec![Box::new(SendBox(master)), Box::new(SendBox(child))],
            master_fd,
            reader: BurstReader::new(reader, Some(master_fd)),
            child_pid: pid,
            child_pgid: pid,
            identity,
            adopted: false,
            handing_over: None,
            handed_over: false,
            ring_bytes: spec.ring_bytes.max(4096),
            fingerprint: meta.fingerprint.clone().unwrap_or_default(),
            meta: meta.clone(),
            wait_rx,
            ring: Ring::new(spec.ring_bytes.max(4096)),
            active: None,
            pending: Vec::new(),
            exit: None,
            exit_acked: false,
            master_eof: false,
            orphan_timeout: Duration::from_millis(spec.orphan_timeout_ms.max(1)),
            orphan_since: None,
            hangup: None,
            max_version,
            hang_up_when_orphaned: spec.hang_up_when_orphaned,
        };
        let mut conn = Conn::new(channel)?;
        conn.version = version;
        holder.welcome(&mut conn)?;
        holder.active = Some(conn);
        log(&holder.block_id, &format!("started pid {pid} (protocol {version})"));
        Ok(holder)
    }

    fn welcome_payload(&self, version: u32) -> Welcome {
        Welcome {
            version,
            holder_pid: std::process::id() as i32,
            child_pid: self.child_pid,
            block_id: self.block_id.clone(),
            start_seq: self.ring.start(),
            end_seq: self.ring.end(),
            exit: self.exit.clone(),
            created_at_ms: self.created_at_ms,
            holder_version: env!("CARGO_PKG_VERSION").to_string(),
            master_eof: self.master_eof,
            holder_build: self.identity.build.clone(),
            holder_revision: self.identity.revision.clone(),
            adopted: self.adopted,
            holder_fingerprint: Some(self.fingerprint.clone()),
        }
    }

    /// Takes over the program of the holder at `spec.from_socket` (protocol 2), then welcomes
    /// the server on `channel` as a spawned holder would.
    fn adopt(channel: UnixStream, socket_path: PathBuf, spec: AdoptSpec, identity: HolderIdentity) -> io::Result<Self> {
        let fail = |error: String| {
            let _ = protocol::write_all(channel.as_raw_fd(), &Message::json(kind::SPAWN_FAILED, &SpawnFailed { error: error.clone() }).encode());
            io::Error::other(error)
        };
        let Some(version) = protocol::negotiate(spec.min_version, spec.max_version, protocol::MIN_VERSION, protocol::VERSION) else {
            return Err(fail("no holder protocol version in common with the server".into()));
        };
        // The holder to take over from: Hello, its Welcome with the master, then Takeover.
        let old = UnixStream::connect(&spec.from_socket).map_err(|e| fail(format!("connect {}: {e}", spec.from_socket)))?;
        protocol::no_sigpipe(old.as_raw_fd());
        protocol::set_read_timeout(&old, Some(HANDOVER_TIMEOUT));
        let hello = protocol::Hello {
            min_version: protocol::HANDOVER_VERSION,
            max_version: protocol::VERSION,
            server_pid: std::process::id(),
            server_version: format!("successor {}", env!("CARGO_PKG_VERSION")),
        };
        protocol::write_all(old.as_raw_fd(), &Message::json(kind::HELLO, &hello).encode()).map_err(|e| fail(e.to_string()))?;
        let mut pending = Vec::new();
        let mut fds = Vec::new();
        let welcome = protocol::read_message(old.as_raw_fd(), &mut pending, &mut fds)
            .map_err(|e| fail(e.to_string()))?
            .ok_or_else(|| fail("the holder closed before it answered".into()))?;
        if welcome.kind != kind::WELCOME {
            return Err(fail(format!("the holder cannot hand over (it answered kind {})", welcome.kind)));
        }
        let master = fds.pop().ok_or_else(|| fail("no master descriptor came with Welcome".into()))?;
        protocol::write_all(old.as_raw_fd(), &Message::json(kind::TAKEOVER, &Takeover { successor_pid: std::process::id() as i32 }).encode())
            .map_err(|e| fail(e.to_string()))?;
        let (state, ring) = loop {
            let message = protocol::read_message(old.as_raw_fd(), &mut pending, &mut fds)
                .map_err(|e| fail(e.to_string()))?
                .ok_or_else(|| fail("the holder closed before it handed over".into()))?;
            if message.kind == kind::HANDOVER {
                let (state, ring) = protocol::parse_handover(&message.payload).map_err(|e| fail(e.to_string()))?;
                break (state, ring.to_vec());
            }
        };

        let transfer = Transfer { master, state, ring, previous: Some((old, pending)) };
        Self::from_master(channel, socket_path, identity, version, transfer)
    }

    /// Normal handover brings the old holder's ring and a final exit acknowledgement.
    /// After a crash the server still has the master and screen, but no unread ring.
    fn from_master(
        channel: UnixStream,
        socket_path: PathBuf,
        identity: HolderIdentity,
        version: u32,
        transfer: Transfer,
    ) -> io::Result<Self> {
        let Transfer { master, state, ring, previous } = transfer;
        let fail = |error: String| {
            let _ = protocol::write_all(channel.as_raw_fd(), &Message::json(kind::SPAWN_FAILED, &SpawnFailed { error: error.clone() }).encode());
            io::Error::other(error)
        };
        // The block's socket and metadata are this holder's from here on.
        let _ = std::fs::remove_file(&socket_path);
        let listener = UnixListener::bind(&socket_path).map_err(|e| fail(format!("bind {}: {e}", socket_path.display())))?;
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&socket_path, std::fs::Permissions::from_mode(0o600));
        }
        listener.set_nonblocking(true)?;
        let meta_path = socket_path.with_extension("json");
        let mut meta = state.meta.clone();
        meta.protocol = protocol::VERSION;
        meta.holder_version = env!("CARGO_PKG_VERSION").to_string();
        meta.holder_pid = std::process::id() as i32;
        meta.socket = socket_path.to_string_lossy().into_owned();
        meta.fingerprint = Some(super::FINGERPRINT.to_string());
        write_atomically(&meta_path, &serde_json::to_vec_pretty(&meta).unwrap_or_default())?;
        let mut exit = state.exit.clone();
        if let Some((old, mut pending)) = previous {
            protocol::write_all(old.as_raw_fd(), &Message::empty(kind::HANDOVER_DONE).encode()).map_err(|e| fail(e.to_string()))?;
            // The old holder closes this connection after any exit it reaped in between.
            protocol::set_read_timeout(&old, Some(Duration::from_secs(3)));
            let mut fds = Vec::new();
            while let Ok(Some(message)) = protocol::read_message(old.as_raw_fd(), &mut pending, &mut fds) {
                if message.kind == kind::EXIT {
                    exit = message.parse_json().ok();
                }
            }
        }

        let master = std::fs::File::from(master);
        let master_fd = master.as_raw_fd();
        let reader: Box<dyn Read + Send> = Box::new(master.try_clone()?);
        let wait_rx = if exit.is_some() { None } else { Some(ExitWatch::new(state.child_pid, true)?) };
        let mut holder = Self {
            block_id: state.block_id.clone(),
            created_at_ms: state.created_at_ms,
            socket_path,
            meta_path,
            listener: Some(listener),
            _keep: vec![Box::new(master)],
            master_fd,
            reader: BurstReader::new(reader, Some(master_fd)),
            child_pid: state.child_pid,
            child_pgid: state.child_pgid,
            identity,
            adopted: true,
            handing_over: None,
            handed_over: false,
            ring_bytes: state.ring_bytes,
            fingerprint: super::FINGERPRINT.to_string(),
            meta,
            wait_rx,
            ring: Ring::restore(state.ring_bytes.max(4096), state.start_seq, &ring),
            active: None,
            pending: Vec::new(),
            exit,
            exit_acked: state.exit_acked,
            master_eof: state.master_eof,
            orphan_timeout: Duration::from_millis(state.orphan_timeout_ms.max(1)),
            orphan_since: None,
            hangup: None,
            max_version: protocol::VERSION,
            hang_up_when_orphaned: state.hang_up_when_orphaned,
        };
        let mut conn = Conn::new(channel)?;
        conn.version = version;
        holder.welcome(&mut conn)?;
        holder.active = Some(conn);
        log(&holder.block_id, &format!("took over pid {} (protocol {version})", holder.child_pid));
        Ok(holder)
    }

    /// `Takeover`: hands everything to the successor on `conn` and stops reading; it exits once
    /// the successor says it runs (`HandoverDone`).
    fn hand_over(&mut self, conn: &mut Conn) {
        // All the output the terminal has, so nothing is lost between the two.
        while !self.master_eof {
            let mut p = libc::pollfd { fd: self.master_fd, events: libc::POLLIN, revents: 0 };
            if unsafe { libc::poll(&mut p, 1, 0) } <= 0 {
                break;
            }
            self.read_master();
        }
        let state = HandoverState {
            block_id: self.block_id.clone(),
            child_pid: self.child_pid,
            child_pgid: self.child_pgid,
            exit: self.exit.clone(),
            exit_acked: self.exit_acked,
            master_eof: self.master_eof,
            start_seq: self.ring.start(),
            ring_bytes: self.ring_bytes,
            orphan_timeout_ms: self.orphan_timeout.as_millis().min(u64::MAX as u128) as u64,
            hang_up_when_orphaned: self.hang_up_when_orphaned,
            created_at_ms: self.created_at_ms,
            meta: self.meta.clone(),
        };
        let payload = protocol::handover_payload(&state, &self.ring.contents());
        Message::new(kind::HANDOVER, payload).encode_into(&mut conn.out);
        self.listener = None;
        let _ = std::fs::remove_file(&self.socket_path);
        self.handing_over = Some(Instant::now());
        log(&self.block_id, "handing over to a successor");
    }

    /// The successor went away before it took over: carry on as before.
    fn abort_handover(&mut self) {
        if self.handing_over.take().is_none() {
            return;
        }
        log(&self.block_id, "the handover did not complete; carrying on");
        let _ = std::fs::remove_file(&self.socket_path);
        match UnixListener::bind(&self.socket_path) {
            Ok(listener) => {
                let _ = listener.set_nonblocking(true);
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(&self.socket_path, std::fs::Permissions::from_mode(0o600));
                self.listener = Some(listener);
            }
            Err(err) => log(&self.block_id, &format!("could not bind the socket again: {err}")),
        }
    }

    /// Sends `Welcome` with the master descriptor; what the socket did not take is queued.
    fn welcome(&self, conn: &mut Conn) -> io::Result<()> {
        let bytes = Message::json(kind::WELCOME, &self.welcome_payload(conn.version)).encode();
        let sent = protocol::send_with_fd(conn.stream.as_raw_fd(), &bytes, self.master_fd)?;
        conn.out.extend_from_slice(&bytes[sent..]);
        Ok(())
    }

    pub(super) fn run(mut self) -> i32 {
        loop {
            if self.active.is_some() || self.exit.is_none() {
                self.orphan_since = None;
            } else if self.orphan_since.is_none() {
                self.orphan_since = Some(Instant::now());
            }
            if self.finished() {
                break;
            }
            // A bug here must not take the terminal with it: the program would get the hangup.
            if std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| self.poll_once())).is_err() {
                log(&self.block_id, "a holder step panicked; carrying on");
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        self.finish();
        0
    }

    fn finished(&self) -> bool {
        if self.handed_over {
            return true;
        }
        let now = Instant::now();
        if let Some(h) = &self.hangup {
            return self.exit.is_some() || h.give_up_at.is_some_and(|t| now >= t);
        }
        if self.exit.is_none() {
            return false;
        }
        if let Some(since) = self.orphan_since {
            if now.duration_since(since) >= self.orphan_timeout {
                log(&self.block_id, "no server took the exit in time");
                return true;
            }
        }
        let drained = self.active.as_ref().is_none_or(|c| c.out.is_empty() && c.send_seq >= self.ring.end());
        self.exit_acked && self.master_eof && drained
    }

    fn finish(mut self) {
        if self.handed_over {
            // The socket and metadata are the successor's now; an exit reaped meanwhile goes to it.
            if let Some(conn) = self.active.as_mut() {
                let _ = protocol::set_nonblocking(conn.stream.as_raw_fd(), false);
                let _ = conn.flush();
            }
            log(&self.block_id, "handed over; exiting");
            return;
        }
        let _ = std::fs::remove_file(&self.socket_path);
        let _ = std::fs::remove_file(&self.meta_path);
        log(&self.block_id, "exiting");
    }

    /// Whether to read the master now: freely without a server streaming, else only while what it
    /// has not taken stays under [`MAX_UNSENT`].
    fn may_read(&self) -> bool {
        if self.master_eof || self.handing_over.is_some() {
            return false;
        }
        if self.hangup.is_some() {
            return true;
        }
        match &self.active {
            Some(c) if c.resumed => self.ring.end().saturating_sub(c.send_seq) + (c.out.len() as u64) < MAX_UNSENT,
            _ => true,
        }
    }

    fn timeout_ms(&self) -> i32 {
        let now = Instant::now();
        let mut deadlines = Vec::new();
        if let Some(h) = &self.hangup {
            if self.exit.is_none() {
                deadlines.push(h.give_up_at.unwrap_or(h.kill_at));
            }
        }
        if let Some(since) = self.orphan_since {
            deadlines.push(since + self.orphan_timeout);
        }
        if let Some(since) = self.handing_over {
            deadlines.push(since + HANDOVER_TIMEOUT);
        }
        match deadlines.into_iter().min() {
            None => -1,
            // poll(2) counts whole milliseconds: one more, so a deadline is never woken up short.
            Some(t) => t.saturating_duration_since(now).as_millis().min(i32::MAX as u128 - 1) as i32 + 1,
        }
    }

    fn poll_once(&mut self) {
        let mut fds: Vec<libc::pollfd> = Vec::with_capacity(4 + self.pending.len());
        let pfd = |fd: RawFd, events: libc::c_short| libc::pollfd { fd, events, revents: 0 };
        let master_at = self.may_read().then(|| {
            fds.push(pfd(self.master_fd, libc::POLLIN));
            fds.len() - 1
        });
        let wait_at = self.wait_rx.as_ref().map(|watch| {
            fds.push(pfd(watch.fd(), libc::POLLIN));
            fds.len() - 1
        });
        let listen_at = match (&self.listener, self.hangup.is_none()) {
            (Some(listener), true) => {
                fds.push(pfd(listener.as_raw_fd(), libc::POLLIN));
                Some(fds.len() - 1)
            }
            _ => None,
        };
        let active_at = self.active.as_ref().map(|c| {
            let events = libc::POLLIN | if c.out.is_empty() { 0 } else { libc::POLLOUT };
            fds.push(pfd(c.stream.as_raw_fd(), events));
            fds.len() - 1
        });
        let pending_from = fds.len();
        let pending_polled = self.pending.len();
        for c in &self.pending {
            let events = libc::POLLIN | if c.out.is_empty() { 0 } else { libc::POLLOUT };
            fds.push(pfd(c.stream.as_raw_fd(), events));
        }
        let rc = unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, self.timeout_ms()) };
        if rc < 0 {
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                log(&self.block_id, &format!("poll failed: {err}"));
                std::thread::sleep(Duration::from_millis(50));
            }
            return;
        }
        let ready = |at: Option<usize>| at.is_some_and(|i| fds[i].revents != 0);

        if ready(wait_at) {
            self.on_child_exit();
        }
        if ready(master_at) {
            self.read_master();
        }
        if ready(active_at) {
            let revents = fds[active_at.unwrap()].revents;
            if revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
                self.read_active();
            }
        }
        // Pending connections (newest last); a `Hello` promotes one. Those accepted below are
        // read from the next poll on (a client writes its `Hello` right after connecting, so it
        // is readable then).
        let pending_ready: Vec<bool> = (0..pending_polled).map(|i| fds[pending_from + i].revents != 0).collect();
        if ready(listen_at) {
            self.accept();
        }
        let accepted = self.pending.split_off(pending_polled);
        let mut keep = Vec::new();
        let mut promoted = None;
        for (mut conn, ready) in std::mem::take(&mut self.pending).into_iter().zip(pending_ready) {
            if !ready {
                keep.push(conn);
                continue;
            }
            match self.read_pending(&mut conn) {
                Ok(true) => promoted = Some(conn),
                Ok(false) => keep.push(conn),
                Err(_) => {}
            }
        }
        keep.extend(accepted);
        let overflow = keep.len().saturating_sub(MAX_PENDING);
        keep.drain(..overflow);
        self.pending = keep;
        if let Some(conn) = promoted {
            if self.active.is_some() {
                log(&self.block_id, "a newer server took over");
            }
            self.active = Some(conn);
        }
        self.pump();
        self.run_timers();
    }

    fn on_child_exit(&mut self) {
        let Some(status) = self.wait_rx.as_mut().and_then(ExitWatch::status) else { return };
        self.wait_rx = None;
        // Everything the program wrote before it exited is in the terminal now: read it, so the
        // exit comes after it.
        loop {
            let mut p = libc::pollfd { fd: self.master_fd, events: libc::POLLIN, revents: 0 };
            if self.master_eof || unsafe { libc::poll(&mut p, 1, 0) } <= 0 {
                break;
            }
            self.read_master();
        }
        let report = ExitReport::from_wait_status(status, self.ring.end());
        log(&self.block_id, &format!("program exited: code {} signal {:?} unknown {}", report.code, report.signal, report.unknown));
        // Mid-handover the successor gets it (it is not the parent and could not know the code).
        if self.handing_over.is_some() {
            if let Some(conn) = self.active.as_mut() {
                Message::json(kind::EXIT, &report).encode_into(&mut conn.out);
            }
        }
        self.exit = Some(report);
    }

    fn read_master(&mut self) {
        match self.reader.read_burst() {
            Ok([]) => self.master_eof = true,
            Ok(burst) => self.ring.push(burst),
            Err(e) if e.kind() == io::ErrorKind::Interrupted || e.kind() == io::ErrorKind::WouldBlock => {}
            Err(_) => self.master_eof = true,
        }
    }

    fn accept(&mut self) {
        let Some(listener) = self.listener.as_ref() else { return };
        loop {
            match listener.accept() {
                Ok((stream, _)) => {
                    if let Ok(conn) = Conn::new(stream) {
                        self.pending.push(conn);
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return,
            }
        }
    }

    /// A waiting connection's messages: true once it said `Hello` and was welcomed.
    fn read_pending(&mut self, conn: &mut Conn) -> io::Result<bool> {
        conn.read_in()?;
        if let Some(message) = protocol::take_message(&mut conn.inbuf)? {
            if message.kind != kind::HELLO {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "expected hello"));
            }
            let hello: protocol::Hello = message.parse_json()?;
            match protocol::negotiate(hello.min_version, hello.max_version, protocol::MIN_VERSION, self.max_version) {
                Some(version) => {
                    conn.version = version;
                    self.welcome(conn)?;
                    conn.flush()?;
                    return Ok(true);
                }
                None => {
                    let refuse = protocol::Refuse {
                        error: "no holder protocol version in common".into(),
                        min_version: protocol::MIN_VERSION,
                        max_version: self.max_version,
                    };
                    conn.out.extend_from_slice(&Message::json(kind::REFUSE, &refuse).encode());
                    let _ = conn.flush();
                    log(&self.block_id, &format!("refused server {} speaking {}..={}", hello.server_pid, hello.min_version, hello.max_version));
                    return Err(io::Error::new(io::ErrorKind::InvalidData, "refused"));
                }
            }
        }
        Ok(false)
    }

    fn read_active(&mut self) {
        let Some(mut conn) = self.active.take() else { return };
        let mut keep = conn.read_in().is_ok();
        let mut detached = false;
        loop {
            let message = match protocol::take_message(&mut conn.inbuf) {
                Ok(Some(m)) => m,
                Ok(None) => break,
                Err(_) => {
                    keep = false;
                    break;
                }
            };
            match message.kind {
                kind::RESUME => {
                    if let Ok(resume) = message.parse_json::<protocol::Resume>() {
                        conn.resumed = true;
                        conn.send_seq = resume.from_seq.clamp(self.ring.start(), self.ring.end());
                        conn.exit_sent = false;
                    }
                }
                kind::EXIT_ACK => self.exit_acked = true,
                kind::TAKEOVER if conn.version >= protocol::HANDOVER_VERSION && self.hangup.is_none() && self.handing_over.is_none() => {
                    self.hand_over(&mut conn);
                }
                kind::HANDOVER_DONE if self.handing_over.is_some() => {
                    self.handed_over = true;
                }
                kind::DETACH => {
                    log(&self.block_id, "server detached");
                    keep = false;
                    detached = true;
                    break;
                }
                kind::HANGUP => self.begin_hangup(),
                _ => {}
            }
        }
        if keep {
            self.active = Some(conn);
        } else if self.handing_over.is_some() {
            self.abort_handover();
        } else if !detached {
            self.server_lost();
        }
    }

    /// The server's connection broke without `Detach` (it crashed or was killed). The program
    /// runs on for the next server, unless this holder was started to end with its server.
    fn server_lost(&mut self) {
        log(&self.block_id, "server gone without detaching");
        if self.hang_up_when_orphaned {
            self.begin_hangup();
        }
    }

    /// Queues output (and the exit, once the output up to it is queued) and writes what it can.
    fn pump(&mut self) {
        let Some(conn) = self.active.as_mut() else { return };
        if conn.resumed {
            while conn.out.len() < OUT_HIGH_WATER && conn.send_seq < self.ring.end() {
                let mut data = Vec::new();
                let from = self.ring.copy_from(conn.send_seq, protocol::MAX_OUTPUT_CHUNK, &mut data);
                conn.send_seq = from + data.len() as u64;
                Message::output(from, &data).encode_into(&mut conn.out);
            }
            if let Some(exit) = &self.exit {
                if !conn.exit_sent && conn.send_seq >= exit.at_seq {
                    Message::json(kind::EXIT, exit).encode_into(&mut conn.out);
                    conn.exit_sent = true;
                }
            }
        }
        if conn.flush().is_err() {
            self.active = None;
            if self.handing_over.is_some() {
                self.abort_handover();
            } else {
                self.server_lost();
            }
        }
    }

    fn begin_hangup(&mut self) {
        if self.hangup.is_some() {
            return;
        }
        log(&self.block_id, "hanging up");
        if self.exit.is_none() {
            unsafe { libc::kill(self.child_pid, libc::SIGHUP) };
        }
        self.hangup = Some(Hangup { kill_at: Instant::now() + HANGUP_GRACE, give_up_at: None });
    }

    fn run_timers(&mut self) {
        let now = Instant::now();
        if self.handing_over.is_some_and(|since| now.duration_since(since) >= HANDOVER_TIMEOUT) && !self.handed_over {
            self.active = None;
            self.abort_handover();
        }
        let exited = self.exit.is_some();
        if let Some(h) = self.hangup.as_mut() {
            if !exited && h.give_up_at.is_none() && now >= h.kill_at {
                unsafe { libc::kill(self.child_pid, libc::SIGKILL) };
                h.give_up_at = Some(now + KILL_WAIT);
            }
        }
    }
}

/// Keeps a value alive in `Holder::_keep` (portable-pty's handles are `Send` but not `Any`-sized).
struct SendBox<T: Send>(#[allow(dead_code)] T);

pub(crate) fn write_atomically(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    std::fs::write(&tmp, bytes)?;
    std::fs::rename(&tmp, path)
}
