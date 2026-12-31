//! `UnixLineControlClient`: one JSON line to a control socket (the app's `<pid>.sock` or
//! fugue-server's `control.sock`; its named pipe on Windows), one JSON line back; or an `events`
//! stream. Socket discovery and its checks (a private directory and socket owned by this user,
//! a peer of the same user) are the Swift CLI's.

use crate::failure::{as_bool, as_int, Failure, Result};
use crate::request::{Request, PROTOCOL_VERSION, SOCKET_ENV, STATE_DIR_ENV};
use crate::state_dir::Env;
use serde_json::{Map, Value};
use std::io::{Read, Write};
use std::sync::mpsc;
use std::time::{Duration, Instant};

pub const MAXIMUM_REQUEST: usize = 1_048_576;
pub const MAXIMUM_RESPONSE: usize = 8_388_608;

pub trait Stream: Read + Write + Send {}
impl<T: Read + Write + Send> Stream for T {}

#[cfg(unix)]
pub fn uid() -> u32 {
    unsafe { libc::getuid() }
}

#[cfg(not(unix))]
pub fn uid() -> u32 {
    0
}

/// `/tmp/fugue-<uid>`: where the app and this Mac's server keep their sockets.
pub fn directory() -> String {
    format!("/tmp/fugue-{}", uid())
}

/// `unix:///absolute/path` or an absolute path (a `\\.\pipe\…` name on Windows).
pub fn file_path(value: &str) -> Result<String> {
    let path = if let Some(rest) = value.strip_prefix("unix:") {
        // URLComponents: `unix:/path`, `unix:///path`; never a host, user, port, query or fragment.
        if rest.contains(['?', '#']) {
            return Err(Failure::new("Use a local unix:///absolute/path endpoint"));
        }
        match rest.strip_prefix("//") {
            Some(after) => {
                let slash = after.find('/').unwrap_or(after.len());
                if !after[..slash].is_empty() {
                    return Err(Failure::new("Use a local unix:///absolute/path endpoint"));
                }
                percent_decode(&after[slash..])
            }
            None => percent_decode(rest),
        }
    } else {
        value.to_string()
    };
    let absolute = path.starts_with('/')
        || (cfg!(windows) && (path.starts_with(r"\\.\pipe\") || crate::request::is_absolute_path(&path)));
    if !absolute || path.contains('\0') {
        return Err(Failure::new("Use an absolute socket path or unix:///absolute/path endpoint"));
    }
    Ok(path)
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(b) = u8::from_str_radix(&s[i + 1..i + 3], 16) {
                out.push(b);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Kind {
    Dir,
    Socket,
    File,
}

/// `owned(path, type:, privateMode:)`: this user's, of that type, and (private) no group or
/// other permissions. Always true on Windows, where the pipe's ACL does this job.
#[cfg(unix)]
pub fn owned(path: &str, kind: Kind, private: bool) -> bool {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};
    let Ok(meta) = std::fs::symlink_metadata(path) else { return false };
    let ft = meta.file_type();
    let type_ok = match kind {
        Kind::Dir => ft.is_dir(),
        Kind::Socket => ft.is_socket(),
        Kind::File => ft.is_file(),
    };
    meta.uid() == uid() && type_ok && (!private || meta.mode() & 0o077 == 0)
}

#[cfg(not(unix))]
pub fn owned(path: &str, kind: Kind, _private: bool) -> bool {
    match kind {
        Kind::Socket => path.starts_with(r"\\.\pipe\") || std::path::Path::new(path).exists(),
        Kind::Dir => std::path::Path::new(path).is_dir(),
        Kind::File => std::path::Path::new(path).is_file(),
    }
}

pub fn check_parent(path: &str) -> Result<()> {
    if cfg!(windows) {
        return Ok(());
    }
    let parent = std::path::Path::new(path).parent().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
    let parent = if parent.is_empty() { "/".to_string() } else { parent };
    if !owned(&parent, Kind::Dir, true) {
        return Err(Failure::new("The control socket needs a private directory owned by this user"));
    }
    Ok(())
}

#[cfg(unix)]
fn peer_is_same_user(stream: &std::os::unix::net::UnixStream) -> bool {
    use std::os::fd::AsRawFd;
    let fd = stream.as_raw_fd();
    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd", target_os = "openbsd", target_os = "netbsd"))]
    {
        let mut uid_out: libc::uid_t = 0;
        let mut gid: libc::gid_t = 0;
        unsafe { libc::getpeereid(fd, &mut uid_out, &mut gid) == 0 && uid_out == uid() }
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    {
        let mut cred = libc::ucred { pid: 0, uid: 0, gid: 0 };
        let mut len = std::mem::size_of::<libc::ucred>() as libc::socklen_t;
        let rc = unsafe {
            libc::getsockopt(fd, libc::SOL_SOCKET, libc::SO_PEERCRED, &mut cred as *mut _ as *mut libc::c_void, &mut len)
        };
        rc == 0 && cred.uid == uid()
    }
}

/// Opens a connection to a control endpoint. `timeout` bounds reads and writes.
pub fn connect(path: &str, timeout: Option<Duration>) -> Result<Box<dyn Stream>> {
    #[cfg(unix)]
    {
        let stream = std::os::unix::net::UnixStream::connect(path)
            .map_err(|_| Failure::new("Fugue is not running at this socket"))?;
        let _ = stream.set_read_timeout(timeout);
        let _ = stream.set_write_timeout(timeout);
        if !peer_is_same_user(&stream) {
            return Err(Failure::new("The control connection belongs to another user"));
        }
        Ok(Box::new(stream))
    }
    #[cfg(windows)]
    {
        let _ = timeout;
        // ERROR_PIPE_BUSY: every instance is taken for a moment; try again shortly.
        let mut attempts = 0;
        loop {
            match std::fs::OpenOptions::new().read(true).write(true).open(path) {
                Ok(file) => return Ok(Box::new(file)),
                Err(e) if e.raw_os_error() == Some(231) && attempts < 20 => {
                    attempts += 1;
                    std::thread::sleep(Duration::from_millis(50));
                }
                Err(_) => return Err(Failure::new("Fugue is not running at this socket")),
            }
        }
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = (path, timeout);
        Err(Failure::new("Fugue is not running at this socket"))
    }
}

/// Connects, checks ownership, and sends one bounded request line.
pub fn connect_and_send(request: &Request, path: &str, timeout_seconds: u64) -> Result<Box<dyn Stream>> {
    let effective = if request.waits_for_feishu() { timeout_seconds.max(FEISHU_REPLY_SECONDS) } else { timeout_seconds };
    connect_and_send_within(request, path, Duration::from_secs(effective))
}

/// `connect_and_send` with exactly this deadline on each read and write (a hook's own budget).
pub fn connect_and_send_within(request: &Request, path: &str, timeout: Duration) -> Result<Box<dyn Stream>> {
    let resolved = file_path(path)?;
    check_parent(&resolved)?;
    if !owned(&resolved, Kind::Socket, true) {
        return Err(Failure::new("Fugue is not running at this socket"));
    }
    let mut stream = connect(&resolved, Some(timeout.max(Duration::from_millis(1))))?;
    let mut bytes = request.encode().into_bytes();
    if bytes.len() > MAXIMUM_REQUEST {
        return Err(Failure::new("The request is too large"));
    }
    bytes.push(b'\n');
    stream
        .write_all(&bytes)
        .map_err(|_| Failure::new("The Fugue connection ended while writing"))?;
    Ok(stream)
}

pub(crate) const REPLY_DEADLINE_ERROR: &str = "Fugue did not reply before the connection deadline";

pub fn read_line(stream: &mut dyn Stream, maximum: usize) -> Result<Vec<u8>> {
    let mut data = Vec::new();
    let mut buffer = [0u8; 4096];
    while data.len() <= maximum {
        let want = buffer.len().min(maximum + 1 - data.len());
        let n = match stream.read(&mut buffer[..want]) {
            Ok(n) => n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => 0,
        };
        if n == 0 {
            return Err(Failure::new(REPLY_DEADLINE_ERROR));
        }
        let start = data.len();
        data.extend_from_slice(&buffer[..n]);
        if let Some(pos) = data[start..].iter().position(|b| *b == b'\n') {
            let end = start + pos;
            if end > maximum {
                break;
            }
            data.truncate(end);
            return Ok(data);
        }
    }
    Err(Failure::new("The control message is too large"))
}

/// `parseResponse`: the reply object, or the failure it reports (with its extra fields).
pub fn parse_response(data: &[u8]) -> Result<Value> {
    // JSONSerialization's own error for text that is not JSON.
    let value: Value = serde_json::from_slice(data)
        .map_err(|_| Failure::new("The data couldn\u{2019}t be read because it isn\u{2019}t in the correct format."))?;
    if !value.is_object() || value.get("protocol").and_then(as_int) != Some(PROTOCOL_VERSION) {
        return Err(Failure::new("Unsupported Fugue control response"));
    }
    if value.get("ok").and_then(as_bool) != Some(true) {
        let details = error_details(&value);
        let message = value.get("error").and_then(Value::as_str).unwrap_or("Fugue rejected the command").to_string();
        return Err(Failure::with_details(message, details));
    }
    Ok(value)
}

/// The fields of an error reply besides `ok`, `protocol` and `error`, read as
/// `ControlResponseEnvelope` reads them (numbers become doubles); none when `ok` is not a boolean.
fn error_details(value: &Value) -> Option<Map<String, Value>> {
    let map = value.as_object()?;
    if !map.get("ok").is_some_and(Value::is_boolean) {
        return None;
    }
    let mut extra = Map::new();
    for (k, v) in map {
        if k != "ok" && k != "protocol" && k != "error" {
            extra.insert(k.clone(), crate::json::as_configuration_value(v));
        }
    }
    (!extra.is_empty()).then_some(extra)
}

/// The usual deadline for a reply, and the one for a request answered only after talking to
/// Feishu (`Request::waits_for_feishu`).
pub const LOCAL_REPLY_SECONDS: u64 = 3;
pub const FEISHU_REPLY_SECONDS: u64 = 30;

/// How long `exchange` waits for the reply to `request`.
pub fn reply_deadline_seconds(request: &Request) -> u64 {
    if request.op == "feishu" && request.action.as_deref() == Some("trigger_reply") {
        // Up to three consecutive 15-second deliveries.
        55
    } else if request.waits_for_feishu() {
        FEISHU_REPLY_SECONDS
    } else {
        LOCAL_REPLY_SECONDS
    }
}

pub fn exchange(request: &Request, path: &str) -> Result<Value> {
    let mut stream = connect_and_send(request, path, reply_deadline_seconds(request))?;
    let line = read_line(stream.as_mut(), MAXIMUM_RESPONSE)?;
    parse_response(&line)
}

/// `exchange` with the caller's own deadline (`exchange(_:path:timeoutMilliseconds:)`).
pub fn exchange_within(request: &Request, path: &str, timeout: Duration) -> Result<Value> {
    let mut stream = connect_and_send_within(request, path, timeout)?;
    let line = read_line(stream.as_mut(), MAXIMUM_RESPONSE)?;
    parse_response(&line)
}

/// Reads newline-delimited messages from a stream connection on a thread, so `next` can wait
/// with a deadline on every platform.
pub struct LineReader {
    rx: mpsc::Receiver<std::result::Result<Vec<u8>, ()>>,
}

impl LineReader {
    pub fn new(mut stream: Box<dyn Stream>) -> Self {
        let (tx, rx) = mpsc::channel();
        std::thread::spawn(move || {
            let mut buffer: Vec<u8> = Vec::new();
            let mut chunk = vec![0u8; 65536];
            loop {
                while let Some(pos) = buffer.iter().position(|b| *b == b'\n') {
                    let line: Vec<u8> = buffer.drain(..=pos).take(pos).collect();
                    if tx.send(Ok(line)).is_err() {
                        return;
                    }
                }
                if buffer.len() > MAXIMUM_RESPONSE {
                    let _ = tx.send(Err(()));
                    return;
                }
                match stream.read(&mut chunk) {
                    Ok(0) => {
                        let _ = tx.send(Err(()));
                        return;
                    }
                    Ok(n) => buffer.extend_from_slice(&chunk[..n]),
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => continue,
                    Err(_) => {
                        let _ = tx.send(Err(()));
                        return;
                    }
                }
            }
        });
        LineReader { rx }
    }

    /// The next line; None when `timeout` passes first; an error when the connection ends.
    pub fn next(&self, timeout: Option<Duration>) -> Result<Option<Vec<u8>>> {
        let got = match timeout {
            None => self.rx.recv().map_err(|_| ()),
            Some(t) => match self.rx.recv_timeout(t) {
                Ok(v) => Ok(v),
                Err(mpsc::RecvTimeoutError::Timeout) => return Ok(None),
                Err(mpsc::RecvTimeoutError::Disconnected) => Err(()),
            },
        };
        match got {
            Ok(Ok(line)) => Ok(Some(line)),
            _ => Err(Failure::new("The Fugue connection ended")),
        }
    }
}

/// Opens an `events` stream; the first line acknowledges it.
pub fn open_stream(request: &Request, path: &str) -> Result<(LineReader, Value)> {
    let stream = connect_and_send(request, path, 3)?;
    #[cfg(unix)]
    let stream = clear_read_timeout(stream);
    let reader = LineReader::new(stream);
    let first = reader
        .next(Some(Duration::from_secs(10)))?
        .ok_or_else(|| Failure::new("Fugue did not reply before the connection deadline"))?;
    let ack = parse_response(&first)?;
    Ok((reader, ack))
}

#[cfg(unix)]
fn clear_read_timeout(stream: Box<dyn Stream>) -> Box<dyn Stream> {
    // The stream thread waits as long as the events last; reads with a timeout just retry.
    stream
}

/// fugue-server's control socket refusing a command only the app serves.
pub fn is_server_only_refusal(failure: &Failure) -> bool {
    failure.message.starts_with("unsupported op on server")
}

/// The running app's own control socket when `excluded` is another one.
pub fn discover_app(excluded: &str, env: &Env) -> Option<String> {
    let mut without = env.clone();
    without.remove(SOCKET_ENV);
    let found = discover(&without).ok()?;
    let a = crate::state_dir::resolve_symlinks(std::path::Path::new(&found));
    let b = crate::state_dir::resolve_symlinks(std::path::Path::new(excluded));
    (normalize(&a) != normalize(&b)).then_some(found)
}

fn normalize(p: &std::path::Path) -> std::path::PathBuf {
    p.components().collect()
}

#[cfg(unix)]
fn pid_alive(pid: i32) -> bool {
    unsafe { libc::kill(pid, 0) == 0 }
}

/// `FUGUE_SOCKET`, else `FUGUE_STATE_DIR`'s `control.sock`, else the only running app's socket,
/// else fugue-server's control socket.
pub fn discover(env: &Env) -> Result<String> {
    if let Some(inherited) = env.get(SOCKET_ENV).filter(|s| !s.is_empty()) {
        return Ok(inherited.clone());
    }
    if let Some(raw) = env.get(STATE_DIR_ENV).filter(|s| !s.is_empty()) {
        let dir = crate::state_dir::resolve(raw, false)?;
        return Ok(crate::state_dir::control_socket(&dir));
    }
    #[cfg(windows)]
    {
        let user: String = std::env::var("USERNAME")
            .unwrap_or_else(|_| "user".to_string())
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
            .collect();
        return Ok(format!(r"\\.\pipe\fugue-{user}-control"));
    }
    #[cfg(unix)]
    {
        let dir = directory();
        let mut candidates: Vec<String> = Vec::new();
        if owned(&dir, Kind::Dir, true) {
            let mut names: Vec<String> = std::fs::read_dir(&dir)
                .map(|it| it.filter_map(|e| e.ok()).map(|e| e.file_name().to_string_lossy().into_owned()).collect())
                .unwrap_or_default();
            names.sort();
            for name in names.iter().filter(|n| n.ends_with(".json")) {
                let path = format!("{dir}/{name}");
                if !owned(&path, Kind::File, true) {
                    continue;
                }
                let Ok(data) = std::fs::read(&path) else { continue };
                let Ok(record) = serde_json::from_slice::<Value>(&data) else { continue };
                let Some(pid) = record.get("pid").and_then(as_int).filter(|p| *p > 0 && *p <= i32::MAX as i64) else { continue };
                let Some(socket) = record.get("socket").and_then(Value::as_str) else { continue };
                if pid_alive(pid as i32) && socket == format!("{dir}/{pid}.sock") && owned(socket, Kind::Socket, true) {
                    candidates.push(socket.to_string());
                }
            }
        } else if cfg!(target_os = "macos") {
            return Err(Failure::new("No running Fugue app; open Fugue first"));
        }
        if candidates.len() == 1 {
            return Ok(candidates.remove(0));
        }
        if candidates.is_empty() {
            // No Fugue app, but `fugue-server` runs: its control socket speaks the same protocol.
            for control in server_control_candidates(&dir) {
                if owned(&control, Kind::Socket, true) {
                    return Ok(control);
                }
            }
        }
        Err(Failure::new(if candidates.is_empty() {
            "No running Fugue app or server; open Fugue first"
        } else {
            "Several Fugue apps are running; pass --socket or run the command inside the intended terminal"
        }))
    }
    #[cfg(not(any(unix, windows)))]
    {
        Err(Failure::new("No running Fugue app or server; open Fugue first"))
    }
}

/// Where this machine's fugue-server keeps `control.sock`: `/tmp/fugue-<uid>` (macOS), and on
/// Linux also `$XDG_RUNTIME_DIR/fugue` and the state directory a devbox server uses.
#[cfg(unix)]
fn server_control_candidates(dir: &str) -> Vec<String> {
    let mut out = vec![format!("{dir}/control.sock")];
    if cfg!(target_os = "linux") {
        if let Ok(rt) = std::env::var("XDG_RUNTIME_DIR") {
            if rt.starts_with('/') {
                out.push(format!("{}/fugue/control.sock", rt.trim_end_matches('/')));
            }
        }
        if let Ok(state) = std::env::var("XDG_STATE_HOME") {
            if state.starts_with('/') {
                out.push(format!("{}/fugue/control.sock", state.trim_end_matches('/')));
            }
        }
        if let Ok(home) = std::env::var("HOME") {
            if home.starts_with('/') {
                out.push(format!("{}/.local/state/fugue/control.sock", home.trim_end_matches('/')));
            }
        }
    }
    out
}

/// Waits until `deadline`; None means forever.
pub fn remaining(deadline: Option<Instant>) -> Option<Duration> {
    deadline.map(|d| d.saturating_duration_since(Instant::now()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn requests_that_wait_on_feishu_get_the_long_reply_deadline() {
        let new_with = |args: Value| Request { op: "new".into(), args: args.as_object().cloned(), ..Default::default() };
        assert_eq!(reply_deadline_seconds(&Request::op("feishu")), 30);
        assert_eq!(reply_deadline_seconds(&new_with(json!({"feishu_chat_id": "oc_dispatch"}))), 30);
        // Opening a tab without asking Feishu about a group keeps the short local deadline.
        assert_eq!(reply_deadline_seconds(&Request::op("new")), 3);
        assert_eq!(reply_deadline_seconds(&new_with(json!({"no_feishu_route": true}))), 3);
        assert_eq!(reply_deadline_seconds(&Request::op("list")), 3);
    }
}
