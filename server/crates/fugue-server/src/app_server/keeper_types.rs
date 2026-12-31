//! Launch, attachment and recovery records shared by Unix and Windows hosts.
use serde::{Deserialize, Serialize};
use std::{io::Read, path::{Path, PathBuf}, time::Duration};

/// The keeper protocol this build speaks, and the oldest it still speaks.
pub const VERSION: u32 = 1;
pub const MIN_VERSION: u32 = 1;
/// How long a keeper waits for a server before it ends its app-server. A restart or an update
/// takes seconds and the apps start the server again on demand, so a crashed server is normally
/// back within a minute; the Codex CLI stops reconnecting after about 120 s and then waits for the
/// user's "Try again", which is when a later server still finds the turn. Fifteen minutes also lets
/// a long turn finish for whoever comes back, without leaving a model-running process behind for
/// good when nobody does.
pub const DEFAULT_ORPHAN_TIMEOUT: Duration = Duration::from_secs(15 * 60);
/// `FUGUE_APP_SERVER_KEEPER`: `0`/`off`/`false`/`no` runs app-servers under the old watchdog (they
/// end with the server), `1`/`on`/`true`/`yes` under keepers; unset, the platform default (as for
/// PTY holders: macOS and Windows).
pub const KEEPER_ENV: &str = "FUGUE_APP_SERVER_KEEPER";
/// `FUGUE_APP_SERVER_ORPHAN_SECS`: the orphan timeout in seconds (fractions allowed; tests).
pub const ORPHAN_ENV: &str = "FUGUE_APP_SERVER_ORPHAN_SECS";
/// See [`KeeperConfig::for_tests_from_environment`].
pub const TEST_EXE_ENV: &str = "FUGUE_TEST_APP_SERVER_KEEPER_EXE";

/// The app-server's log is emptied once it grows past this (checked every minute): its writes
/// go on at the new end (the file is open for appending), so the log stays bounded however long
/// the app-server runs.
pub(crate) const LOG_MAX: u64 = 8 << 20;
pub(crate) const LOG_CHECK: Duration = Duration::from_secs(60);
pub mod kind {
    /// server → keeper: `Hello` (the holders' type).
    pub const HELLO: u8 = 1;
    /// keeper → server: `KeeperWelcome`.
    pub const WELCOME: u8 = 2;
    /// keeper → server: no version in common.
    pub const REFUSE: u8 = 3;
    /// server → keeper (first message on its socket pair): `StartSpec`.
    pub const START: u8 = 4;
    /// keeper → server: `StartFailed`.
    pub const START_FAILED: u8 = 5;
    /// keeper → server: the app-server exited (`ExitInfo`); the keeper exits too.
    pub const EXIT: u8 = 6;
    /// server → keeper: end the app-server and exit (a real stop).
    pub const STOP: u8 = 7;
    /// server → keeper: this server lets go; keep the app-server for the next one.
    pub const DETACH: u8 = 8;
    /// New host only: supervise a live upstream whose host died.
    pub const RECOVER: u8 = 9;
}

/// Whether and with what the server starts keepers.
#[derive(Debug, Clone)]
pub struct KeeperConfig {
    /// The server binary used to locate the shared host for this install.
    pub exe: PathBuf,
    pub orphan_timeout: Duration,
}

impl KeeperConfig {
    pub fn new(exe: PathBuf) -> Self {
        Self { exe, orphan_timeout: DEFAULT_ORPHAN_TIMEOUT }
    }

    /// Tests: `FUGUE_TEST_APP_SERVER_KEEPER_EXE=<fugue-server binary>` makes every hub created in
    /// the process run its app-servers under keepers of that binary (with
    /// [`ORPHAN_ENV`] as their orphan timeout when set), so the existing suites can run on keepers.
    pub fn for_tests_from_environment() -> Option<Self> {
        let exe = std::env::var_os(TEST_EXE_ENV).filter(|v| !v.is_empty())?;
        let mut config = Self::new(PathBuf::from(exe));
        if let Some(secs) = std::env::var(ORPHAN_ENV).ok().and_then(|v| v.trim().parse::<f64>().ok()).filter(|s| *s > 0.0) {
            config.orphan_timeout = Duration::from_secs_f64(secs);
        }
        Some(config)
    }

    /// The keepers the server binary starts: itself (links resolved), unless [`KEEPER_ENV`] or
    /// the platform default says no.
    pub fn from_environment() -> Option<Self> {
        let wanted = match std::env::var(KEEPER_ENV).ok().map(|v| v.trim().to_ascii_lowercase()).as_deref() {
            Some("0" | "off" | "false" | "no") => false,
            Some("1" | "on" | "true" | "yes") => true,
            _ => crate::state::HOLDERS_ON_BY_DEFAULT,
        };
        if !wanted {
            return None;
        }
        let exe = std::env::current_exe().ok()?;
        let mut config = Self::new(std::fs::canonicalize(&exe).unwrap_or(exe));
        if let Some(secs) = std::env::var(ORPHAN_ENV).ok().and_then(|v| v.trim().parse::<f64>().ok()).filter(|s| *s > 0.0) {
            config.orphan_timeout = Duration::from_secs_f64(secs);
        }
        Some(config)
    }
}

/// server → keeper: start this app-server.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartSpec {
    pub min_version: u32,
    pub max_version: u32,
    pub provider: String,
    #[serde(default)]
    pub home: Option<String>,
    /// The server's proxy port for it (part of the record's name).
    pub proxy_port: u16,
    pub program: String,
    pub args: Vec<String>,
    /// Variables set on top of the keeper's environment (which is the server's).
    #[serde(default)]
    pub env: Vec<(String, String)>,
    /// Variables removed from it.
    #[serde(default)]
    pub env_remove: Vec<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    /// Where the app-server's stdout and stderr go (appended).
    pub log: String,
    /// The app-server's capability-token file (`--ws-token-file`).
    pub token_file: String,
    /// Where the keeper writes its record.
    pub record: String,
    pub start_timeout_ms: u64,
    pub orphan_timeout_ms: u64,
}

/// keeper → server, and the record's content (`<stem>-<port>.keeper.json`, 0600).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KeeperWelcome {
    pub version: u32,
    pub keeper_pid: i32,
    pub app_server_pid: i32,
    /// The OS process start time distinguishes a surviving app-server from a
    /// recycled PID. Absent in records written by standalone keepers.
    #[serde(default)]
    pub process_start_us: Option<u64>,
    #[serde(default)]
    pub host_fingerprint: Option<String>,
    /// Its host runs no terminals. False in records of builds that put both in one host
    /// (`upgrade.rs` moves those).
    #[serde(default)]
    pub own_host: bool,
    /// Where the app-server listens (`ws://127.0.0.1:PORT`).
    pub url: String,
    pub started_at_ms: i64,
    pub provider: String,
    #[serde(default)]
    pub home: Option<String>,
    pub proxy_port: u16,
    pub token_file: String,
    pub log: String,
    #[serde(default)]
    pub keeper_socket: String,
    #[serde(default)]
    pub keeper_version: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StartFailed {
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ExitInfo {
    #[serde(default)]
    pub code: Option<i32>,
    #[serde(default)]
    pub signal: Option<i32>,
}

/// A keeper's files for an endpoint: `<dir>/<stem>-<port>.keeper.{json,sock}` and the
/// app-server's `<dir>/<stem>-<port>.log`.
#[derive(Debug, Clone)]
pub struct KeeperPaths {
    pub record: PathBuf,
    pub socket: PathBuf,
    pub log: PathBuf,
}

impl KeeperPaths {
    pub fn new(dir: &Path, stem: &str, port: u16) -> Self {
        Self {
            record: dir.join(format!("{stem}-{port}.keeper.json")),
            socket: dir.join(format!("{stem}-{port}.keeper.sock")),
            log: dir.join(format!("{stem}-{port}.log")),
        }
    }
}

/// A record left by a keeper, when it parses.
pub fn read_record(path: &Path) -> Option<KeeperWelcome> {
    serde_json::from_slice(&std::fs::read(path).ok()?).ok()
}

/// The last `n` lines of the app-server's log (`app_server.status`).
pub fn log_tail(path: &Path, n: usize) -> Vec<String> {
    let Ok(mut file) = std::fs::File::open(path) else { return Vec::new() };
    use std::io::{Seek, SeekFrom};
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    let _ = file.seek(SeekFrom::Start(len.saturating_sub(16 * 1024)));
    let mut text = String::new();
    let _ = file.read_to_string(&mut text);
    let lines: Vec<String> = text.lines().map(String::from).collect();
    lines[lines.len().saturating_sub(n)..].to_vec()
}

/// `listening on: ws://…` in the log after `offset`. Only from a finished line: the app-server
/// writes it in pieces, and half of it is another address (`ws://127.0`).
pub(crate) fn listening_since(log: &Path, offset: u64) -> Option<String> {
    use std::io::{Seek, SeekFrom};
    let mut file = std::fs::File::open(log).ok()?;
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut text = String::new();
    file.read_to_string(&mut text).ok()?;
    text.split_inclusive('\n').filter(|l| l.ends_with('\n')).find_map(super::supervisor::listening_url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_keepers_files_are_named_after_the_endpoint_and_its_port() {
        let paths = KeeperPaths::new(Path::new("/tmp/fugue-501/app-server"), "codex", 61234);
        assert_eq!(paths.record, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.keeper.json"));
        assert_eq!(paths.socket, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.keeper.sock"));
        assert_eq!(paths.log, PathBuf::from("/tmp/fugue-501/app-server/codex-61234.log"));
    }

    #[test]
    fn the_url_is_read_from_the_log_after_the_app_servers_start_and_the_tail_is_kept() {
        let dir = std::env::temp_dir().join(format!("fg-keeper-unit-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("codex-1.log");
        std::fs::write(&log, "old run\n  listening on: ws://127.0.0.1:1111\n").unwrap();
        let offset = std::fs::metadata(&log).unwrap().len();
        assert_eq!(listening_since(&log, offset), None, "an earlier run's line does not count");
        use std::io::Write;
        std::fs::OpenOptions::new().append(true).open(&log).unwrap().write_all(b"  listening on: ws://127.0").unwrap();
        assert_eq!(listening_since(&log, offset), None, "not while the line is being written");
        std::fs::write(&log, "old run\n  listening on: ws://127.0.0.1:1111\n").unwrap();
        std::fs::OpenOptions::new().append(true).open(&log).unwrap().write_all(b"starting\n  listening on: ws://127.0.0.1:2222\n").unwrap();
        assert_eq!(listening_since(&log, offset).as_deref(), Some("ws://127.0.0.1:2222"));
        assert_eq!(log_tail(&log, 2), vec!["starting".to_string(), "  listening on: ws://127.0.0.1:2222".to_string()]);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_record_round_trips_and_tolerates_fields_it_does_not_know() {
        let record: KeeperWelcome = serde_json::from_value(serde_json::json!({
            "version": 1, "keeper_pid": 5, "app_server_pid": 6, "url": "ws://127.0.0.1:9", "started_at_ms": 1,
            "provider": "codex", "proxy_port": 61234, "token_file": "/t", "log": "/l", "from_the_future": true,
        }))
        .unwrap();
        assert_eq!((record.keeper_pid, record.app_server_pid, record.home.clone()), (5, 6, None));
        let back: KeeperWelcome = serde_json::from_slice(&serde_json::to_vec(&record).unwrap()).unwrap();
        assert_eq!(back.url, "ws://127.0.0.1:9");
    }
}
