//! Whether and how this server starts its terminals in PTY holders (`fugue_pty::holder`), so
//! that they outlive a restart, an update or a crash of the server.

use std::path::PathBuf;
use std::time::Duration;

/// In `features`: the server knows PTY holders (`server.restart`, `server.info.pty_holders`).
/// Whether its terminals survive a restart right now is `server.info.pty_holders
/// .terminals_survive_restart`.
pub use fugue_protocol::PTY_HOLDERS_FEATURE;
/// In `features`: holders can be restarted under the server's control (`block.restart_holder`,
/// `server.restart_holders`; `server.info.pty_holders.blocks[].outdated`).
pub const PTY_HOLDER_RESTART_FEATURE: &str = "pty_holders.restart.v1";
/// `FUGUE_PTY_HOLDERS` in the server's environment. `0` (or `off`, `false`, `no`, `direct`): new
/// terminals are started by the server itself, as before holders (for debugging). `1` (or `on`,
/// `true`, `yes`): they start in holders. Unset: holders on macOS and Windows, off elsewhere (Linux runs of
/// holders are compiled and unit-tested but not yet tried on a real host, and the DevBox server is
/// updated by hand). Holders already running are adopted either way.
pub const PTY_HOLDERS_ENV: &str = "FUGUE_PTY_HOLDERS";
/// Whether holders are on when [`PTY_HOLDERS_ENV`] does not say.
pub const HOLDERS_ON_BY_DEFAULT: bool = cfg!(any(target_os = "macos", windows));
/// How much recent output a holder keeps (replayed after a crash, and for the gap of a restart).
pub const DEFAULT_RING_BYTES: usize = 4 << 20;
/// How long a holder whose program has exited waits for a server to take the exit.
pub const DEFAULT_ORPHAN_TIMEOUT: Duration = Duration::from_secs(24 * 3600);

#[derive(Debug, Clone)]
pub struct HolderConfig {
    /// The server binary used by the shared host (`fugue-server pty-holder --shared`).
    pub exe: PathBuf,
    pub ring_bytes: usize,
    pub orphan_timeout: Duration,
    /// Tests: holders speak at most this protocol version.
    pub cap_version: Option<u32>,
    /// Holders end their programs when this server goes away without handing them off: for
    /// in-process test servers ([`TEST_EXE_ENV`]), never for the server binary.
    pub hang_up_when_orphaned: bool,
    /// Tests: what a respawned terminal runs instead of the default login shell
    /// (`block.restart_holder {mode: "respawn"}`), e.g. a shell with a scratch PATH.
    pub respawn_command: Option<Vec<String>>,
    /// Tests: the code fingerprint new holders report (a holder of other code).
    pub fingerprint_override: Option<String>,
}

impl HolderConfig {
    pub fn new(exe: PathBuf) -> Self {
        Self {
            exe,
            ring_bytes: DEFAULT_RING_BYTES,
            orphan_timeout: DEFAULT_ORPHAN_TIMEOUT,
            cap_version: None,
            hang_up_when_orphaned: false,
            respawn_command: None,
            fingerprint_override: None,
        }
    }

    /// The holders this server binary starts: its own file, links resolved (so a holder carries
    /// the bundle's signing identity), unless
    /// [`PTY_HOLDERS_ENV`] (or its default, [`HOLDERS_ON_BY_DEFAULT`]) leaves them off.
    pub fn from_environment() -> Option<Self> {
        if !wanted(std::env::var(PTY_HOLDERS_ENV).ok().as_deref(), HOLDERS_ON_BY_DEFAULT) {
            return None;
        }
        let exe = std::env::current_exe().ok()?;
        Some(Self::new(std::fs::canonicalize(&exe).unwrap_or(exe)))
    }
}

/// Tests: `FUGUE_TEST_PTY_HOLDER_EXE=<fugue-server binary>` makes every `ServerState` created in
/// the process start its terminals in holders running that binary, ending with the process (so
/// the existing suites can run against holders).
pub const TEST_EXE_ENV: &str = "FUGUE_TEST_PTY_HOLDER_EXE";

/// The holders [`TEST_EXE_ENV`] asks for.
pub fn for_tests_from_environment() -> Option<HolderConfig> {
    if !cfg!(unix) {
        return None;
    }
    let exe = std::env::var_os(TEST_EXE_ENV).filter(|v| !v.is_empty())?;
    let mut config = HolderConfig::new(PathBuf::from(exe));
    config.hang_up_when_orphaned = true;
    Some(config)
}

/// Whether the variable's value turns holders on; `default` when it says neither.
pub fn wanted(value: Option<&str>, default: bool) -> bool {
    match value.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
        Some("0" | "off" | "false" | "no" | "direct") => false,
        Some("1" | "on" | "true" | "yes") => true,
        _ => default,
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_variable_overrides_the_platform_default() {
        for default in [true, false] {
            for unsaid in [None, Some(""), Some("maybe")] {
                assert_eq!(super::wanted(unsaid, default), default, "{unsaid:?}");
            }
            for on in ["1", "on", " TRUE ", "yes"] {
                assert!(super::wanted(Some(on), default), "{on}");
            }
            for off in ["0", "off", "FALSE", "no", " direct "] {
                assert!(!super::wanted(Some(off), default), "{off}");
            }
        }
        assert_eq!(super::HOLDERS_ON_BY_DEFAULT, cfg!(any(target_os = "macos", windows)));
    }
}
