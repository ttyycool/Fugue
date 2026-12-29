//! Blocks whose program runs in a PTY holder (`fugue_pty::holder`): starting one, the connection
//! to it, its output and exit, hanging it up, and what clients see of it.
//!
//! The holder is the program's parent and reads the master; this server writes input, sets the
//! size and reads the foreground group and mode on the copy of the master the holder passed
//! (`PtyMaster::Holder`), and takes the output from the holder, numbered, so a later server can
//! go on from where this one stopped.

use super::{BlockActor, Quiet, ServerState, SERVER_VERSION};
use anyhow::{anyhow, Result};
#[cfg(unix)]
use fugue_pty::holder;
#[cfg(windows)]
use super::windows_holder as holder;
#[cfg(windows)]
use holder::process_alive;
use holder::{protocol::kind, ExitReport, Hello, HolderLink, HolderReader, HolderWriter, Welcome};
use fugue_pty::SpawnRequest;
use serde_json::{json, Value};
use std::io::Write;
#[cfg(unix)]
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tracing::{debug, info, warn};

/// The exit code a block shows when its holder vanished without reporting the program's exit.
pub const LOST_EXIT_CODE: i32 = -1;

/// How long attaching to a holder may take.
pub(crate) const ATTACH_TIMEOUT: Duration = Duration::from_secs(3);

static GENERATION: AtomicU64 = AtomicU64::new(1);

/// A holder to run a block: the link, and where its output stream starts.
pub(crate) struct Attach {
    pub link: HolderLink,
    /// Ask for output from this sequence number (what the block's terminal has taken).
    pub resume_from: u64,
    /// Output before this sequence number was made while no server read it.
    pub catchup_end: u64,
    /// The output before `catchup_end` is replayed into a fresh terminal (a crash, no snapshot).
    pub replay: bool,
}

impl Attach {
    /// A holder just started for a new block.
    pub fn fresh(link: HolderLink) -> Self {
        Self { link, resume_from: 0, catchup_end: 0, replay: false }
    }

    pub fn pid(&self) -> i32 {
        self.link.welcome.child_pid
    }

    /// The master copy for input, resizing and inspection, and what `start` needs.
    pub(super) fn open(self) -> Result<(OpenParts, Start)> {
        let socket = self.link.socket.clone();
        #[cfg(unix)]
        let (welcome, master, writer, reader) = self.link.into_parts()?;
        #[cfg(unix)]
        let master = std::fs::File::from(master);
        #[cfg(unix)]
        let master_fd = Some(master.as_raw_fd());
        #[cfg(unix)]
        let input: Box<dyn Write + Send> = Box::new(master.try_clone()?);
        #[cfg(windows)]
        let (welcome, writer, reader) = self.link.resume(self.resume_from)?;
        #[cfg(windows)]
        let (master, master_fd, input) = (writer.clone(), None, Box::new(writer.clone()));
        Ok((
            OpenParts { writer: input, master, master_fd },
            Start {
                welcome,
                writer,
                reader,
                socket,
                #[cfg(unix)]
                resume_from: self.resume_from,
                catchup_end: self.catchup_end,
                replay: self.replay,
            },
        ))
    }
}

pub(super) struct OpenParts {
    pub writer: Box<dyn Write + Send>,
    #[cfg(unix)]
    pub master: std::fs::File,
    #[cfg(windows)]
    pub master: HolderWriter,
    pub master_fd: Option<i32>,
}

pub(super) struct Start {
    welcome: Welcome,
    writer: HolderWriter,
    reader: HolderReader,
    socket: PathBuf,
    #[cfg(unix)]
    resume_from: u64,
    catchup_end: u64,
    replay: bool,
}

/// The holder of a block, as the block keeps it.
pub(crate) struct HolderSide {
    pub writer: HolderWriter,
    pub holder_pid: i32,
    pub child_pid: i32,
    pub version: u32,
    pub holder_version: String,
    /// The holder binary's build and revision (from its bundle; None outside one).
    pub build: Option<String>,
    pub revision: Option<String>,
    /// It took over from an earlier holder (its program's exit code may be unknown).
    pub adopted: bool,
    /// The holder code it runs (`fugue_pty::holder::FINGERPRINT` of its binary); None from
    /// holders before fingerprints.
    pub fingerprint: Option<String>,
    pub socket: PathBuf,
    /// The reader thread of this connection has ended.
    pub done: Arc<AtomicBool>,
    /// Which connection this is (a re-attach makes a new one).
    pub generation: u64,
}

/// Starts block `block_id`'s program in a holder, when this server has holders. None: start it
/// directly (holders off, the socket path too long, or the holder could not start).
pub(super) fn spawn(
    state: &Arc<ServerState>,
    block_id: &str,
    session_id: &str,
    window_id: &str,
    label: Option<&str>,
    request: &SpawnRequest,
) -> Option<Attach> {
    let config = state.holder_config()?;
    let dir = state.holders_dir();
    if let Err(err) = prepare_dir(&dir) {
        warn!(error = %err, dir = %dir.display(), "no holders directory; starting the terminal directly");
        return None;
    }
    let socket = holder::socket_path(&dir, block_id);
    #[cfg(unix)]
    if socket.as_os_str().len() > holder::max_socket_path_len() {
        warn!(socket = %socket.display(), "holder socket path too long; starting the terminal directly");
        return None;
    }
    let started = holder::spawn_holder(holder::SpawnOptions {
        exe: &config.exe,
        socket: &socket,
        block_id,
        request: request.clone(),
        ring_bytes: config.ring_bytes,
        orphan_timeout: config.orphan_timeout,
        extra: json!({ "session_id": session_id, "window_id": window_id, "label": label }),
        #[cfg(unix)]
        log: Some(&dir.join("holders.log")),
        server_version: SERVER_VERSION,
        #[cfg(unix)]
        disclaim_responsibility: holder::should_disclaim_responsibility(&config.exe),
        cap_version: config.cap_version,
        hang_up_when_orphaned: config.hang_up_when_orphaned,
        fingerprint_override: config.fingerprint_override.clone(),
    });
    match started {
        Ok(link) => Some(Attach::fresh(link)),
        Err(err) => {
            warn!(block_id, error = %err, exe = %config.exe.display(), "PTY holder did not start; starting the terminal directly");
            None
        }
    }
}

fn prepare_dir(dir: &std::path::Path) -> std::io::Result<()> {
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
    // The holders' log keeps its last megabyte or two (a holder that has it open writes on into
    // the older file).
    let log = dir.join("holders.log");
    if std::fs::metadata(&log).is_ok_and(|m| m.len() > 1 << 20) {
        let _ = std::fs::rename(&log, dir.join("holders.log.1"));
    }
    Ok(())
}

/// Keeps the holder side on the block, asks for output and reads it on a thread of its own.
pub(super) fn start(actor: &Arc<BlockActor>, state: &Arc<ServerState>, start: Start) -> Result<()> {
    #[cfg(unix)]
    start.writer.resume(start.resume_from)?;
    let Start { welcome, writer, reader, socket, catchup_end, replay, .. } = start;
    let done = Arc::new(AtomicBool::new(false));
    let generation = GENERATION.fetch_add(1, Ordering::Relaxed);
    *actor.holder.lock() = Some(HolderSide {
        writer,
        holder_pid: welcome.holder_pid,
        child_pid: welcome.child_pid,
        version: welcome.version,
        holder_version: welcome.holder_version.clone(),
        build: welcome.holder_build.clone(),
        revision: welcome.holder_revision.clone(),
        adopted: welcome.adopted,
        fingerprint: welcome.holder_fingerprint.clone(),
        socket,
        done: Arc::clone(&done),
        generation,
    });
    let (actor, state) = (Arc::clone(actor), Arc::clone(state));
    std::thread::Builder::new()
        .name(format!("pty-holder-{}", actor.id))
        .spawn(move || run_reader(actor, state, reader, catchup_end, replay, done, generation))
        .map_err(|e| anyhow!("holder reader thread: {e}"))?;
    Ok(())
}

fn run_reader(
    actor: Arc<BlockActor>,
    state: Arc<ServerState>,
    mut reader: HolderReader,
    catchup_end: u64,
    replay: bool,
    done: Arc<AtomicBool>,
    generation: u64,
) {
    loop {
        let message = match reader.next() {
            Ok(Some(m)) => m,
            Ok(None) => break,
            Err(err) => {
                debug!(block_id = %actor.id, error = %err, "holder connection ended");
                break;
            }
        };
        match message.kind {
            kind::OUTPUT => {
                if let Some((seq, data)) = message.as_output() {
                    let quiet = match (seq < catchup_end, replay) {
                        (false, _) => Quiet::No,
                        (true, false) => Quiet::Replies,
                        (true, true) => Quiet::Replay,
                    };
                    actor.handle_output(&state, Some(seq), data, quiet);
                }
            }
            kind::EXIT => {
                if let Ok(report) = message.parse_json::<ExitReport>() {
                    if !actor.frozen.load(Ordering::Acquire) {
                        // A closed block (its tab closed, or replaced by a respawn under the same
                        // id) reports no exit: clients would read it as the live terminal's, as a
                        // server-started program's kill on close never was.
                        if !actor.is_closed() {
                            actor.apply_exit(&state, report.code);
                        }
                        actor.with_holder(generation, |h| {
                            let _ = h.writer.exit_ack();
                        });
                    }
                }
            }
            _ => {}
        }
    }
    done.store(true, Ordering::Release);
    actor.holder_connection_ended(&state, generation);
}

impl HolderSide {
    /// Whether restarting the holder would change something: its code (see [`holder_outdated`]),
    /// or the app it runs from, which an update moved aside (`holder::displaced`; its programs
    /// lose their macOS privacy permissions). `exe` is what this server starts holders from, None
    /// while it starts none.
    pub fn outdated(&self, exe: Option<&std::path::Path>) -> bool {
        holder_outdated(
            self.version,
            self.fingerprint.as_deref(),
            self.revision.as_deref(),
            crate::build_identity::current().revision.as_deref(),
        ) || exe.is_some_and(|exe| holder::displaced(self.holder_pid, exe))
    }
}

/// A holder is outdated when it speaks an older protocol than this server, or runs other holder
/// code: its fingerprint differs from this binary's (`fugue_pty::holder::FINGERPRINT`, a hash of
/// the holder's sources). A holder too old to report a fingerprint is compared by build revision
/// instead (the whole binary's: any update counts), when both revisions are known.
pub(crate) fn holder_outdated(version: u32, fingerprint: Option<&str>, revision: Option<&str>, server_revision: Option<&str>) -> bool {
    if version < holder::protocol::VERSION {
        return true;
    }
    match fingerprint {
        Some(f) => f != holder::FINGERPRINT,
        None => matches!((revision, server_revision), (Some(h), Some(s)) if h != s),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_holder_is_outdated_by_protocol_or_by_its_codes_fingerprint() {
        let now = holder::protocol::VERSION;
        let fp = holder::FINGERPRINT;
        // The same holder code: up to date, whatever the revisions say.
        assert!(!holder_outdated(now, Some(fp), Some("rev-a"), Some("rev-b")));
        // Other holder code, or an older protocol.
        assert!(holder_outdated(now, Some("0123456789abcdef"), Some("rev-a"), Some("rev-a")));
        assert!(holder_outdated(now - 1, Some(fp), None, None));
        // No fingerprint (an older holder): the revisions decide when both are known.
        assert!(holder_outdated(now, None, Some("rev-a"), Some("rev-b")));
        assert!(!holder_outdated(now, None, Some("rev-a"), Some("rev-a")));
        assert!(!holder_outdated(now, None, None, Some("rev-b")));
    }
}

impl BlockActor {
    /// Runs `f` on the holder side while it is still connection `generation`.
    fn with_holder(&self, generation: u64, f: impl FnOnce(&HolderSide)) {
        if let Some(h) = self.holder.lock().as_ref().filter(|h| h.generation == generation) {
            f(h);
        }
    }

    /// Ends this block's program. Other terminals sharing the host keep running.
    pub(super) fn hang_up_holder(&self) {
        if let Some(h) = self.holder.lock().as_ref() {
            if let Err(err) = h.writer.hangup() {
                debug!(block_id = %self.id, error = %err, "could not tell the holder to hang up");
            }
        }
    }

    /// Waits until the holder has closed its connection (it does once its program is gone and
    /// it is exiting), up to `deadline`. True when it has, or when there is none.
    pub(crate) fn wait_holder_gone(&self, deadline: Instant) -> bool {
        let Some(done) = self.holder.lock().as_ref().map(|h| Arc::clone(&h.done)) else { return true };
        while !done.load(Ordering::Acquire) {
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        true
    }

    /// The holder clients see in `server.info`: pids, protocol, version.
    pub(crate) fn holder_info(&self, exe: Option<&std::path::Path>) -> Option<Value> {
        let h = self.holder.lock();
        let h = h.as_ref()?;
        Some(json!({
            "holder_pid": h.holder_pid,
            "child_pid": h.child_pid,
            "protocol": h.version,
            "version": h.holder_version,
            "build": h.build,
            "revision": h.revision,
            "adopted": h.adopted,
            "fingerprint": h.fingerprint,
            "outdated": h.outdated(exe),
        }))
    }

    /// Whether the holder runs an older protocol, other holder code, or from an app an update
    /// moved aside: what a holder restart (`block.restart_holder`) would change.
    #[cfg(unix)]
    pub(crate) fn holder_outdated(&self, exe: Option<&std::path::Path>) -> Option<bool> {
        self.holder.lock().as_ref().map(|h| h.outdated(exe))
    }

    /// The holder's connection ended. Expected when the block closed, was handed off, or its
    /// program exited and the holder followed; otherwise the holder is reattached when it still
    /// runs. If it died, try moving the retained master to a replacement before ending the block.
    fn holder_connection_ended(self: &Arc<Self>, state: &Arc<ServerState>, generation: u64) {
        if self.is_closed() || self.frozen.load(Ordering::Acquire) || self.handing_over.load(Ordering::Acquire) {
            return;
        }
        let (current, holder_pid, socket) = match self.holder.lock().as_ref() {
            Some(h) => (h.generation == generation, h.holder_pid, h.socket.clone()),
            None => return,
        };
        if !current || self.meta.read().exited.is_some() {
            return;
        }
        if process_alive(holder_pid) && self.reattach_holder(state, &socket) {
            return;
        }
        // A dead shared host must not take all its terminals with it. If this
        // server still holds the master, give it to a replacement before dropping it.
        // EOF can precede the host's exit by a few milliseconds. In particular a
        // host adopted from a previous server is reaped by the system.
        #[cfg(unix)]
        for _ in 0..10 {
            holder::reap_now();
            if !process_alive(holder_pid) {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if self.is_closed() || self.frozen.load(Ordering::Acquire) || self.handing_over.load(Ordering::Acquire)
            || !self.holder.lock().as_ref().is_some_and(|h| h.generation == generation)
        {
            return;
        }
        #[cfg(unix)]
        if !process_alive(holder_pid) {
            match self.recover_holder(state, &socket, holder_pid) {
                Ok(()) => return,
                Err(err) => warn!(block_id = %self.id, error = %err, "could not recover the PTY master"),
            }
        }
        warn!(block_id = %self.id, holder_pid, "the block's holder is gone; its terminal ended");
        *self.pty_writer.lock() = None;
        *self.pty_master.lock() = None;
        self.apply_exit(state, LOST_EXIT_CODE);
    }
}

impl BlockActor {
    #[cfg(unix)]
    fn recover_holder(self: &Arc<Self>, state: &Arc<ServerState>, socket: &std::path::Path, previous: i32) -> Result<()> {
        let config = state.holder_config().ok_or_else(|| anyhow!("holders disabled"))?;
        let meta: holder::HolderMeta = serde_json::from_slice(&std::fs::read(holder::meta_path(socket))?)?;
        if meta.holder_pid != previous || meta.block_id != self.id || meta.child_pid != self.snapshot().pid
            || !process_alive(meta.child_pid)
        {
            return Err(anyhow!("terminal no longer matches its holder"));
        }
        let master = match self.pty_master.lock().as_ref() {
            Some(super::PtyMaster::Holder(file)) => file.try_clone()?,
            _ => return Err(anyhow!("no retained master")),
        };
        let from = self.vt.lock().output_seq;
        let handover = holder::protocol::HandoverState {
            block_id: self.id.clone(),
            child_pid: meta.child_pid,
            child_pgid: meta.child_pid,
            exit: None,
            exit_acked: false,
            master_eof: false,
            start_seq: from,
            ring_bytes: config.ring_bytes,
            orphan_timeout_ms: config.orphan_timeout.as_millis().min(u64::MAX as u128) as u64,
            hang_up_when_orphaned: config.hang_up_when_orphaned,
            created_at_ms: meta.created_at_ms,
            meta,
        };
        let link = HolderLink::recover(&config.exe, socket, &master, &handover)?;
        let attach = Attach { link, resume_from: from, catchup_end: 0, replay: false };
        let (_, side) = attach.open()?;
        start(self, state, side)?;
        if self.is_closed() {
            self.hang_up_holder();
        }
        Ok(())
    }

    /// Connects to the block's holder again (at `socket`) and goes on from the output the block
    /// has taken. True when it did.
    pub(super) fn reattach_holder(self: &Arc<Self>, state: &Arc<ServerState>, socket: &std::path::Path) -> bool {
        match HolderLink::attach(socket, &Hello::current(SERVER_VERSION), ATTACH_TIMEOUT) {
            Ok(link) => {
                let from = self.vt.lock().output_seq;
                let attach = Attach { link, resume_from: from, catchup_end: 0, replay: false };
                match attach.open().and_then(|(parts, s)| {
                    #[cfg(windows)]
                    {
                        *self.pty_writer.lock() = Some(parts.writer);
                        *self.pty_master.lock() = Some(super::PtyMaster::Holder(parts.master));
                    }
                    #[cfg(unix)]
                    drop(parts);
                    start(self, state, s)
                }) {
                    Ok(()) => {
                        info!(block_id = %self.id, "reattached to the block's holder");
                        true
                    }
                    Err(err) => {
                        warn!(block_id = %self.id, error = %err, "could not reattach to the block's holder");
                        false
                    }
                }
            }
            Err(err) => {
                warn!(block_id = %self.id, error = %err, "could not reattach to the block's holder");
                false
            }
        }
    }
}

#[cfg(unix)]
pub(crate) fn process_alive(pid: i32) -> bool {
    pid > 0 && (unsafe { libc::kill(pid, 0) } == 0 || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM))
}
