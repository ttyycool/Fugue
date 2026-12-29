//! The holder protocol: what a fugue-server and a terminal's holder say to each other over the
//! block's Unix socket. A new terminal starts on the shared host's private launch socket
//! (a socket pair for its first terminal). Before the first request the host sends its PID
//! as four little-endian bytes. The client selects a terminal (0) or app-server keeper (1)
//! with one byte. The two workers then use separate message spaces. Only the launch socket, scoped by the holder fingerprint,
//! uses this preamble. Reattaching to a block still starts directly with Hello.
//!
//! # Framing
//!
//! Every message is an 8-byte header and a payload: `kind: u8`, `flags: u8` (0), two reserved bytes
//! (0), `len: u32` little-endian, then `len` bytes. Control payloads are JSON objects; `Output` is
//! the sequence number of its first byte (`u64` little-endian) followed by the bytes.
//!
//! # Versions
//!
//! Holders run the binary that started them, and an update replaces the file under running holders:
//! a newer server must drive older holders, and a holder started by a newer binary may meet an older
//! server. So:
//!
//! - the header and the kinds `Hello`, `Welcome` and `Refuse` never change;
//! - the server says which versions it speaks (`Hello`/`Spawn`: `min_version..=max_version`), the
//!   holder answers with the highest it also speaks (`Welcome.version`) or `Refuse`;
//! - JSON fields are only ever added, with defaults, and unknown ones are ignored; unknown kinds are
//!   skipped by both sides;
//! - a change that an older peer would misread takes a new version, and both sides keep the code for
//!   every version they still accept ([`MIN_VERSION`]).
//!
//! # Conversation
//!
//! ```text
//! spawn:   server → Spawn(spec)        holder → Welcome + master fd | SpawnFailed
//! attach:  server → Hello              holder → Welcome + master fd | Refuse
//! then:    server → Resume{from_seq}   holder → Output…, Exit (once the output up to the exit is sent)
//!          server → ExitAck | Detach | Hangup
//! ```
//!
//! Version 2 adds the handover to a successor holder (a holder restarted on a newer binary while
//! its program runs on):
//!
//! ```text
//! server → successor: Adopt{from_socket}
//! successor → holder: Hello (2..)      holder → Welcome + master fd
//! successor → holder: Takeover         holder → Handover(state, ring)   [stops reading, unbinds]
//! successor: binds the socket, writes the metadata
//! successor → holder: HandoverDone     old link closes, program untouched (an Exit it reaped in
//!                                      between is sent before it goes)
//! successor → server: Welcome + master fd, then as after a spawn
//! ```
//!
//! A server that lost its host can transfer its retained master to a replacement
//! with Recover + HandoverState on the private launch socket. The replacement begins
//! with an empty ring at the server's last consumed sequence.
//!
//! The master descriptor travels with `Welcome` as `SCM_RIGHTS`. The server writes input, sets the
//! window size and reads the foreground process group and the terminal's mode on it; only the
//! holder reads it, so output has a single reader.

use crate::pty::SpawnRequest;
use serde::{Deserialize, Serialize};
use std::io;
#[cfg(unix)]
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

/// The version this build speaks, on either side. 2: handover to a successor holder.
pub const VERSION: u32 = 2;
/// The first version that can hand its program over to a successor holder.
pub const HANDOVER_VERSION: u32 = 2;
/// The oldest version this build still speaks.
pub const MIN_VERSION: u32 = 1;

pub const HEADER_LEN: usize = 8;
/// The largest payload either side accepts.
pub const MAX_PAYLOAD: usize = 16 << 20;
/// The largest `Output` payload a holder sends.
pub const MAX_OUTPUT_CHUNK: usize = 1 << 20;

/// Message kinds. The numbers are part of the protocol: never reuse or renumber one.
pub mod kind {
    /// server → holder: `Hello`.
    pub const HELLO: u8 = 1;
    /// holder → server: `Welcome`, with the master descriptor.
    pub const WELCOME: u8 = 2;
    /// holder → server: `Refuse` (no version in common).
    pub const REFUSE: u8 = 3;
    /// server → holder (first request on a new terminal connection): `SpawnSpec`.
    pub const SPAWN: u8 = 4;
    /// holder → server: `SpawnFailed`.
    pub const SPAWN_FAILED: u8 = 5;
    /// server → holder: `Resume`.
    pub const RESUME: u8 = 6;
    /// holder → server: `u64` sequence number of the first byte, then output bytes.
    pub const OUTPUT: u8 = 7;
    /// holder → server: `ExitReport`.
    pub const EXIT: u8 = 8;
    /// server → holder: the exit was taken (empty).
    pub const EXIT_ACK: u8 = 9;
    /// server → holder: this server lets go; keep the child running (empty).
    pub const DETACH: u8 = 10;
    /// server → holder: end the child (SIGHUP, then SIGKILL) and exit (empty).
    pub const HANGUP: u8 = 11;
    /// successor → holder (version 2): hand the program over (`Takeover`).
    pub const TAKEOVER: u8 = 12;
    /// holder → successor (version 2): `u32` length of the JSON `HandoverState`, the JSON, then
    /// the ring's bytes.
    pub const HANDOVER: u8 = 13;
    /// successor → holder (version 2): the successor runs; exit without ending the program.
    pub const HANDOVER_DONE: u8 = 14;
    /// server → successor (first request on its launch connection, version 2): `AdoptSpec`.
    pub const ADOPT: u8 = 15;
    /// Server → matching shared host only: replace a dead host using the server's
    /// master descriptor and the last sequence its terminal consumed.
    pub const RECOVER: u8 = 16;
    // ConPTY cannot pass a master descriptor to the server.
    #[cfg(windows)]
    pub const INPUT: u8 = 17;
    #[cfg(windows)]
    pub const RESIZE: u8 = 18;
}

/// successor → holder: hand over.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Takeover {
    pub successor_pid: i32,
}

/// What a holder hands its successor besides the master (which came with `Welcome`) and the ring.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoverState {
    pub block_id: String,
    pub child_pid: i32,
    /// The program's process group (it leads its own session: the same as its pid).
    pub child_pgid: i32,
    #[serde(default)]
    pub exit: Option<ExitReport>,
    #[serde(default)]
    pub exit_acked: bool,
    #[serde(default)]
    pub master_eof: bool,
    /// The sequence number of the ring's first byte.
    pub start_seq: u64,
    pub ring_bytes: usize,
    pub orphan_timeout_ms: u64,
    #[serde(default)]
    pub hang_up_when_orphaned: bool,
    pub created_at_ms: i64,
    /// The metadata as the holder wrote it (command, cwd, size at the start, the server's extra).
    pub meta: HolderMeta,
}

/// server → successor: take over the holder at `from_socket` (the block's socket).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AdoptSpec {
    pub min_version: u32,
    pub max_version: u32,
    #[serde(default)]
    pub server_pid: u32,
    #[serde(default)]
    pub server_version: String,
    pub block_id: String,
    pub from_socket: String,
}

/// server → holder: who is asking, and which versions it speaks.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Hello {
    pub min_version: u32,
    pub max_version: u32,
    #[serde(default)]
    pub server_pid: u32,
    #[serde(default)]
    pub server_version: String,
}

impl Hello {
    pub fn current(server_version: &str) -> Self {
        Self {
            min_version: MIN_VERSION,
            max_version: VERSION,
            server_pid: std::process::id(),
            server_version: server_version.to_string(),
        }
    }
}

/// server → holder: start a terminal.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpawnSpec {
    pub min_version: u32,
    pub max_version: u32,
    #[serde(default)]
    pub server_pid: u32,
    #[serde(default)]
    pub server_version: String,
    pub block_id: String,
    pub request: SpawnRequest,
    /// How much recent output the holder keeps.
    pub ring_bytes: usize,
    /// How long a holder whose child has exited waits for a server to take the exit.
    pub orphan_timeout_ms: u64,
    /// What the server wants kept in the holder's metadata file (session, window, label…).
    #[serde(default)]
    pub extra: serde_json::Value,
    /// Tests: the holder speaks at most this version (as an older holder would).
    #[serde(default)]
    pub cap_version: Option<u32>,
    /// The holder ends its program when its server goes away without `Detach` (for in-process
    /// test servers, whose holders would otherwise outlive the test).
    #[serde(default)]
    pub hang_up_when_orphaned: bool,
    /// Tests: the holder reports this as its code's fingerprint (a holder of other code).
    #[serde(default)]
    pub fingerprint_override: Option<String>,
}

/// holder → server: the holder and its terminal as they are now.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Welcome {
    /// The version both sides speak from here on.
    pub version: u32,
    pub holder_pid: i32,
    pub child_pid: i32,
    pub block_id: String,
    /// The sequence numbers of the oldest byte the holder still keeps and of the next byte.
    pub start_seq: u64,
    pub end_seq: u64,
    /// The child's exit, when it has exited.
    #[serde(default)]
    pub exit: Option<ExitReport>,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub holder_version: String,
    /// The terminal has no writer left (the child and everything it started closed it).
    #[serde(default)]
    pub master_eof: bool,
    /// The holder binary's build (`CFBundleVersion`) and revision (`FugueServerRevision`) when it
    /// runs from an app bundle: tells a holder on an outdated binary.
    #[serde(default)]
    pub holder_build: Option<String>,
    #[serde(default)]
    pub holder_revision: Option<String>,
    /// This holder took over from an earlier one (its program is not its child: an exit code
    /// may be unknown).
    #[serde(default)]
    pub adopted: bool,
    /// The holder code it runs (`holder::FINGERPRINT` of its binary). None from older holders.
    #[serde(default)]
    pub holder_fingerprint: Option<String>,
}

/// holder → server: no version in common.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Refuse {
    pub error: String,
    pub min_version: u32,
    pub max_version: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SpawnFailed {
    pub error: String,
}

/// server → holder: stream output from this sequence number (clamped to what the holder keeps).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Resume {
    pub from_seq: u64,
}

/// How the child ended. `code` is what fugue-server has always reported: the exit status, or 1
/// for a child ended by a signal (portable-pty's rule).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExitReport {
    pub code: i32,
    #[serde(default)]
    pub signal: Option<i32>,
    /// The output sequence number when the child had exited and its output was read.
    #[serde(default)]
    pub at_seq: u64,
    /// The code is not known: a successor holder, which is not the program's parent, saw it go
    /// (`code` is then -1).
    #[serde(default)]
    pub unknown: bool,
}

impl ExitReport {
    /// From a `waitpid` status.
    #[cfg(unix)]
    pub fn from_wait_status(status: i32, at_seq: u64) -> Self {
        if status == UNKNOWN_STATUS {
            Self { code: -1, signal: None, at_seq, unknown: true }
        } else if libc::WIFEXITED(status) {
            Self { code: libc::WEXITSTATUS(status), signal: None, at_seq, unknown: false }
        } else if libc::WIFSIGNALED(status) {
            Self { code: 1, signal: Some(libc::WTERMSIG(status)), at_seq, unknown: false }
        } else {
            Self { code: 1, signal: None, at_seq, unknown: false }
        }
    }
}

/// The "status" a successor holder's watcher reports: the program is gone, how is not known.
pub const UNKNOWN_STATUS: i32 = i32::MIN;

/// A `Handover` message's payload.
pub fn handover_payload(state: &HandoverState, ring: &[u8]) -> Vec<u8> {
    let json = serde_json::to_vec(state).unwrap_or_default();
    let mut out = Vec::with_capacity(4 + json.len() + ring.len());
    out.extend_from_slice(&(json.len() as u32).to_le_bytes());
    out.extend_from_slice(&json);
    out.extend_from_slice(ring);
    out
}

/// A `Handover` message's state and ring bytes.
pub fn parse_handover(payload: &[u8]) -> io::Result<(HandoverState, &[u8])> {
    let bad = |what: &str| io::Error::new(io::ErrorKind::InvalidData, format!("handover: {what}"));
    if payload.len() < 4 {
        return Err(bad("too short"));
    }
    let len = u32::from_le_bytes(payload[..4].try_into().unwrap()) as usize;
    let json = payload.get(4..4 + len).ok_or_else(|| bad("state cut short"))?;
    let state: HandoverState = serde_json::from_slice(json).map_err(|e| bad(&e.to_string()))?;
    Ok((state, &payload[4 + len..]))
}

/// The holder's metadata file (`<holders dir>/<block uuid>.json`): enough for a server that finds
/// the holder without a handoff to rebuild its block.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HolderMeta {
    pub protocol: u32,
    #[serde(default)]
    pub holder_version: String,
    pub block_id: String,
    pub holder_pid: i32,
    pub child_pid: i32,
    pub socket: String,
    #[serde(default)]
    pub created_at_ms: i64,
    #[serde(default)]
    pub command: Option<Vec<String>>,
    #[serde(default)]
    pub cwd: String,
    #[serde(default)]
    pub cols: u16,
    #[serde(default)]
    pub rows: u16,
    /// The server's own fields (session, window, label at the start).
    #[serde(default)]
    pub extra: serde_json::Value,
    /// The holder code it runs (`holder::FINGERPRINT`). None from older holders.
    #[serde(default)]
    pub fingerprint: Option<String>,
}

/// The version both sides speak, when there is one: the highest in both ranges.
pub fn negotiate(peer_min: u32, peer_max: u32, own_min: u32, own_max: u32) -> Option<u32> {
    let high = peer_max.min(own_max);
    let low = peer_min.max(own_min);
    (high >= low).then_some(high)
}

/// One message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Message {
    pub kind: u8,
    pub payload: Vec<u8>,
}

impl Message {
    pub fn new(kind: u8, payload: Vec<u8>) -> Self {
        Self { kind, payload }
    }

    pub fn json<T: Serialize>(kind: u8, value: &T) -> Self {
        Self::new(kind, serde_json::to_vec(value).unwrap_or_else(|_| b"{}".to_vec()))
    }

    pub fn empty(kind: u8) -> Self {
        Self::new(kind, Vec::new())
    }

    pub fn output(seq: u64, data: &[u8]) -> Self {
        let mut payload = Vec::with_capacity(8 + data.len());
        payload.extend_from_slice(&seq.to_le_bytes());
        payload.extend_from_slice(data);
        Self::new(kind::OUTPUT, payload)
    }

    pub fn parse_json<T: for<'de> Deserialize<'de>>(&self) -> io::Result<T> {
        serde_json::from_slice(&self.payload).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
    }

    /// An `Output` message's sequence number and bytes.
    pub fn as_output(&self) -> Option<(u64, &[u8])> {
        if self.kind != kind::OUTPUT || self.payload.len() < 8 {
            return None;
        }
        let seq = u64::from_le_bytes(self.payload[..8].try_into().ok()?);
        Some((seq, &self.payload[8..]))
    }

    /// Header and payload, ready to write.
    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(HEADER_LEN + self.payload.len());
        self.encode_into(&mut out);
        out
    }

    pub fn encode_into(&self, out: &mut Vec<u8>) {
        out.push(self.kind);
        out.extend_from_slice(&[0, 0, 0]);
        out.extend_from_slice(&(self.payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&self.payload);
    }
}

/// Takes one whole message off the front of `buf`, if it holds one.
pub fn take_message(buf: &mut Vec<u8>) -> io::Result<Option<Message>> {
    if buf.len() < HEADER_LEN {
        return Ok(None);
    }
    let len = u32::from_le_bytes(buf[4..8].try_into().unwrap()) as usize;
    if len > MAX_PAYLOAD {
        return Err(io::Error::new(io::ErrorKind::InvalidData, format!("holder message of {len} bytes")));
    }
    if buf.len() < HEADER_LEN + len {
        return Ok(None);
    }
    let kind = buf[0];
    let payload = buf[HEADER_LEN..HEADER_LEN + len].to_vec();
    buf.drain(..HEADER_LEN + len);
    Ok(Some(Message { kind, payload }))
}

/// Writes all of `bytes` on a blocking socket.
#[cfg(unix)]
pub fn write_all(fd: RawFd, mut bytes: &[u8]) -> io::Result<()> {
    while !bytes.is_empty() {
        let n = unsafe { libc::send(fd, bytes.as_ptr().cast(), bytes.len(), send_flags()) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
        bytes = &bytes[n as usize..];
    }
    Ok(())
}

/// `send(2)` flags: no SIGPIPE where the platform has a flag for it (macOS sets `SO_NOSIGPIPE`).
#[cfg(unix)]
pub(crate) fn send_flags() -> libc::c_int {
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        libc::MSG_NOSIGNAL
    }
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    {
        0
    }
}

/// No SIGPIPE when the peer has gone (macOS; Linux uses `MSG_NOSIGNAL` per call).
#[cfg(unix)]
pub fn no_sigpipe(fd: RawFd) {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    unsafe {
        let one: libc::c_int = 1;
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            (&one as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    let _ = fd;
}

#[cfg(unix)]
pub(crate) fn set_cloexec(fd: RawFd) {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFD);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFD, flags | libc::FD_CLOEXEC);
        }
    }
}

#[cfg(unix)]
pub(crate) fn set_nonblocking(fd: RawFd, on: bool) -> io::Result<()> {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL);
        if flags < 0 {
            return Err(io::Error::last_os_error());
        }
        let next = if on { flags | libc::O_NONBLOCK } else { flags & !libc::O_NONBLOCK };
        if libc::fcntl(fd, libc::F_SETFL, next) < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Sends `bytes` with descriptor `pass` attached (`SCM_RIGHTS`). Returns how many bytes went out
/// (the descriptor goes with the first of them).
#[cfg(unix)]
pub fn send_with_fd(fd: RawFd, bytes: &[u8], pass: RawFd) -> io::Result<usize> {
    unsafe {
        let space = libc::CMSG_SPACE(std::mem::size_of::<RawFd>() as u32) as usize;
        let mut control = vec![0u8; space];
        let mut iov = libc::iovec { iov_base: bytes.as_ptr() as *mut libc::c_void, iov_len: bytes.len() };
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr().cast();
        msg.msg_controllen = space as _;
        let cmsg = libc::CMSG_FIRSTHDR(&msg);
        (*cmsg).cmsg_level = libc::SOL_SOCKET;
        (*cmsg).cmsg_type = libc::SCM_RIGHTS;
        (*cmsg).cmsg_len = libc::CMSG_LEN(std::mem::size_of::<RawFd>() as u32) as _;
        std::ptr::write_unaligned(libc::CMSG_DATA(cmsg) as *mut RawFd, pass);
        loop {
            let n = libc::sendmsg(fd, &msg, send_flags());
            if n >= 0 {
                return Ok(n as usize);
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }
}

/// Receives into `buf`, keeping any descriptors that came along (close-on-exec).
#[cfg(unix)]
pub fn recv_with_fds(fd: RawFd, buf: &mut [u8], fds: &mut Vec<OwnedFd>) -> io::Result<usize> {
    unsafe {
        let space = libc::CMSG_SPACE((4 * std::mem::size_of::<RawFd>()) as u32) as usize;
        let mut control = vec![0u8; space];
        let mut iov = libc::iovec { iov_base: buf.as_mut_ptr().cast(), iov_len: buf.len() };
        let mut msg: libc::msghdr = std::mem::zeroed();
        msg.msg_iov = &mut iov;
        msg.msg_iovlen = 1;
        msg.msg_control = control.as_mut_ptr().cast();
        msg.msg_controllen = space as _;
        #[cfg(any(target_os = "linux", target_os = "android"))]
        let flags = libc::MSG_CMSG_CLOEXEC;
        #[cfg(not(any(target_os = "linux", target_os = "android")))]
        let flags = 0;
        let n = loop {
            let n = libc::recvmsg(fd, &mut msg, flags);
            if n >= 0 {
                break n as usize;
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        };
        let mut cmsg = libc::CMSG_FIRSTHDR(&msg);
        while !cmsg.is_null() {
            if (*cmsg).cmsg_level == libc::SOL_SOCKET && (*cmsg).cmsg_type == libc::SCM_RIGHTS {
                let data = libc::CMSG_DATA(cmsg);
                let header = libc::CMSG_LEN(0) as usize;
                let count = ((*cmsg).cmsg_len as usize).saturating_sub(header) / std::mem::size_of::<RawFd>();
                for i in 0..count {
                    let raw = std::ptr::read_unaligned((data as *const RawFd).add(i));
                    set_cloexec(raw);
                    fds.push(OwnedFd::from_raw_fd(raw));
                }
            }
            cmsg = libc::CMSG_NXTHDR(&msg, cmsg);
        }
        Ok(n)
    }
}

/// Reads one whole message from a blocking socket, keeping descriptors that come with it.
/// `pending` holds bytes read past an earlier message. None at the end of the stream.
#[cfg(unix)]
pub fn read_message(fd: RawFd, pending: &mut Vec<u8>, fds: &mut Vec<OwnedFd>) -> io::Result<Option<Message>> {
    let mut chunk = vec![0u8; 64 * 1024];
    loop {
        if let Some(message) = take_message(pending)? {
            return Ok(Some(message));
        }
        let n = recv_with_fds(fd, &mut chunk, fds)?;
        if n == 0 {
            return if pending.is_empty() {
                Ok(None)
            } else {
                Err(io::Error::new(io::ErrorKind::UnexpectedEof, "holder message cut short"))
            };
        }
        pending.extend_from_slice(&chunk[..n]);
    }
}

/// Sets how long a blocking read on `fd` may wait (None: forever).
#[cfg(unix)]
pub fn set_read_timeout(fd: &impl AsRawFd, timeout: Option<std::time::Duration>) {
    let tv = match timeout {
        Some(d) => libc::timeval { tv_sec: d.as_secs() as _, tv_usec: d.subsec_micros() as _ },
        None => libc::timeval { tv_sec: 0, tv_usec: 0 },
    };
    unsafe {
        libc::setsockopt(
            fd.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&tv as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn messages_round_trip_through_the_framing() {
        let mut buf = Vec::new();
        Message::json(kind::RESUME, &Resume { from_seq: 42 }).encode_into(&mut buf);
        Message::output(7, b"hello").encode_into(&mut buf);
        Message::empty(kind::DETACH).encode_into(&mut buf);
        // Cut short: nothing yet.
        let mut partial = buf[..5].to_vec();
        assert!(take_message(&mut partial).unwrap().is_none());

        let first = take_message(&mut buf).unwrap().unwrap();
        assert_eq!(first.kind, kind::RESUME);
        assert_eq!(first.parse_json::<Resume>().unwrap().from_seq, 42);
        let second = take_message(&mut buf).unwrap().unwrap();
        assert_eq!(second.as_output(), Some((7, &b"hello"[..])));
        let third = take_message(&mut buf).unwrap().unwrap();
        assert_eq!(third, Message::empty(kind::DETACH));
        assert!(buf.is_empty());
    }

    #[test]
    fn an_oversized_message_is_refused() {
        let mut buf = vec![kind::OUTPUT, 0, 0, 0];
        buf.extend_from_slice(&((MAX_PAYLOAD as u32) + 1).to_le_bytes());
        assert!(take_message(&mut buf).is_err());
    }

    #[test]
    fn versions_meet_at_the_highest_both_speak() {
        assert_eq!(negotiate(1, 2, 1, 2), Some(2));
        assert_eq!(negotiate(1, 1, 1, 1), Some(1));
        // A newer server (1..=3) and an older holder (1..=1).
        assert_eq!(negotiate(1, 3, 1, 1), Some(1));
        // An older server meets a newer holder that still speaks its version.
        assert_eq!(negotiate(1, 1, 1, 2), Some(1));
        // A holder too old for the server: nothing in common.
        assert_eq!(negotiate(2, 3, 1, 1), None);
        assert_eq!(negotiate(1, 1, 2, 2), None);
    }

    #[test]
    fn unknown_fields_and_missing_optional_ones_decode() {
        let welcome: Welcome = serde_json::from_str(
            r#"{"version":1,"holder_pid":5,"child_pid":6,"block_id":"block:X","start_seq":0,"end_seq":9,"from_the_future":true}"#,
        )
        .unwrap();
        assert_eq!(welcome.end_seq, 9);
        assert!(welcome.exit.is_none());
    }

    #[test]
    #[cfg(unix)]
    fn a_descriptor_crosses_a_socket_pair() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;
        let (a, b) = UnixStream::pair().unwrap();
        let (mut pipe_r, mut pipe_w) = {
            let mut fds = [0; 2];
            assert_eq!(unsafe { libc::pipe(fds.as_mut_ptr()) }, 0);
            unsafe { (std::fs::File::from_raw_fd(fds[0]), std::fs::File::from_raw_fd(fds[1])) }
        };
        let bytes = Message::json(kind::RESUME, &Resume { from_seq: 1 }).encode();
        let sent = send_with_fd(a.as_raw_fd(), &bytes, pipe_w.as_raw_fd()).unwrap();
        assert_eq!(sent, bytes.len());
        let mut pending = Vec::new();
        let mut fds = Vec::new();
        let got = read_message(b.as_raw_fd(), &mut pending, &mut fds).unwrap().unwrap();
        assert_eq!(got.kind, kind::RESUME);
        assert_eq!(fds.len(), 1);
        let mut passed = std::fs::File::from(fds.pop().unwrap());
        passed.write_all(b"via fd").unwrap();
        drop(passed);
        pipe_w.flush().unwrap();
        drop(pipe_w);
        let mut out = String::new();
        pipe_r.read_to_string(&mut out).unwrap();
        assert_eq!(out, "via fd");
    }
}

#[cfg(test)]
mod handover_tests {
    use super::*;

    #[test]
    fn a_handover_payload_carries_its_state_and_ring() {
        let state = HandoverState {
            block_id: "block:A".into(),
            child_pid: 7,
            child_pgid: 7,
            exit: None,
            exit_acked: false,
            master_eof: false,
            start_seq: 40,
            ring_bytes: 1024,
            orphan_timeout_ms: 5,
            hang_up_when_orphaned: false,
            created_at_ms: 1,
            meta: serde_json::from_value(serde_json::json!({
                "protocol": 2, "block_id": "block:A", "holder_pid": 6, "child_pid": 7, "socket": "/s",
            }))
            .unwrap(),
        };
        let payload = handover_payload(&state, b"ring bytes");
        let (back, ring) = parse_handover(&payload).unwrap();
        assert_eq!((back.child_pid, back.start_seq), (7, 40));
        assert_eq!(ring, b"ring bytes");
        assert!(parse_handover(&payload[..6]).is_err());
        #[cfg(unix)]
        assert_eq!(ExitReport::from_wait_status(UNKNOWN_STATUS, 3), ExitReport { code: -1, signal: None, at_seq: 3, unknown: true });
    }
}
