//! `fugue __internal statusline` (`AgentStatuslineCommand`): Claude Code's and Antigravity's
//! `statusLine` command inside a Fugue terminal.
//!
//! It reads the agent's status JSON from stdin and keeps what it says about the model, the
//! context window and the quota in `<store>/<pane>/latest.json`, for the Feishu card footer. No
//! network call, nothing printed. `--chain-b64`, `--chain` and `FUGUE_STATUSLINE_CHAIN` name the
//! user's own status line command (older wrappers): it gets the same stdin and its exit status
//! is this command's.

pub mod snapshot;

pub use snapshot::{QuotaWindow, Snapshot, STALE_TTL_MS, WRITE_DEDUPE_MS};

use crate::request::PANE_ENV;
use crate::state_dir::Env;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub const CHAIN_ENV: &str = "FUGUE_STATUSLINE_CHAIN";
pub const MAX_STDIN_BYTES: usize = 512 * 1024;
pub const STDIN_TIMEOUT: Duration = Duration::from_millis(2_000);
pub const CHAIN_TIMEOUT: Duration = Duration::from_secs(10);
pub const CHAIN_KILL_GRACE: Duration = Duration::from_secs(1);

pub const DIRECTORY_NAME: &str = "statusline";
pub const ACCOUNTS_DIRECTORY_NAME: &str = "accounts";
pub const FILE_BASENAME: &str = "latest.json";

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Options {
    pub agent_hint: Option<String>,
    pub chain_command: Option<String>,
    pub directory_override: Option<PathBuf>,
}

/// `--agent A`, `--chain-b64 B64`, `--chain CMD`, `--dir DIR` (each also as `--name=value`);
/// anything else is skipped. The chain is the base64 one, else `--chain`, else the environment's.
pub fn parse_options(arguments: &[String], env: &Env) -> Options {
    let mut options = Options::default();
    let mut chain_b64: Option<String> = None;
    let mut chain_raw: Option<String> = None;
    let mut set = |name: &str, value: &str| match name {
        "--agent" => options.agent_hint = Some(value.to_string()),
        "--chain-b64" => {
            if let Some(decoded) = decode_base64_utf8(value).filter(|d| !d.is_empty()) {
                chain_b64 = Some(decoded);
            }
        }
        "--chain" => {
            if !value.is_empty() {
                chain_raw = Some(value.to_string());
            }
        }
        _ => {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                options.directory_override = Some(PathBuf::from(trimmed));
            }
        }
    };
    const NAMES: [&str; 4] = ["--agent", "--chain-b64", "--chain", "--dir"];
    let mut index = 0;
    while index < arguments.len() {
        let token = arguments[index].as_str();
        if NAMES.contains(&token) && index + 1 < arguments.len() {
            set(token, &arguments[index + 1]);
            index += 2;
            continue;
        }
        if let Some((name, value)) = token.split_once('=') {
            if NAMES.contains(&name) {
                set(name, value);
            }
        }
        index += 1;
    }
    let env_chain = env.get(CHAIN_ENV).map(|c| c.trim().to_string()).filter(|c| !c.is_empty());
    options.chain_command = chain_b64.or(chain_raw).or(env_chain);
    options
}

/// Runs the status line command with the arguments after `__internal statusline`. `state_dir`
/// is the resolved `--state-dir` / `FUGUE_STATE_DIR`, if any. The exit status is the chained
/// command's, or 0.
pub fn run(arguments: &[String], state_dir: Option<&Path>, env: &Env) -> i32 {
    run_with(arguments, state_dir, env, None, None, CHAIN_TIMEOUT)
}

/// `run` with the stdin bytes and the time given (tests).
pub fn run_with(
    arguments: &[String],
    state_dir: Option<&Path>,
    env: &Env,
    stdin: Option<&[u8]>,
    now_ms: Option<i64>,
    chain_timeout: Duration,
) -> i32 {
    let options = parse_options(arguments, env);
    let read;
    let raw_stdin: &[u8] = match stdin {
        Some(bytes) => bytes,
        None => {
            read = crate::hook_stdin::read_bounded(MAX_STDIN_BYTES, STDIN_TIMEOUT);
            &read
        }
    };

    // Only inside a Fugue terminal: the snapshot is kept per terminal, and whenever it carries
    // quota windows an account-level copy is also persisted under `<base>/accounts/<agent>.json`
    // so closing panes never discards account quota.
    if let Some(pane_key) = env.get(PANE_ENV).and_then(|raw| normalized_pane_key(raw)) {
        let timestamp = now_ms.unwrap_or_else(unix_now_ms);
        if let Some(mut snapshot) = Snapshot::parse(raw_stdin, options.agent_hint.as_deref(), timestamp) {
            let base = options.directory_override.clone().unwrap_or_else(|| default_directory(state_dir, env));
            snapshot.no_plan_quota = snapshot.answered_without_quota(read_raw(&pane_key, &base).as_ref());
            let _ = write_if_changed(&snapshot, &pane_key, &base, WRITE_DEDUPE_MS);
            let _ = write_account_if_changed(&snapshot, &base, WRITE_DEDUPE_MS);
        }
    }

    match options.chain_command.as_deref().filter(|c| !c.trim().is_empty()) {
        Some(chain) => forward_to_chained_command(chain, raw_stdin, env, chain_timeout, CHAIN_KILL_GRACE),
        None => 0,
    }
}

pub fn unix_now_ms() -> i64 {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    (now.as_secs_f64() * 1000.0).round() as i64
}

// MARK: - The store

/// The directory a fugue-server names to the terminals it runs: the one its Feishu bridge reads.
/// The Swift CLI has no such variable; the app and its CLI agree through the state directory,
/// which a server's terminals are not told.
pub const DIRECTORY_ENV: &str = "FUGUE_STATUSLINE_DIR";

/// Where the snapshots are kept: the directory the terminal's server names (`DIRECTORY_ENV`),
/// else `<state dir>/statusline` when a state directory is given, else
/// `~/Library/Application Support/Fugue/statusline` (`HOME` of `env` when it is absolute).
pub fn default_directory(state_dir: Option<&Path>, env: &Env) -> PathBuf {
    if let Some(named) = env.get(DIRECTORY_ENV).map(|d| d.trim()).filter(|d| crate::request::is_absolute_path(d) && !d.contains('\0')) {
        return PathBuf::from(named);
    }
    if let Some(dir) = state_dir {
        return dir.join(DIRECTORY_NAME);
    }
    effective_home(env).join("Library/Application Support/Fugue").join(DIRECTORY_NAME)
}

/// `FugueStateDirectory.effectiveHomeDirectoryURL(environment:)`.
fn effective_home(env: &Env) -> PathBuf {
    if let Some(raw) = env.get("HOME").map(|h| h.trim()) {
        if raw.starts_with('/') && !raw.contains('\0') {
            let trimmed = if raw.len() > 1 && raw.ends_with('/') { &raw[..raw.len() - 1] } else { raw };
            return PathBuf::from(trimmed);
        }
    }
    crate::state_dir::effective_home()
}

/// `FUGUE_PANE` (with or without `block:`) as the snapshot directory's name: the UUID in lower
/// case. None for anything that is not a UUID.
pub fn normalized_pane_key(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let id = trimmed.strip_prefix("block:").unwrap_or(trimmed);
    let bytes = id.as_bytes();
    let well_formed = bytes.len() == 36
        && bytes.iter().enumerate().all(|(i, b)| match i {
            8 | 13 | 18 | 23 => *b == b'-',
            _ => b.is_ascii_hexdigit(),
        });
    well_formed.then(|| id.to_ascii_lowercase())
}

pub fn pane_directory(base: &Path, pane_key: &str) -> PathBuf {
    base.join(pane_key)
}

pub fn snapshot_file(base: &Path, pane_key: &str) -> PathBuf {
    pane_directory(base, pane_key).join(FILE_BASENAME)
}

/// The account-level statusline agent key: only `"claude"` and `"agy"` write account snapshots.
pub fn normalized_account_agent(raw: Option<&str>) -> Option<&'static str> {
    match snapshot::normalize_agent_hint(raw).as_deref() {
        Some("claude") => Some("claude"),
        Some("agy") => Some("agy"),
        _ => None,
    }
}

pub fn accounts_directory(base: &Path) -> PathBuf {
    base.join(ACCOUNTS_DIRECTORY_NAME)
}

pub fn account_snapshot_file(base: &Path, agent: &str) -> PathBuf {
    accounts_directory(base).join(format!("{agent}.json"))
}

/// The persisted account-level snapshot on disk, however old.
pub fn read_account_raw(agent: &str, base: &Path) -> Option<Snapshot> {
    let agent = normalized_account_agent(Some(agent))?;
    Snapshot::from_stored_json(&std::fs::read(account_snapshot_file(base, agent)).ok()?)
}

/// Writes `<base>/accounts/<agent>.json` when `snapshot` carries quota windows for Claude Code or
/// Antigravity and differs from the stored account snapshot (or is past `dedupe_ms`). Never
/// overwrites a stored account snapshot with a startup payload that has no quota windows.
pub fn write_account_if_changed(snapshot: &Snapshot, base: &Path, dedupe_ms: i64) -> std::io::Result<bool> {
    let Some(agent) = normalized_account_agent(snapshot.agent.as_deref()) else {
        return Ok(false);
    };
    if !snapshot.has_quota() {
        return Ok(false);
    }
    let account_snap = snapshot.for_account_store();
    if read_account_raw(agent, base).is_some_and(|existing| account_snap.is_account_quota_duplicate_of(&existing, dedupe_ms)) {
        return Ok(false);
    }
    write_account_atomic(&account_snap, agent, base)?;
    Ok(true)
}

pub fn write_account_atomic(snapshot: &Snapshot, agent: &str, base: &Path) -> std::io::Result<()> {
    use std::io::Write;
    let dir = accounts_directory(base);
    create_private_directory(&dir)?;
    let payload = snapshot.to_stored_json();
    let final_path = account_snapshot_file(base, agent);
    let temporary = dir.join(format!(".{agent}.json.tmp.{}.{:08X}", std::process::id(), random_u32()));
    let written = (|| -> std::io::Result<()> {
        let mut file = open_new_private_file(&temporary)?;
        file.write_all(payload.as_bytes())?;
        set_private_file(&file);
        drop(file);
        std::fs::rename(&temporary, &final_path)
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written
}

/// The snapshot on disk, however old.
pub fn read_raw(pane_key: &str, base: &Path) -> Option<Snapshot> {
    Snapshot::from_stored_json(&std::fs::read(snapshot_file(base, pane_key)).ok()?)
}

/// The snapshot on disk when it is at most `max_age_ms` old, without the windows that have
/// reset (`AgentStatuslineCache.readFresh`, without its stat cache).
pub fn read_fresh(pane_key: &str, base: &Path, now_ms: i64, max_age_ms: i64) -> Option<Snapshot> {
    let snapshot = read_raw(pane_key, base)?;
    (snapshot.timestamp_ms >= now_ms - max_age_ms).then(|| snapshot.pruning_expired_windows(now_ms))
}

/// Writes `<base>/<pane_key>/latest.json` unless the one there says the same and is less than
/// `dedupe_ms` older. Whether it wrote.
pub fn write_if_changed(snapshot: &Snapshot, pane_key: &str, base: &Path, dedupe_ms: i64) -> std::io::Result<bool> {
    if read_raw(pane_key, base).is_some_and(|existing| snapshot.is_duplicate_of(&existing, dedupe_ms)) {
        return Ok(false);
    }
    write_atomic(snapshot, pane_key, base)?;
    Ok(true)
}

/// Writes the snapshot through a temporary file and a rename; the directory is this user's only
/// (0700), the file too (0600).
pub fn write_atomic(snapshot: &Snapshot, pane_key: &str, base: &Path) -> std::io::Result<()> {
    use std::io::Write;
    let dir = pane_directory(base, pane_key);
    create_private_directory(&dir)?;
    let payload = snapshot.to_stored_json();
    let temporary = dir.join(format!(".{FILE_BASENAME}.tmp.{}.{:08X}", std::process::id(), random_u32()));
    let written = (|| -> std::io::Result<()> {
        let mut file = open_new_private_file(&temporary)?;
        file.write_all(payload.as_bytes())?;
        set_private_file(&file);
        drop(file);
        std::fs::rename(&temporary, dir.join(FILE_BASENAME))
    })();
    if written.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    written
}

/// Removes a terminal's snapshot, or its whole directory.
pub fn remove(pane_key: &str, base: &Path, remove_directory: bool) {
    if remove_directory {
        let _ = std::fs::remove_dir_all(pane_directory(base, pane_key));
    } else {
        let _ = std::fs::remove_file(snapshot_file(base, pane_key));
    }
}

#[cfg(unix)]
fn create_private_directory(dir: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
    std::fs::DirBuilder::new().recursive(true).mode(0o700).create(dir)?;
    let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
    Ok(())
}

#[cfg(not(unix))]
fn create_private_directory(dir: &Path) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)
}

/// Never through a symbolic link someone left at the temporary name.
#[cfg(unix)]
fn open_new_private_file(path: &Path) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
}

#[cfg(not(unix))]
fn open_new_private_file(path: &Path) -> std::io::Result<std::fs::File> {
    std::fs::OpenOptions::new().write(true).create(true).truncate(true).open(path)
}

#[cfg(unix)]
fn set_private_file(file: &std::fs::File) {
    use std::os::unix::fs::PermissionsExt;
    let _ = file.set_permissions(std::fs::Permissions::from_mode(0o600));
}

#[cfg(not(unix))]
fn set_private_file(_file: &std::fs::File) {}

fn random_u32() -> u32 {
    use std::hash::{BuildHasher, Hasher};
    let mut hasher = std::collections::hash_map::RandomState::new().build_hasher();
    hasher.write_u128(SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
    hasher.finish() as u32
}

// MARK: - The chained command

/// Runs `/bin/sh -c COMMAND` in its own process group with `stdin` as its input and this
/// process's stdout and stderr. After `timeout` the group gets SIGTERM, and SIGKILL `kill_grace`
/// later. The command's exit status; 0 when it could not start, was killed, or ran out of time,
/// so the agent's status line never hangs or shows a failure of ours.
pub fn forward_to_chained_command(command: &str, stdin: &[u8], env: &Env, timeout: Duration, kill_grace: Duration) -> i32 {
    use std::io::Write;
    use std::process::{Command, Stdio};
    use std::time::Instant;

    let mut shell = Command::new(if cfg!(unix) { "/bin/sh" } else { "sh" });
    shell.arg("-c").arg(command).stdin(Stdio::piped()).stdout(Stdio::inherit()).stderr(Stdio::inherit());
    // Without the chain variable, or a chained `fugue __internal statusline` would call itself.
    shell.env_clear().envs(env.iter().filter(|(key, _)| key.as_str() != CHAIN_ENV));
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        shell.process_group(0);
    }
    let Ok(mut child) = shell.spawn() else { return 0 };

    // On a thread: a command that never reads its input must not block us.
    let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();
    let pipe = child.stdin.take();
    let input = stdin.to_vec();
    std::thread::spawn(move || {
        if let Some(mut pipe) = pipe {
            if !input.is_empty() {
                let _ = pipe.write_all(&input);
            }
        }
        let _ = done_tx.send(());
    });
    let wait_for_writer = || {
        let _ = done_rx.recv_timeout(Duration::from_millis(250));
    };

    let poll = Duration::from_millis(10);
    let floor = Duration::from_millis(50);
    let deadline = Instant::now() + timeout.max(floor);
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {}
            Err(_) => break None,
        }
        if Instant::now() >= deadline {
            break None;
        }
        std::thread::sleep(poll);
    };
    let Some(status) = status else {
        terminate_group(&mut child, false);
        let grace_deadline = Instant::now() + kill_grace.max(floor);
        let mut exited = false;
        while Instant::now() < grace_deadline {
            if !matches!(child.try_wait(), Ok(None)) {
                exited = true;
                break;
            }
            std::thread::sleep(poll);
        }
        if !exited {
            terminate_group(&mut child, true);
            let _ = child.wait();
        }
        wait_for_writer();
        return 0;
    };
    wait_for_writer();
    // Killed by a signal: no exit code, and none of ours to report.
    status.code().unwrap_or(0)
}

#[cfg(unix)]
fn terminate_group(child: &mut std::process::Child, force: bool) {
    let signal = if force { libc::SIGKILL } else { libc::SIGTERM };
    unsafe {
        libc::kill(-(child.id() as libc::pid_t), signal);
    }
}

#[cfg(not(unix))]
fn terminate_group(child: &mut std::process::Child, _force: bool) {
    let _ = child.kill();
}

// MARK: - Base64

pub fn encode_base64_utf8(text: &str) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in text.as_bytes().chunks(3) {
        let n = (chunk[0] as u32) << 16 | (*chunk.get(1).unwrap_or(&0) as u32) << 8 | *chunk.get(2).unwrap_or(&0) as u32;
        for (i, shift) in [18, 12, 6, 0].into_iter().enumerate() {
            if i <= chunk.len() {
                out.push(ALPHABET[(n >> shift) as usize & 63] as char);
            } else {
                out.push('=');
            }
        }
    }
    out
}

/// Standard base64 with its padding and nothing else (`Data(base64Encoded:)`), as UTF-8 text.
pub fn decode_base64_utf8(encoded: &str) -> Option<String> {
    let bytes = encoded.as_bytes();
    if bytes.len() % 4 != 0 {
        return None;
    }
    let padding = bytes.iter().rev().take_while(|b| **b == b'=').count();
    if padding > 2 {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    for (index, chunk) in bytes.chunks(4).enumerate() {
        let last = index + 1 == bytes.len() / 4;
        let mut n = 0u32;
        for (i, b) in chunk.iter().enumerate() {
            let value = match b {
                b'A'..=b'Z' => b - b'A',
                b'a'..=b'z' => b - b'a' + 26,
                b'0'..=b'9' => b - b'0' + 52,
                b'+' => 62,
                b'/' => 63,
                b'=' if last && i >= 4 - padding => 0,
                _ => return None,
            };
            n = n << 6 | value as u32;
        }
        let take = if last { 3 - padding } else { 3 };
        out.extend_from_slice(&n.to_be_bytes()[1..1 + take]);
    }
    String::from_utf8(out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    const NOW_MS: i64 = 1_800_000_000_000;
    const PANE: &str = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D";
    const PANE_KEY: &str = "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d";

    /// A scratch directory of this test's own, removed when dropped.
    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Scratch {
            static COUNTER: AtomicUsize = AtomicUsize::new(0);
            let dir = std::env::temp_dir().join(format!(
                "fugue-statusline-{name}-{}-{}",
                std::process::id(),
                COUNTER.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }

        fn path(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn args(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    fn env(items: &[(&str, &str)]) -> Env {
        items.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    fn agy(ts: i64, context: f64, reset: i64) -> Snapshot {
        Snapshot {
            agent: Some("agy".into()),
            context_percent: Some(context),
            context_window_tokens: Some(1_000_000),
            five_hour: Some(QuotaWindow { window_minutes: 300, used_percent: 10.0, resets_at_ms: Some(reset), reset_relative: true }),
            model: Some("gemini-4-neon-xhigh".into()),
            timestamp_ms: ts,
            ..Default::default()
        }
    }

    #[test]
    fn statusline_options_take_both_forms_and_the_chain_by_precedence() {
        let none = env(&[]);
        let b64 = encode_base64_utf8("echo from-b64");
        let o = parse_options(&args(&["--agent", "claude", "--chain-b64", &b64, "--chain", "echo raw", "--dir", " /tmp/x "]), &none);
        assert_eq!(o.agent_hint.as_deref(), Some("claude"));
        assert_eq!(o.chain_command.as_deref(), Some("echo from-b64"));
        assert_eq!(o.directory_override, Some(PathBuf::from("/tmp/x")));

        let with_env = env(&[(CHAIN_ENV, "  echo env  ")]);
        let o = parse_options(&args(&["--agent=agy", &format!("--chain-b64={b64}"), "--dir=/tmp/y", "--unknown", "x"]), &with_env);
        assert_eq!((o.agent_hint.as_deref(), o.chain_command.as_deref()), (Some("agy"), Some("echo from-b64")));
        assert_eq!(o.directory_override, Some(PathBuf::from("/tmp/y")));
        // `--chain` before the environment; the environment's is trimmed.
        assert_eq!(parse_options(&args(&["--chain=echo raw"]), &with_env).chain_command.as_deref(), Some("echo raw"));
        assert_eq!(parse_options(&args(&[]), &with_env).chain_command.as_deref(), Some("echo env"));
        // Base64 that does not decode, or decodes to nothing, is no chain: the next source is used.
        assert_eq!(parse_options(&args(&["--chain-b64", "@@@", "--chain", ""]), &with_env).chain_command.as_deref(), Some("echo env"));
        assert_eq!(parse_options(&args(&["--chain-b64=", "--chain", "x"]), &none).chain_command.as_deref(), Some("x"));
        // A name without a value, an empty directory and an empty environment chain are nothing.
        let o = parse_options(&args(&["--dir", "  ", "--agent"]), &env(&[(CHAIN_ENV, "  ")]));
        assert_eq!(o, Options::default());
    }

    #[test]
    fn statusline_base64_is_the_strict_standard_form() {
        for text in ["", "a", "ab", "abc", "cat > '/tmp/a b' && exit 7", "状态 ✓"] {
            assert_eq!(decode_base64_utf8(&encode_base64_utf8(text)).as_deref(), Some(text));
        }
        assert_eq!(encode_base64_utf8("true"), "dHJ1ZQ==");
        assert_eq!(decode_base64_utf8("dHJ1ZQ=="), Some("true".into()));
        for bad in ["dHJ1ZQ", "dHJ1ZQ=", "dHJ1 ZQ==", "dHJ1ZQ==\n", "=HJ1ZQ==", "d===", "////"] {
            assert_eq!(decode_base64_utf8(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn statusline_pane_key_is_the_uuid_in_lower_case() {
        assert_eq!(normalized_pane_key(&format!("block:{PANE}")).as_deref(), Some(PANE_KEY));
        assert_eq!(normalized_pane_key(&format!("  {PANE}\n")).as_deref(), Some(PANE_KEY));
        for bad in ["", "block:", "block:1", "%3", &PANE[1..], &format!("{PANE}0"), &PANE.replace('-', "_"), &format!("window:{PANE}")] {
            assert_eq!(normalized_pane_key(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn statusline_store_is_under_the_state_directory_or_the_home_of_the_environment() {
        let home = env(&[("HOME", "/scratch/home/")]);
        assert_eq!(default_directory(Some(Path::new("/scratch/state")), &home), PathBuf::from("/scratch/state/statusline"));
        assert_eq!(default_directory(None, &home), PathBuf::from("/scratch/home/Library/Application Support/Fugue/statusline"));
        assert_eq!(snapshot_file(Path::new("/s"), PANE_KEY), PathBuf::from(format!("/s/{PANE_KEY}/latest.json")));
        // A fugue-server's terminal is told where its bridge reads; a relative or blank value is not a directory.
        let server = if cfg!(windows) { "C:/scratch/server/statusline" } else { "/scratch/server/statusline" };
        let named = env(&[("HOME", "/scratch/home"), (DIRECTORY_ENV, &format!(" {server} "))]);
        assert_eq!(default_directory(Some(Path::new("/scratch/state")), &named), PathBuf::from(server));
        for bad in ["", "  ", "statusline"] {
            let env = env(&[("HOME", "/scratch/home"), (DIRECTORY_ENV, bad)]);
            assert_eq!(default_directory(Some(Path::new("/scratch/state")), &env), PathBuf::from("/scratch/state/statusline"));
        }
    }

    #[test]
    fn statusline_store_dedupes_relative_reset_jitter_and_drops_a_stale_snapshot() {
        let scratch = Scratch::new("store");
        let base = scratch.path("nested/statusline");
        assert!(write_if_changed(&agy(NOW_MS, 20.0, NOW_MS + 3_600_000), PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());
        // The same reading 10 s later, the relative reset half a second off: not rewritten.
        assert!(!write_if_changed(&agy(NOW_MS + 10_000, 20.0, NOW_MS + 3_600_500), PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());
        assert_eq!(read_raw(PANE_KEY, &base).unwrap().timestamp_ms, NOW_MS);
        // Another context reading: written at once.
        assert!(write_if_changed(&agy(NOW_MS + 12_000, 25.0, NOW_MS + 3_600_000), PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());
        // The same reading once the dedupe time is over: written again, so it stays fresh.
        assert!(write_if_changed(&agy(NOW_MS + 12_000 + WRITE_DEDUPE_MS, 25.0, NOW_MS + 3_600_000), PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());
        assert!(write_if_changed(&agy(NOW_MS + 12_000, 25.0, NOW_MS + 3_600_000), PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());

        let fresh = read_fresh(PANE_KEY, &base, NOW_MS + 20_000, STALE_TTL_MS).unwrap();
        assert_eq!(fresh.context_percent, Some(25.0));
        assert!(fresh.five_hour.is_some());
        assert_eq!(read_fresh(PANE_KEY, &base, NOW_MS + 12_000 + STALE_TTL_MS + 1, STALE_TTL_MS), None);
        // Fresh, but its window has reset.
        let late = agy(NOW_MS + 3_700_000, 25.0, NOW_MS + 3_600_000);
        write_atomic(&late, PANE_KEY, &base).unwrap();
        assert_eq!(read_fresh(PANE_KEY, &base, NOW_MS + 3_700_000, STALE_TTL_MS).unwrap().five_hour, None);

        // Only the snapshot is left in the directory, both private.
        let names: Vec<String> =
            std::fs::read_dir(pane_directory(&base, PANE_KEY)).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        assert_eq!(names, vec![FILE_BASENAME.to_string()]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = |p: PathBuf| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode(pane_directory(&base, PANE_KEY)), 0o700);
            assert_eq!(mode(snapshot_file(&base, PANE_KEY)), 0o600);
        }
        // An unreadable file on disk is replaced.
        std::fs::write(snapshot_file(&base, PANE_KEY), b"{broken").unwrap();
        assert_eq!(read_raw(PANE_KEY, &base), None);
        assert!(write_if_changed(&late, PANE_KEY, &base, WRITE_DEDUPE_MS).unwrap());
        assert_eq!(read_raw(PANE_KEY, &base), Some(late));

        remove(PANE_KEY, &base, false);
        assert!(pane_directory(&base, PANE_KEY).is_dir());
        assert_eq!(read_fresh(PANE_KEY, &base, NOW_MS + 20_000, STALE_TTL_MS), None);
        remove(PANE_KEY, &base, true);
        assert!(!pane_directory(&base, PANE_KEY).exists());
    }

    #[cfg(unix)]
    #[test]
    fn statusline_command_keeps_the_snapshot_and_chains_the_users_command() {
        let scratch = Scratch::new("command");
        let base = scratch.path("store");
        let payload = br#"{"session_id":"s-1","model":{"id":"claude-opus-5-5"},"context_window":{"used_percentage":19,"context_window_size":1000000}}"#;
        let marker = scratch.path("chained stdin.json");
        let chain = encode_base64_utf8(&format!("cat > '{}' && exit 7", marker.display()));
        let base_text = base.to_string_lossy().into_owned();

        // In a Fugue terminal: the snapshot is written, and the chain gets the same bytes and
        // gives the exit status.
        let inside = env(&[(PANE_ENV, &format!("block:{PANE}")), ("PATH", "/usr/bin:/bin")]);
        let code = run_with(
            &args(&["--agent", "claude", "--dir", &base_text, "--chain-b64", &chain]),
            None,
            &inside,
            Some(payload),
            Some(NOW_MS),
            CHAIN_TIMEOUT,
        );
        assert_eq!(code, 7);
        assert_eq!(std::fs::read(&marker).unwrap(), payload);
        assert_eq!(
            std::fs::read_to_string(snapshot_file(&base, PANE_KEY)).unwrap(),
            r#"{"agent":"claude","contextPercent":19,"contextWindowTokens":1000000,"model":"claude-opus-5-5","sessionID":"s-1","timestampMs":1800000000000}"#
        );

        // Without a chain: 0, and the state directory names the store.
        let state = scratch.path("state");
        assert_eq!(run_with(&args(&["--agent", "claude"]), Some(&state), &inside, Some(payload), Some(NOW_MS), CHAIN_TIMEOUT), 0);
        assert_eq!(read_raw(PANE_KEY, &state.join("statusline")).unwrap().context_percent, Some(19.0));
        // Else the home of the environment does.
        let home = scratch.path("home");
        let at_home = env(&[(PANE_ENV, PANE), ("HOME", &home.to_string_lossy())]);
        assert_eq!(run_with(&[], None, &at_home, Some(payload), Some(NOW_MS), CHAIN_TIMEOUT), 0);
        assert!(snapshot_file(&home.join("Library/Application Support/Fugue/statusline"), PANE_KEY).is_file());

        // Outside Fugue, or with a pane that is not a UUID, or stdin that is not an object:
        // nothing is written, the chain still runs.
        let outside_dir = scratch.path("outside");
        let outside_text = outside_dir.to_string_lossy().into_owned();
        let quiet = encode_base64_utf8("true");
        for (environment, input) in [
            (env(&[("PATH", "/usr/bin:/bin")]), &payload[..]),
            (env(&[(PANE_ENV, "%7"), ("PATH", "/usr/bin:/bin")]), &payload[..]),
            (inside.clone(), &b"[1, 2]"[..]),
            (inside.clone(), &b""[..]),
        ] {
            let code = run_with(&args(&["--agent", "claude", "--dir", &outside_text, "--chain-b64", &quiet]), None, &environment, Some(input), Some(NOW_MS), CHAIN_TIMEOUT);
            assert_eq!(code, 0);
            assert!(!outside_dir.exists());
        }
    }

    #[cfg(unix)]
    #[test]
    fn statusline_chain_runs_without_its_variable_and_is_stopped_when_it_hangs() {
        let scratch = Scratch::new("chain");
        let seen = scratch.path("seen.txt");
        let environment = env(&[(CHAIN_ENV, "never forwarded"), ("FUGUE_PANE", "kept"), ("PATH", "/usr/bin:/bin")]);
        let script = format!("printf '%s|%s' \"${{{CHAIN_ENV}-unset}}\" \"$FUGUE_PANE\" > '{}'; exit 3", seen.display());
        assert_eq!(forward_to_chained_command(&script, b"ignored", &environment, CHAIN_TIMEOUT, CHAIN_KILL_GRACE), 3);
        assert_eq!(std::fs::read_to_string(&seen).unwrap(), "unset|kept");

        // A command killed by a signal, or one that cannot run, is 0 or its own status; never ours.
        assert_eq!(forward_to_chained_command("kill -9 $$", b"", &environment, CHAIN_TIMEOUT, CHAIN_KILL_GRACE), 0);
        assert_eq!(forward_to_chained_command("/nonexistent/statusline", b"", &environment, CHAIN_TIMEOUT, CHAIN_KILL_GRACE), 127);
        // More input than a pipe holds, never read: no deadlock.
        let large = vec![b'x'; 300_000];
        assert_eq!(forward_to_chained_command("exit 5", &large, &environment, CHAIN_TIMEOUT, CHAIN_KILL_GRACE), 5);

        // Out of time: the whole group is stopped (a child of the shell too), and the status is 0.
        let started = scratch.path("started");
        let survived = scratch.path("survived");
        let hang = format!("(sleep 2; : > '{}') & : > '{}'; sleep 30", survived.display(), started.display());
        let began = std::time::Instant::now();
        let code = forward_to_chained_command(&hang, b"", &environment, Duration::from_millis(300), Duration::from_millis(200));
        assert_eq!(code, 0);
        assert!(began.elapsed() < Duration::from_secs(5), "took {:?}", began.elapsed());
        assert!(started.exists());
        std::thread::sleep(Duration::from_millis(2_300));
        assert!(!survived.exists(), "the shell's background child outlived the group");
    }

    #[test]
    fn statusline_account_store_persists_quota_across_pane_removal_and_ignores_quota_less_startup() {
        let scratch = Scratch::new("account");
        let base = scratch.path("store");
        let base_text = base.to_string_lossy().into_owned();
        let inside = env(&[(PANE_ENV, &format!("block:{PANE}")), ("PATH", "/usr/bin:/bin")]);

        // 1. A Claude payload with quota windows writes both pane and account snapshots.
        let with_quota = br#"{"session_id":"s-1","model":{"id":"claude-opus-5-5"},"context_window":{"used_percentage":19,"context_window_size":1000000},"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1800007200},"seven_day":{"used_percentage":24,"resets_at":1800500000}}}"#;
        assert_eq!(run_with(&args(&["--agent", "claude", "--dir", &base_text]), None, &inside, Some(with_quota), Some(NOW_MS), CHAIN_TIMEOUT), 0);
        let acct = read_account_raw("claude", &base).expect("account snapshot written");
        assert_eq!(acct.five_hour.as_ref().unwrap().used_percent, 12.0);
        assert_eq!(acct.seven_day.as_ref().unwrap().used_percent, 24.0);
        assert_eq!(acct.context_percent, None, "account snapshot omits per-pane context");
        assert_eq!(acct.session_id, None, "account snapshot omits per-pane sessionID");

        // 2. A fresh Claude startup payload without rate_limits must not overwrite the account snapshot.
        let startup = br#"{"session_id":"s-2","model":{"id":"claude-opus-5-5"},"context_window":{"context_window_size":1000000}}"#;
        assert_eq!(run_with(&args(&["--agent", "claude", "--dir", &base_text]), None, &inside, Some(startup), Some(NOW_MS + 60_000), CHAIN_TIMEOUT), 0);
        let kept = read_account_raw("claude", &base).expect("previous account snapshot kept");
        assert_eq!(kept.timestamp_ms, NOW_MS);
        assert_eq!(kept.five_hour.as_ref().unwrap().used_percent, 12.0);

        // 3. Removing the pane directory leaves the account snapshot intact.
        remove(PANE_KEY, &base, true);
        assert!(!pane_directory(&base, PANE_KEY).exists());
        assert_eq!(read_account_raw("claude", &base).unwrap().five_hour.unwrap().used_percent, 12.0);

        // 4. Antigravity writes all non-disabled buckets to accounts/agy.json.
        let agy_payload = br#"{"product":"antigravity","model":{"id":"gemini-4-neon-xhigh"},"context_window":{"used_percentage":20,"context_window_size":1048576},"quota":{"gemini-neon-5h":{"remaining_fraction":0.9,"reset_in_seconds":3600},"3p-5h":{"remaining_fraction":0.5,"reset_in_seconds":1800},"gemini-weekly":{"remaining_fraction":0.8,"reset_time":"2027-01-20T00:00:00Z"}}}"#;
        assert_eq!(run_with(&args(&["--agent", "agy", "--dir", &base_text]), None, &inside, Some(agy_payload), Some(NOW_MS), CHAIN_TIMEOUT), 0);
        let agy_acct = read_account_raw("agy", &base).expect("agy account snapshot written");
        let buckets = agy_acct.quota_buckets.expect("agy buckets persisted");
        assert_eq!(buckets.len(), 3);
        assert_eq!(buckets["3p-5h"].used_percent, 50.0);
    }

    /// Claude Code tells its quota with a session's first answer: without one after that, the
    /// login has none.
    #[test]
    fn statusline_marks_an_answer_without_a_quota() {
        let scratch = Scratch::new("no-plan");
        let base = scratch.path("store");
        let base_text = base.to_string_lossy().into_owned();
        let inside = env(&[(PANE_ENV, PANE)]);
        let limits = r#","rate_limits":{"seven_day":{"used_percentage":24}}"#;
        let mut at = NOW_MS;
        let mut report = |agent: &str, session: &str, tokens: i64, limits: &str| {
            at += 1_000;
            let payload = format!(r#"{{"session_id":"{session}","context_window":{{"total_input_tokens":{tokens},"context_window_size":200000}}{limits}}}"#);
            run_with(&args(&["--agent", agent, "--dir", &base_text]), None, &inside, Some(payload.as_bytes()), Some(at), CHAIN_TIMEOUT);
            read_raw(PANE_KEY, &base).unwrap().no_plan_quota
        };
        // A plan: before its first answer, resumed with what was said before, and after.
        assert!(!report("claude", "a", 0, ""));
        assert!(!report("claude", "a", 900, limits));
        assert!(!report("claude", "a", 900, ""), "started again on the same conversation");
        assert!(!report("claude", "a", 900, ""));
        assert!(!report("claude", "b", 5_000, ""), "another conversation resumed");
        assert!(!report("claude", "b", 5_100, limits));
        // None: from its first answer on, also while nothing changes.
        assert!(!report("claude", "c", 0, ""));
        assert!(report("claude", "c", 900, ""));
        assert!(report("claude", "c", 900, ""));
        assert!(!report("claude", "d", 0, ""));
        // Antigravity names no session, so its next conversation looks like more of this one.
        assert!(!report("agy", "", 10, ""));
        assert!(!report("agy", "", 900, ""));
        // The account's numbers are the server's to replace: it knows whose terminal this is.
        assert_eq!(read_account_raw("claude", &base).unwrap().seven_day.unwrap().used_percent, 24.0);
    }
}
