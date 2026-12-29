//! Up to two detached processes per holders directory, shared across server restarts: one for
//! the terminals, one for the hosted app-servers (`Endpoint`). Only new workers use a host's
//! private rendezvous socket. Each accepted connection becomes that worker's existing protocol
//! connection. Reattachment still uses the worker's own socket.
//!
//! A worker owns one app-server or one terminal, including a terminal's blocking burst reader
//! and handover. Long writes, a stalled reader or a slow spawn cannot hold up a sibling. The host sleeps until a new
//! connection arrives or a worker finishes, and exits when the last worker has finished.

use super::run::{Holder, HolderIdentity, SUBCOMMAND};
use super::{protocol, spawn_detached, FINGERPRINT};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

/// The server provides the keeper implementation so this crate stays independent
/// of the app-server protocol. This selector exists only on the fingerprinted socket.
pub type Keeper = fn(UnixStream, &Path) -> io::Result<()>;
const TERMINAL: u8 = 0;
const KEEPER: u8 = 1;

/// Which host a worker joins. Terminals and app-servers do not share one: terminals can be
/// handed to a new host at any time, an app-server only ends. An app-server that stays would keep
/// the old host alive, and macOS goes on answering for the programs that host started by the app
/// it runs from for as long as it lives, wherever they were handed since (see [`displaced`]).
#[derive(Clone, Copy)]
enum Endpoint {
    Terminals,
    AppServers,
}

impl Endpoint {
    fn socket(self, dir: &Path) -> PathBuf {
        let name = match self {
            Self::Terminals => "host",
            Self::AppServers => "app-server-host",
        };
        dir.join(format!(".{name}-{FINGERPRINT}"))
    }
}

pub fn connect_keeper(runtime: &Path, exe: &Path) -> io::Result<UnixStream> {
    let dir = super::holders_dir(runtime);
    std::fs::create_dir_all(&dir)?;
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    let disclaim = super::should_disclaim_responsibility(exe);
    let stream = connect_worker(Endpoint::AppServers, &dir, exe, Some(&dir.join("holders.log")), disclaim, None)?;
    protocol::write_all(stream.as_raw_fd(), &[KEEPER])?;
    Ok(stream)
}

fn lock(dir: &Path) -> io::Result<File> {
    let file = OpenOptions::new().write(true).create(true).truncate(false).mode(0o600).open(dir.join(".host-lock"))?;
    file.lock()?;
    Ok(file)
}

/// The host acknowledges a slot before receiving any spawn data. If the last terminal
/// closed between connect and accept, the server can safely start a new host.
fn ready(mut channel: UnixStream) -> io::Result<(i32, UnixStream)> {
    protocol::no_sigpipe(channel.as_raw_fd());
    channel.set_read_timeout(Some(Duration::from_secs(20)))?;
    let mut pid = [0; 4];
    channel.read_exact(&mut pid)?;
    channel.set_read_timeout(None)?;
    Ok((i32::from_le_bytes(pid), channel))
}

pub(super) fn connect(
    dir: &Path,
    exe: &Path,
    log: Option<&Path>,
    disclaim: bool,
    previous: Option<i32>,
) -> io::Result<UnixStream> {
    let stream = connect_worker(Endpoint::Terminals, dir, exe, log, disclaim, previous)?;
    protocol::write_all(stream.as_raw_fd(), &[TERMINAL])?;
    Ok(stream)
}

/// The file a host started for the server binary `exe` runs. The app ships the host under its
/// own process name. Standalone servers and tests also implement this role in the server binary.
fn host_executable(exe: &Path) -> PathBuf {
    #[cfg(target_os = "macos")]
    if exe.file_name().is_some_and(|n| n == "Fugue Server") {
        let host = exe.with_file_name("Fugue Host");
        if host.is_file() {
            return host;
        }
    }
    exe.to_path_buf()
}

/// Whether the host `pid` runs a file that is no longer where a host started for `exe` would run
/// from: an update moved its app aside (Sparkle swaps the bundles, then deletes the old one).
///
/// macOS answers a program's privacy requests by the app its responsible process runs from. It
/// looks for that app where the update moved it, and once that copy is deleted every permission
/// is refused to all programs of the host, new terminals included, though the app in its place
/// has them all (measured 2026-12-22). After a handover to a host of the app in place the same
/// programs have them again, once the old host has exited.
///
/// Always false elsewhere, and while there is no file to start another host from.
pub fn displaced(pid: i32, exe: &Path) -> bool {
    if !cfg!(target_os = "macos") {
        return false;
    }
    let Ok(wanted) = std::fs::metadata(host_executable(exe)) else { return false };
    let Some(running) = crate::process::executable_path(pid) else { return super::process_alive(pid) };
    // By file, not by name: a file replaced in place is found by macOS too, and one file can have
    // two names (a hard link).
    !std::fs::metadata(running).is_ok_and(|m| (m.dev(), m.ino()) == (wanted.dev(), wanted.ino()))
}

fn connect_worker(
    endpoint: Endpoint,
    dir: &Path,
    exe: &Path,
    log: Option<&Path>,
    disclaim: bool,
    previous: Option<i32>,
) -> io::Result<UnixStream> {
    // An upgrade starts one new host for the new holder code. A forced handover of a
    // current terminal rotates the endpoint once, so the next handovers join its successor.
    // So does a host left behind by an update (`displaced`): new terminals never join it.
    let socket = endpoint.socket(dir);
    let _guard = lock(dir)?;
    match UnixStream::connect(&socket).and_then(ready) {
        Ok((pid, channel)) if Some(pid) != previous && !displaced(pid, exe) => return Ok(channel),
        Ok(_) => {}
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::NotFound
                    | io::ErrorKind::ConnectionRefused
                    | io::ErrorKind::ConnectionReset
                    | io::ErrorKind::UnexpectedEof
            ) => {}
        Err(e) => return Err(e),
    }
    if let Ok(meta) = socket.symlink_metadata() {
        if !meta.file_type().is_socket() {
            return Err(io::Error::other("PTY host path is not a socket"));
        }
        std::fs::remove_file(&socket)?;
    }
    let (_, channel) = spawn_detached(&host_executable(exe), &[SUBCOMMAND, "--socket", &socket.to_string_lossy(), "--shared"], log, disclaim)?;
    Ok(ready(channel)?.1)
}

struct Done(Arc<UnixStream>);

impl Drop for Done {
    fn drop(&mut self) {
        let _ = (&*self.0).write_all(&[1]);
    }
}

fn serve_worker(mut channel: UnixStream, dir: &Path, identity: &HolderIdentity, keeper: Keeper, done: Done) {
    let dir = dir.to_owned();
    let identity = identity.clone();
    let result = std::thread::Builder::new().name("fugue-host-worker".into()).stack_size(512 * 1024).spawn(move || {
        let _done = done;
        // macOS inherits O_NONBLOCK from the listener. The initial frame is blocking
        // with a deadline; Conn switches back to nonblocking after negotiation.
        if channel.set_nonblocking(false).is_err() {
            return;
        }
        protocol::no_sigpipe(channel.as_raw_fd());
        if protocol::write_all(channel.as_raw_fd(), &std::process::id().to_le_bytes()).is_err() {
            return;
        }
        let mut role = [0];
        protocol::set_read_timeout(&channel, Some(Duration::from_secs(10)));
        if channel.read_exact(&mut role).is_err() {
            return;
        }
        match role[0] {
            KEEPER => {
                if let Err(err) = keeper(channel, &dir) {
                    eprintln!("Fugue Host: could not run keeper: {err}");
                }
                return;
            }
            TERMINAL => {}
            _ => return,
        }
        match Holder::start(channel, dir, None, identity) {
            Ok(holder) => {
                holder.run();
            }
            Err(err) if err.kind() == io::ErrorKind::UnexpectedEof => {}
            Err(err) => eprintln!("pty-holder: could not start terminal: {err}"),
        }
    });
    if let Err(err) = result {
        eprintln!("pty-holder: could not start worker: {err}");
    }
}

pub(super) fn serve(first: UnixStream, socket: &Path, identity: HolderIdentity, keeper: Keeper) -> io::Result<()> {
    let dir = socket.parent().ok_or_else(|| io::Error::other("missing holders directory"))?;
    super::reserve_terminal_descriptors();
    let listener = UnixListener::bind(socket)?;
    std::fs::set_permissions(socket, std::fs::Permissions::from_mode(0o600))?;
    let inode = socket.metadata()?.ino();
    listener.set_nonblocking(true)?;
    let (mut finished, notify) = UnixStream::pair()?;
    let notify = Arc::new(notify);
    serve_worker(first, dir, &identity, keeper, Done(notify.clone()));
    let mut live = 1usize;
    let mut events = [
        libc::pollfd { fd: listener.as_raw_fd(), events: libc::POLLIN, revents: 0 },
        libc::pollfd { fd: finished.as_raw_fd(), events: libc::POLLIN, revents: 0 },
    ];
    while live > 0 {
        // Both descriptors stay open for the lifetime of this loop.
        if unsafe { libc::poll(events.as_mut_ptr(), events.len() as _, -1) } < 0 {
            if io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                std::thread::sleep(Duration::from_millis(50));
            }
            continue;
        }
        if events[0].revents != 0 {
            match listener.accept() {
                Ok((stream, _)) => {
                    live += 1;
                    serve_worker(stream, dir, &identity, keeper, Done(notify.clone()));
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock || e.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => std::thread::sleep(Duration::from_millis(50)),
            }
        }
        if events[1].revents != 0 {
            let mut buf = [0; 256];
            if let Ok(n) = finished.read(&mut buf) {
                live -= n;
            }
        }
    }
    // Close first so a racing server can't wait for a greeting while holding the lock.
    // A successor might already own this name.
    drop(listener);
    let _guard = lock(dir)?;
    if socket.metadata().is_ok_and(|m| m.ino() == inode) {
        let _ = std::fs::remove_file(socket);
    }
    Ok(())
}
