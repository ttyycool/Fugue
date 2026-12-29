//! PTY holders: a shared host parents the terminal programs and holds each PTY
//! master, so a fugue-server can restart, be updated or crash without ending what runs in its
//! terminals (tmux/dtach style). The holder is the server binary itself in its `pty-holder` mode
//! (`run`), so it carries the server's signing identity and bundle location.
//!
//! - `protocol`: the messages, framing and versioning;
//! - `host`: process discovery, launch and retirement;
//! - `run`: one terminal's I/O, handover and shutdown;
//! - `watch`: child exit notification;
//! - `link`: the server's end (spawn, attach, scan a holders directory);
//! - `ring`: the holder's output buffer.
//!
//! Windows shares the framing, ring and metadata. ConPTY stays in its host
//! and receives input and resizes over a named pipe.

#[cfg(unix)]
mod host;
#[cfg(unix)]
pub mod link;
pub mod protocol;
#[cfg(unix)]
mod reaper;
pub mod ring;
#[cfg(unix)]
pub mod run;
#[cfg(unix)]
mod watch;

#[cfg(unix)]
pub use watch::ExitWatch;
#[cfg(unix)]
pub use host::{connect_keeper, displaced, Keeper};
#[cfg(unix)]
pub use link::{
    process_alive, scan, should_disclaim_responsibility, spawn_detached, spawn_holder, spawn_successor, AdoptOptions, FoundHolder, HolderError, HolderLink,
    HolderReader, HolderWriter, SpawnOptions,
};
#[cfg(target_os = "macos")]
pub use link::responsible_executable;
pub use protocol::{ExitReport, Hello, HolderMeta, Message, Welcome};
#[cfg(unix)]
pub use reaper::{reap_now, watch as watch_child};
#[cfg(unix)]
pub use run::{HolderIdentity, SUBCOMMAND};

use std::path::{Path, PathBuf};

/// The holder code this binary runs (see `build.rs`): what a server compares to tell a holder
/// that a restart would change from one it would not.
pub const FINGERPRINT: &str = env!("FUGUE_HOLDER_FINGERPRINT");

/// macOS GUI launches commonly inherit a 256-descriptor soft limit. The server
/// and the shared host each keep several descriptors per terminal. Raise only
/// the local soft limit, and respect a smaller hard limit.
pub fn reserve_terminal_descriptors() {
    #[cfg(target_os = "macos")]
    unsafe {
        let mut limits = libc::rlimit { rlim_cur: 0, rlim_max: 0 };
        if libc::getrlimit(libc::RLIMIT_NOFILE, &mut limits) == 0 {
            let target = 4096.min(limits.rlim_max);
            if limits.rlim_cur < target {
                limits.rlim_cur = target;
                if libc::setrlimit(libc::RLIMIT_NOFILE, &limits) != 0 {
                    eprintln!("could not raise the terminal descriptor limit: {}", std::io::Error::last_os_error());
                }
            }
        }
    }
}

/// A runtime directory's holders: their sockets and metadata files.
pub fn holders_dir(runtime_dir: &Path) -> PathBuf {
    runtime_dir.join("holders")
}

/// The socket of block `block_id`'s holder: `<holders>/<block uuid>.sock`. An id that is not a
/// plain UUID is reduced to its letters, digits and dashes (or hashed, when nothing is left).
pub fn socket_path(holders_dir: &Path, block_id: &str) -> PathBuf {
    holders_dir.join(format!("{}.sock", file_key(block_id)))
}

/// The metadata file beside a holder's socket.
pub fn meta_path(socket: &Path) -> PathBuf {
    socket.with_extension("json")
}

fn file_key(block_id: &str) -> String {
    let raw = block_id.strip_prefix("block:").unwrap_or(block_id);
    let clean: String = raw.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').take(64).collect();
    if !clean.is_empty() {
        return clean;
    }
    let mut h: u64 = 0xcbf29ce484222325;
    for b in block_id.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

/// The longest socket path the platform takes (`sun_path` less its terminating NUL).
#[cfg(unix)]
pub fn max_socket_path_len() -> usize {
    let addr: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    addr.sun_path.len() - 1
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_holder_code_has_a_fingerprint() {
        assert_eq!(FINGERPRINT.len(), 16, "{FINGERPRINT}");
        assert!(FINGERPRINT.chars().all(|c| c.is_ascii_hexdigit()));
    }

    #[test]
    fn a_blocks_socket_is_named_after_its_uuid() {
        let dir = Path::new("/tmp/fugue-501/holders");
        assert_eq!(
            socket_path(dir, "block:7F3A1B2C-9D0E-4F11-8A22-33B44C55D66E"),
            PathBuf::from("/tmp/fugue-501/holders/7F3A1B2C-9D0E-4F11-8A22-33B44C55D66E.sock")
        );
        assert_eq!(meta_path(&socket_path(dir, "block:AB")), PathBuf::from("/tmp/fugue-501/holders/AB.json"));
        // Nothing usable: hashed.
        assert_eq!(socket_path(dir, "block:/../").file_name().unwrap().len(), 16 + 5);
        #[cfg(unix)]
        assert!(max_socket_path_len() >= 100);
    }
}
