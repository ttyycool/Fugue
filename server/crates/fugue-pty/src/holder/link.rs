//! The server's end of a holder: starting one, attaching to one that is already running, and the
//! connection after `Welcome`.

use super::protocol::{self, kind, Hello, HolderMeta, Message, SpawnSpec, Welcome};
use crate::pty::SpawnRequest;
use std::ffi::CString;
use std::io;
use std::os::fd::{AsRawFd, OwnedFd, RawFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Debug, thiserror::Error)]
pub enum HolderError {
    #[error("holder I/O: {0}")]
    Io(#[from] io::Error),
    #[error("holder refused: {0}")]
    Refused(String),
    #[error("holder could not start the program: {0}")]
    SpawnFailed(String),
    #[error("holder protocol: {0}")]
    Protocol(String),
    #[error("holder protocol {found} is older than {min}, the oldest this server drives")]
    TooOld { found: u32, min: u32 },
}

/// A holder this server has spoken to: its `Welcome`, the master descriptor it sent and the
/// connection.
pub struct HolderLink {
    pub welcome: Welcome,
    pub master: OwnedFd,
    pub socket: PathBuf,
    stream: UnixStream,
    pending: Vec<u8>,
}

impl HolderLink {
    /// Connects to a running holder and says `Hello`.
    pub fn attach(socket: &Path, hello: &Hello, timeout: Duration) -> Result<Self, HolderError> {
        let stream = UnixStream::connect(socket)?;
        protocol::no_sigpipe(stream.as_raw_fd());
        protocol::write_all(stream.as_raw_fd(), &Message::json(kind::HELLO, hello).encode())?;
        Self::handshake(stream, socket.to_path_buf(), timeout)
    }

    fn handshake(stream: UnixStream, socket: PathBuf, timeout: Duration) -> Result<Self, HolderError> {
        protocol::set_read_timeout(&stream, Some(timeout));
        let mut pending = Vec::new();
        let mut fds = Vec::new();
        let message = protocol::read_message(stream.as_raw_fd(), &mut pending, &mut fds)?
            .ok_or_else(|| HolderError::Protocol("the holder hung up before it answered".into()))?;
        protocol::set_read_timeout(&stream, None);
        match message.kind {
            kind::WELCOME => {
                let welcome: Welcome = message.parse_json()?;
                if welcome.version < protocol::MIN_VERSION || welcome.version > protocol::VERSION {
                    return Err(HolderError::Protocol(format!("the holder chose version {}", welcome.version)));
                }
                let master = fds.into_iter().next().ok_or_else(|| HolderError::Protocol("no master descriptor came with Welcome".into()))?;
                Ok(Self { welcome, master, socket, stream, pending })
            }
            kind::REFUSE => {
                let refuse: protocol::Refuse = message.parse_json()?;
                Err(HolderError::Refused(format!("{} (holder speaks {}..={})", refuse.error, refuse.min_version, refuse.max_version)))
            }
            kind::SPAWN_FAILED => {
                let failed: protocol::SpawnFailed = message.parse_json()?;
                Err(HolderError::SpawnFailed(failed.error))
            }
            other => Err(HolderError::Protocol(format!("unexpected message kind {other}"))),
        }
    }

    /// Transfer the server's duplicate master to a replacement host. The shared
    /// launch socket is specific to this holder fingerprint, unlike block sockets.
    pub fn recover(exe: &Path, socket: &Path, master: &std::fs::File, state: &protocol::HandoverState) -> Result<Self, HolderError> {
        let dir = socket.parent().ok_or_else(|| io::Error::other("no holders directory"))?;
        let disclaim = should_disclaim_responsibility(exe);
        let channel = super::host::connect(dir, exe, Some(&dir.join("holders.log")), disclaim, None)?;
        let bytes = Message::json(kind::RECOVER, state).encode();
        let sent = protocol::send_with_fd(channel.as_raw_fd(), &bytes, master.as_raw_fd())?;
        protocol::write_all(channel.as_raw_fd(), &bytes[sent..])?;
        Self::handshake(channel, socket.to_path_buf(), Duration::from_secs(20))
    }

    /// The connection's two halves.
    pub fn split(self) -> io::Result<(HolderWriter, HolderReader)> {
        let reader = HolderReader { stream: self.stream.try_clone()?, pending: self.pending };
        Ok((HolderWriter { stream: self.stream }, reader))
    }

    /// Everything at once: `Welcome`, the master and the connection's halves.
    pub fn into_parts(self) -> io::Result<(Welcome, OwnedFd, HolderWriter, HolderReader)> {
        let reader = HolderReader { stream: self.stream.try_clone()?, pending: self.pending };
        Ok((self.welcome, self.master, HolderWriter { stream: self.stream }, reader))
    }
}

/// Sends the server's messages (blocking; each is a few bytes).
pub struct HolderWriter {
    stream: UnixStream,
}

impl HolderWriter {
    pub fn send(&self, message: &Message) -> io::Result<()> {
        protocol::write_all(self.stream.as_raw_fd(), &message.encode())
    }

    pub fn resume(&self, from_seq: u64) -> io::Result<()> {
        self.send(&Message::json(kind::RESUME, &protocol::Resume { from_seq }))
    }

    pub fn exit_ack(&self) -> io::Result<()> {
        self.send(&Message::empty(kind::EXIT_ACK))
    }

    pub fn detach(&self) -> io::Result<()> {
        self.send(&Message::empty(kind::DETACH))
    }

    pub fn hangup(&self) -> io::Result<()> {
        self.send(&Message::empty(kind::HANGUP))
    }

    /// Ends this side of the connection: a reader blocked on it returns.
    pub fn shutdown(&self) {
        let _ = self.stream.shutdown(std::net::Shutdown::Both);
    }
}

/// The holder's messages, one at a time (blocking).
pub struct HolderReader {
    stream: UnixStream,
    pending: Vec<u8>,
}

impl HolderReader {
    /// The next message; None when the holder closed the connection.
    pub fn next(&mut self) -> io::Result<Option<Message>> {
        let mut fds = Vec::new();
        protocol::read_message(self.stream.as_raw_fd(), &mut self.pending, &mut fds)
    }

    /// How long [`next`](Self::next) may wait (None: forever); a read that times out is an error.
    pub fn set_timeout(&self, timeout: Option<Duration>) {
        protocol::set_read_timeout(&self.stream, timeout);
    }
}

/// What a server asks of a new holder.
pub struct SpawnOptions<'a> {
    /// The server binary (the holder is its `pty-holder` mode).
    pub exe: &'a Path,
    pub socket: &'a Path,
    pub block_id: &'a str,
    pub request: SpawnRequest,
    pub ring_bytes: usize,
    pub orphan_timeout: Duration,
    pub extra: serde_json::Value,
    /// Where the holder's own log lines go (appended); None: nowhere.
    pub log: Option<&'a Path>,
    pub server_version: &'a str,
    /// macOS: make the holder its own responsible process (its programs' privacy permissions are
    /// then asked of the holder's binary, "Fugue Server", not of whoever started this server).
    pub disclaim_responsibility: bool,
    /// Tests: the holder speaks at most this protocol version.
    pub cap_version: Option<u32>,
    /// The holder ends its program when this server goes away without detaching.
    pub hang_up_when_orphaned: bool,
    /// Tests: the fingerprint the holder reports instead of its own.
    pub fingerprint_override: Option<String>,
}

/// Starts a holder and its program; returns once the holder has welcomed this server.
pub fn spawn_holder(opts: SpawnOptions<'_>) -> Result<HolderLink, HolderError> {
    let spec = SpawnSpec {
        min_version: protocol::MIN_VERSION,
        max_version: protocol::VERSION,
        server_pid: std::process::id(),
        server_version: opts.server_version.to_string(),
        block_id: opts.block_id.to_string(),
        request: opts.request,
        ring_bytes: opts.ring_bytes,
        orphan_timeout_ms: opts.orphan_timeout.as_millis().min(u64::MAX as u128) as u64,
        extra: opts.extra,
        cap_version: opts.cap_version,
        hang_up_when_orphaned: opts.hang_up_when_orphaned,
        fingerprint_override: opts.fingerprint_override,
    };
    start_process(opts.exe, opts.socket, opts.block_id, opts.log, opts.disclaim_responsibility, Message::json(kind::SPAWN, &spec))
}

/// What a server asks of a successor holder.
pub struct AdoptOptions<'a> {
    /// The server binary now on disk: the successor runs its code.
    pub exe: &'a Path,
    /// The block's socket: where the holder to take over listens, and the successor after it.
    pub socket: &'a Path,
    pub block_id: &'a str,
    pub log: Option<&'a Path>,
    pub server_version: &'a str,
    pub disclaim_responsibility: bool,
}

/// Starts a successor that takes over the program of the holder at `opts.socket` (protocol 2:
/// the program runs on, its master passed along); returns once the successor has welcomed this
/// server. The old holder's connection to this server ends during it.
pub fn spawn_successor(opts: AdoptOptions<'_>) -> Result<HolderLink, HolderError> {
    let spec = protocol::AdoptSpec {
        min_version: protocol::MIN_VERSION,
        max_version: protocol::VERSION,
        server_pid: std::process::id(),
        server_version: opts.server_version.to_string(),
        block_id: opts.block_id.to_string(),
        from_socket: opts.socket.to_string_lossy().into_owned(),
    };
    start_process(opts.exe, opts.socket, opts.block_id, opts.log, opts.disclaim_responsibility, Message::json(kind::ADOPT, &spec))
}

fn start_process(
    exe: &Path,
    socket: &Path,
    block_id: &str,
    log: Option<&Path>,
    disclaim_responsibility: bool,
    first: Message,
) -> Result<HolderLink, HolderError> {
    let dir = socket.parent().ok_or_else(|| io::Error::other("no holders directory"))?;
    if super::socket_path(dir, block_id) != socket {
        return Err(HolderError::Protocol("unexpected block socket path".into()));
    }
    let previous = if first.kind == kind::ADOPT {
        let meta: HolderMeta = serde_json::from_slice(&std::fs::read(super::meta_path(socket))?)
            .map_err(|e| HolderError::Protocol(e.to_string()))?;
        Some(meta.holder_pid)
    } else {
        None
    };
    let channel = super::host::connect(dir, exe, log, disclaim_responsibility, previous)?;
    // Never kill a shared host or replay a spawn after the request may have reached it.
    protocol::write_all(channel.as_raw_fd(), &first.encode())?;
    HolderLink::handshake(channel, socket.to_path_buf(), Duration::from_secs(20))
}

/// Starts `exe args…` detached from this process: its own session (macOS; others call setsid
/// themselves), default signal handlers, an empty mask, stdin/stdout on /dev/null, stderr appended
/// to `log` (or /dev/null), responsibility disclaimed on macOS when asked, and the returned
/// socket's peer as its descriptor 3. It is watched by the reaper while this process runs.
/// What holders and the hosted app-server's keepers are started with.
pub fn spawn_detached(exe: &Path, args: &[&str], log: Option<&Path>, disclaim_responsibility: bool) -> io::Result<(i32, UnixStream)> {
    let (parent, child) = UnixStream::pair()?;
    protocol::no_sigpipe(parent.as_raw_fd());
    // dup2 onto itself would keep close-on-exec: make sure the child's end is not already 3.
    let child_fd: OwnedFd = if child.as_raw_fd() == super::run::SPAWN_FD {
        let raw = unsafe { libc::fcntl(child.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 10) };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        use std::os::fd::FromRawFd;
        unsafe { OwnedFd::from_raw_fd(raw) }
    } else {
        child.into()
    };
    let mut argv: Vec<CString> = vec![CString::new(exe.as_os_str().as_bytes())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in the program path"))?];
    for a in args {
        argv.push(CString::new(*a).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in an argument"))?);
    }
    let env: Vec<CString> = std::env::vars_os()
        .filter_map(|(k, v)| {
            let mut kv = k.as_bytes().to_vec();
            kv.push(b'=');
            kv.extend_from_slice(v.as_bytes());
            CString::new(kv).ok()
        })
        .collect();
    let pid = posix_spawn_holder(exe, &argv, &env, child_fd.as_raw_fd(), log, disclaim_responsibility)?;
    drop(child_fd);
    super::reaper::watch(pid);
    Ok((pid, parent))
}

fn posix_spawn_holder(
    exe: &Path,
    args: &[CString],
    env: &[CString],
    channel: RawFd,
    log: Option<&Path>,
    disclaim: bool,
) -> io::Result<i32> {
    let exe_c = CString::new(exe.as_os_str().as_bytes()).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "NUL in holder path"))?;
    let dev_null = CString::new("/dev/null").unwrap();
    let log_c = log.and_then(|p| CString::new(p.as_os_str().as_bytes()).ok());
    let mut argv: Vec<*mut libc::c_char> = args.iter().map(|a| a.as_ptr() as *mut libc::c_char).collect();
    argv.push(std::ptr::null_mut());
    let mut envp: Vec<*mut libc::c_char> = env.iter().map(|e| e.as_ptr() as *mut libc::c_char).collect();
    envp.push(std::ptr::null_mut());

    unsafe {
        let mut attr: libc::posix_spawnattr_t = std::mem::zeroed();
        let mut actions: libc::posix_spawn_file_actions_t = std::mem::zeroed();
        check(libc::posix_spawnattr_init(&mut attr))?;
        if let Err(err) = check(libc::posix_spawn_file_actions_init(&mut actions)) {
            libc::posix_spawnattr_destroy(&mut attr);
            return Err(err);
        }
        let result = (|| -> io::Result<i32> {
            // Default handlers for every signal and an empty mask (the server's runtime blocks and
            // handles some); on macOS also its own session and only the descriptors set up below.
            #[allow(unused_mut)]
            let mut flags = libc::POSIX_SPAWN_SETSIGDEF | libc::POSIX_SPAWN_SETSIGMASK;
            #[cfg(target_os = "macos")]
            {
                const POSIX_SPAWN_SETSID: libc::c_int = 0x0400;
                flags |= POSIX_SPAWN_SETSID | libc::POSIX_SPAWN_CLOEXEC_DEFAULT;
            }
            check(libc::posix_spawnattr_setflags(&mut attr, flags as libc::c_short))?;
            let mut defaults: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut defaults);
            for signal in 1..32 {
                if signal != libc::SIGKILL && signal != libc::SIGSTOP {
                    libc::sigaddset(&mut defaults, signal);
                }
            }
            check(libc::posix_spawnattr_setsigdefault(&mut attr, &defaults))?;
            let mut mask: libc::sigset_t = std::mem::zeroed();
            libc::sigemptyset(&mut mask);
            check(libc::posix_spawnattr_setsigmask(&mut attr, &mask))?;
            #[cfg(target_os = "macos")]
            if disclaim {
                disclaim_responsibility(&mut attr);
            }
            #[cfg(not(target_os = "macos"))]
            let _ = disclaim;

            check(libc::posix_spawn_file_actions_addopen(&mut actions, 0, dev_null.as_ptr(), libc::O_RDONLY, 0))?;
            check(libc::posix_spawn_file_actions_addopen(&mut actions, 1, dev_null.as_ptr(), libc::O_WRONLY, 0))?;
            match &log_c {
                Some(path) => check(libc::posix_spawn_file_actions_addopen(
                    &mut actions,
                    2,
                    path.as_ptr(),
                    libc::O_WRONLY | libc::O_CREAT | libc::O_APPEND,
                    0o600,
                ))?,
                None => check(libc::posix_spawn_file_actions_addopen(&mut actions, 2, dev_null.as_ptr(), libc::O_WRONLY, 0))?,
            }
            check(libc::posix_spawn_file_actions_adddup2(&mut actions, channel, super::run::SPAWN_FD))?;

            let mut pid: libc::pid_t = 0;
            check(libc::posix_spawn(&mut pid, exe_c.as_ptr(), &actions, &attr, argv.as_ptr(), envp.as_ptr()))?;
            Ok(pid)
        })();
        libc::posix_spawn_file_actions_destroy(&mut actions);
        libc::posix_spawnattr_destroy(&mut attr);
        result
    }
}

fn check(rc: libc::c_int) -> io::Result<()> {
    if rc == 0 {
        Ok(())
    } else {
        Err(io::Error::from_raw_os_error(rc))
    }
}

/// `responsibility_spawnattrs_setdisclaim(attr, 1)`, looked up at run time (a libSystem export
/// without a public header, macOS 10.14+); without it the holder keeps its starter's
/// responsibility, as `FugueServerSpawner` does for the server.
#[cfg(target_os = "macos")]
unsafe fn disclaim_responsibility(attr: *mut libc::posix_spawnattr_t) {
    type SetDisclaim = unsafe extern "C" fn(*mut libc::posix_spawnattr_t, libc::c_int) -> libc::c_int;
    let symbol = libc::dlsym(libc::RTLD_DEFAULT, c"responsibility_spawnattrs_setdisclaim".as_ptr());
    if !symbol.is_null() {
        let set: SetDisclaim = std::mem::transmute(symbol);
        set(attr, 1);
    }
}

/// The executable macOS holds responsible for `pid` (whose privacy permissions its programs'
/// requests use), from the private `responsibility_get_responsible_for_pid`; None when unknown.
#[cfg(target_os = "macos")]
pub fn responsible_executable(pid: i32) -> Option<String> {
    type Responsible = unsafe extern "C" fn(libc::pid_t, *mut libc::pid_t, *mut u64, *mut usize, *mut libc::c_char) -> libc::c_int;
    unsafe {
        let symbol = libc::dlsym(libc::RTLD_DEFAULT, c"responsibility_get_responsible_for_pid".as_ptr());
        if symbol.is_null() {
            return None;
        }
        let f: Responsible = std::mem::transmute(symbol);
        let mut responsible: libc::pid_t = 0;
        let mut unique: u64 = 0;
        let mut buf = vec![0 as libc::c_char; libc::PATH_MAX as usize + 1];
        let mut len = buf.len();
        if f(pid, &mut responsible, &mut unique, &mut len, buf.as_mut_ptr()) != 0 || buf[0] == 0 {
            return None;
        }
        Some(std::ffi::CStr::from_ptr(buf.as_ptr()).to_string_lossy().into_owned())
    }
}

/// A holder found in a holders directory.
pub struct FoundHolder {
    pub meta: HolderMeta,
    pub meta_path: PathBuf,
    pub link: Result<HolderLink, HolderError>,
}

/// Every holder whose metadata is in `dir`, attached (or why not). Files of holders that are gone
/// (killed before they could clean up) are removed.
pub fn scan(dir: &Path, hello: &Hello, timeout: Duration) -> Vec<FoundHolder> {
    let Ok(entries) = std::fs::read_dir(dir) else { return Vec::new() };
    let mut found = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("json") {
            continue;
        }
        let Some(meta) = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice::<HolderMeta>(&b).ok()) else {
            continue;
        };
        if meta.protocol < protocol::MIN_VERSION {
            found.push(FoundHolder {
                link: Err(HolderError::TooOld { found: meta.protocol, min: protocol::MIN_VERSION }),
                meta,
                meta_path: path,
            });
            continue;
        }
        let socket = PathBuf::from(&meta.socket);
        match HolderLink::attach(&socket, hello, timeout) {
            Err(HolderError::Io(err)) if !process_alive(meta.holder_pid) => {
                let _ = err;
                let _ = std::fs::remove_file(&socket);
                let _ = std::fs::remove_file(&path);
            }
            link => found.push(FoundHolder { meta, meta_path: path, link }),
        }
    }
    found
}

/// Whether a PTY holder or keeper launched from `exe` should disclaim macOS TCC responsibility.
///
/// Packaged builds run inside `<Name>.app/Contents/MacOS/` (or beside a sibling `Fugue Host`),
/// where disclaiming attributes terminal programs to the signed enclosing `.app` bundle instead
/// of whichever launcher started the server (such as launchd or Fugue Agents).
///
/// Standalone dev/test binaries (such as `target/debug/fugue-server` in a checkout or worktree)
/// sit outside any `.app` bundle with no sibling `Fugue Host`: leaving responsibility inherited
/// lets them keep their parent terminal's existing TCC grants instead of prompting on every
/// rebuild or worktree.
pub fn should_disclaim_responsibility(exe: &Path) -> bool {
    if path_qualifies_for_disclaim(exe) {
        return true;
    }
    std::fs::canonicalize(exe)
        .ok()
        .filter(|canon| canon != exe)
        .is_some_and(|canon| path_qualifies_for_disclaim(&canon))
}

fn path_qualifies_for_disclaim(exe: &Path) -> bool {
    is_in_app_bundle_macos(exe) || has_sibling_fugue_host(exe)
}

fn is_in_app_bundle_macos(exe: &Path) -> bool {
    let Some(macos_dir) = exe.parent() else { return false };
    if macos_dir.file_name().and_then(|n| n.to_str()) != Some("MacOS") {
        return false;
    }
    let Some(contents_dir) = macos_dir.parent() else { return false };
    if contents_dir.file_name().and_then(|n| n.to_str()) != Some("Contents") {
        return false;
    }
    let Some(bundle_dir) = contents_dir.parent() else { return false };
    bundle_dir.extension().is_some_and(|e| e.eq_ignore_ascii_case("app"))
        && bundle_dir.file_stem().is_some_and(|s| !s.is_empty())
}

fn has_sibling_fugue_host(exe: &Path) -> bool {
    let Some(dir) = exe.parent() else { return false };
    let host = dir.join("Fugue Host");
    host != exe && host.is_file()
}

/// Whether a process of that pid runs (or is another user's).
pub fn process_alive(pid: i32) -> bool {
    pid > 0 && (unsafe { libc::kill(pid, 0) } == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EPERM))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disclaim_policy_covers_app_bundle_standalone_and_sibling_fugue_host() {
        let dir = std::env::temp_dir().join(format!("fugue-disclaim-policy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        // 1. Inside `<Name>.app/Contents/MacOS/` -> true (even nested helper bundles).
        let in_helper_app = dir.join("Fugue.app/Contents/Helpers/Fugue Server.app/Contents/MacOS/Fugue Server");
        assert!(should_disclaim_responsibility(&in_helper_app));
        let in_plain_app = dir.join("Fugue.app/Contents/MacOS/fugue-server");
        assert!(should_disclaim_responsibility(&in_plain_app));
        // Bare `.app` with empty stem does not qualify.
        assert!(!should_disclaim_responsibility(&dir.join(".app/Contents/MacOS/fugue-server")));

        // 2. Outside `.app` with no sibling `Fugue Host` (dev/test builds) -> false.
        let standalone_dir = dir.join("target/debug");
        std::fs::create_dir_all(&standalone_dir).unwrap();
        let standalone = standalone_dir.join("fugue-server");
        std::fs::write(&standalone, b"").unwrap();
        assert!(!should_disclaim_responsibility(&standalone));

        // 3. Outside `.app` WITH a sibling `Fugue Host` file -> true.
        let sibling_dir = dir.join("with-host");
        std::fs::create_dir_all(&sibling_dir).unwrap();
        let server_with_host = sibling_dir.join("Fugue Server");
        let host_bin = sibling_dir.join("Fugue Host");
        std::fs::write(&server_with_host, b"").unwrap();
        std::fs::write(&host_bin, b"").unwrap();
        assert!(should_disclaim_responsibility(&server_with_host));
        assert!(should_disclaim_responsibility(&sibling_dir.join("fugue-server")));

        // 4. Symlink outside `Contents/MacOS` pointing into `.app/Contents/MacOS/` -> true.
        std::fs::create_dir_all(in_helper_app.parent().unwrap()).unwrap();
        std::fs::write(&in_helper_app, b"").unwrap();
        let helpers_link = dir.join("Fugue.app/Contents/Helpers/fugue-server");
        std::os::unix::fs::symlink("Fugue Server.app/Contents/MacOS/Fugue Server", &helpers_link).unwrap();
        assert!(should_disclaim_responsibility(&helpers_link));

        let _ = std::fs::remove_dir_all(&dir);
    }
}
