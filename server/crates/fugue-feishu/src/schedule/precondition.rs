//! A task's precondition: a Bash script run before each scheduled run. A port of the Mac app's
//! `FeishuSchedulePreconditionRunner.swift`.
//!
//! The script runs as `bash -c <script>` in the task's directory with stdin closed, its own
//! process group (Unix), the task's environment (`FUGUE_SCHEDULE_*`, `TZ`) and a hard timeout
//! and combined stdout+stderr cap. Exit 0 with stdout `1` passes; exit 0 with anything else
//! skips the run (its first line says why); anything else fails it.
//!
//! On Unix bash is `/bin/bash`, else `bash` on PATH. On Windows it is a `bash.exe` on PATH (Git
//! for Windows, MSYS2, WSL's launcher); without one the precondition fails and says so.

use super::model::TriggerKind;
use super::types::iso8601;
use chrono::{DateTime, Utc};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::time::{Duration, Instant};
use tokio::io::AsyncReadExt;

/// `FeishuSchedulePreconditionResult`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreconditionResult {
    /// Exit 0 and stdout (trimmed) is `1`.
    Pass,
    /// Exit 0 and anything else on stdout: its first line (at most 200 characters).
    Skip { detail: String },
    /// A non-zero exit, a signal, the timeout, the output cap, a missing directory or no bash.
    Failed { detail: String },
}

pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(30);
pub const DEFAULT_MAX_OUTPUT_BYTES: usize = 64 * 1024;
pub const MAX_SKIP_DETAIL_CHARACTERS: usize = 200;

#[cfg(unix)]
const REQUIRED_USER_PATH_ENTRIES: [&str; 2] = ["/opt/homebrew/bin", "/usr/local/bin"];
#[cfg(unix)]
const REQUIRED_SYSTEM_PATH_ENTRIES: [&str; 4] = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"];

/// How a precondition runs; `Default` is what the app used.
#[derive(Debug, Clone)]
pub struct PreconditionOptions {
    pub timeout: Duration,
    pub max_output_bytes: usize,
    /// The environment the script starts from (`None`: the server's own).
    pub base_environment: Option<HashMap<String, String>>,
    /// The home `~` expands to (`None`: the user's home).
    pub home_directory: Option<String>,
}

impl Default for PreconditionOptions {
    fn default() -> Self {
        Self {
            timeout: DEFAULT_TIMEOUT,
            max_output_bytes: DEFAULT_MAX_OUTPUT_BYTES,
            base_environment: None,
            home_directory: None,
        }
    }
}

/// The user's home directory (`HOME`, else `USERPROFILE`).
pub fn default_home_directory() -> String {
    std::env::var("HOME")
        .ok()
        .filter(|h| !h.is_empty())
        .or_else(|| std::env::var("USERPROFILE").ok())
        .unwrap_or_default()
}

/// `~` and `~/…` against `home`; the rest trimmed and left as it is.
pub fn expand_working_directory(raw: &str, home: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed == "~" {
        return home.to_string();
    }
    if let Some(rest) = trimmed.strip_prefix("~/").or_else(|| trimmed.strip_prefix("~\\")) {
        return Path::new(home).join(rest).to_string_lossy().into_owned();
    }
    trimmed.to_string()
}

/// `PATH` with `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` and the system directories
/// added (no duplicates; the caller's own entries ahead of the system ones). On Windows the
/// path is left as it is.
pub fn augmented_path(existing: Option<&str>, home: &str) -> String {
    #[cfg(unix)]
    {
        let local_bin = format!("{home}/.local/bin");
        let mut user_entries = vec![local_bin];
        user_entries.extend(REQUIRED_USER_PATH_ENTRIES.iter().map(|s| s.to_string()));
        let mut seen = std::collections::HashSet::new();
        let mut entries: Vec<String> = Vec::new();
        for part in existing.unwrap_or("").split(':') {
            if !part.is_empty() && seen.insert(part.to_string()) {
                entries.push(part.to_string());
            }
        }
        let missing_user: Vec<String> = user_entries.into_iter().filter(|e| !seen.contains(e)).collect();
        let mut combined = Vec::new();
        let mut inserted = false;
        for entry in entries {
            if !inserted && REQUIRED_SYSTEM_PATH_ENTRIES.contains(&entry.as_str()) {
                for extra in &missing_user {
                    if seen.insert(extra.clone()) {
                        combined.push(extra.clone());
                    }
                }
                inserted = true;
            }
            combined.push(entry);
        }
        if !inserted {
            for extra in &missing_user {
                if seen.insert(extra.clone()) {
                    combined.push(extra.clone());
                }
            }
        }
        for sys in REQUIRED_SYSTEM_PATH_ENTRIES {
            if seen.insert(sys.to_string()) {
                combined.push(sys.to_string());
            }
        }
        combined.join(":")
    }
    #[cfg(not(unix))]
    {
        let _ = home;
        existing.unwrap_or("").to_string()
    }
}

/// The IANA name of the server's time zone (`UTC` when it cannot be read).
fn system_time_zone_id() -> String {
    iana_time_zone::get_timezone().unwrap_or_else(|_| "UTC".to_string())
}

/// The environment `bash -c <script>` gets.
pub fn build_environment(
    base: &HashMap<String, String>,
    task_id: &str,
    task_name: &str,
    fire_at: DateTime<Utc>,
    trigger_kind: TriggerKind,
    time_zone_id: Option<&str>,
    home: &str,
) -> HashMap<String, String> {
    let mut env = base.clone();
    let path_key = env.keys().find(|k| k.eq_ignore_ascii_case("PATH")).cloned().unwrap_or_else(|| "PATH".into());
    let path = augmented_path(base.get(&path_key).map(String::as_str), home);
    env.insert(path_key, path);
    env.insert("FUGUE_SCHEDULE_TASK_ID".into(), task_id.into());
    env.insert("FUGUE_SCHEDULE_TASK_NAME".into(), task_name.into());
    env.insert("FUGUE_SCHEDULE_FIRE_AT".into(), iso8601::format(&fire_at));
    env.insert("FUGUE_SCHEDULE_TRIGGER".into(), trigger_kind.raw().into());
    let tz = match time_zone_id.map(str::trim).filter(|t| !t.is_empty()) {
        Some(raw) => raw.parse::<chrono_tz::Tz>().map(|tz| tz.name().to_string()).unwrap_or_else(|_| raw.to_string()),
        None => system_time_zone_id(),
    };
    env.insert("TZ".into(), tz.clone());
    env.insert("FUGUE_SCHEDULE_TIME_ZONE".into(), tz);
    env
}

/// The first non-empty line of `stdout`, at most `max_characters` (ellipsized).
pub fn skip_detail(stdout: &str, max_characters: usize) -> String {
    let normalized = stdout.replace("\r\n", "\n").replace('\r', "\n");
    let first = normalized.split('\n').map(str::trim).find(|line| !line.is_empty()).unwrap_or("");
    if first.is_empty() {
        return l("Precondition returned empty output.");
    }
    let limit = max_characters.max(1);
    if first.chars().count() <= limit {
        return first.to_string();
    }
    if limit == 1 {
        return first.chars().take(1).collect();
    }
    let mut out: String = first.chars().take(limit - 1).collect();
    out.push('…');
    out
}

fn format_timeout(timeout: Duration) -> String {
    let secs = timeout.as_secs_f64();
    if secs.round() == secs {
        return format!("{}", secs as i64);
    }
    // `%.2g`: two significant digits, trailing zeros dropped.
    let decimals = (1 - secs.abs().log10().floor() as i64).max(0) as usize;
    let text = format!("{:.*}", decimals, secs);
    if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.').to_string()
    } else {
        text
    }
}

fn output_limit_failure(max: usize) -> String {
    if max >= 1024 && max % 1024 == 0 {
        lf!("Precondition exceeded the %d KiB output limit.", max / 1024)
    } else {
        lf!("Precondition exceeded the %d-byte output limit.", max)
    }
}

fn start_failure(bash: &str, error: &str) -> PreconditionResult {
    PreconditionResult::Failed {
        detail: lf!("Precondition failed to start /bin/bash: %@", format!("{error} ({bash})")),
    }
}

/// The bash to run: `/bin/bash`, else the first `bash` on the server's PATH.
pub fn find_bash(path_var: Option<&str>) -> Option<PathBuf> {
    #[cfg(unix)]
    {
        let fixed = PathBuf::from("/bin/bash");
        if fixed.is_file() {
            return Some(fixed);
        }
        path_var
            .unwrap_or("")
            .split(':')
            .filter(|d| !d.is_empty())
            .map(|d| Path::new(d).join("bash"))
            .find(|p| p.is_file())
    }
    #[cfg(windows)]
    {
        path_var
            .unwrap_or("")
            .split(';')
            .filter(|d| !d.is_empty())
            .map(|d| Path::new(d).join("bash.exe"))
            .find(|p| p.is_file())
    }
    #[cfg(not(any(unix, windows)))]
    {
        let _ = path_var;
        None
    }
}

/// Runs `script` for a task: see the module documentation.
#[allow(clippy::too_many_arguments)]
pub async fn run(
    script: &str,
    working_directory: &str,
    task_id: &str,
    task_name: &str,
    fire_at: DateTime<Utc>,
    trigger_kind: TriggerKind,
    time_zone_id: Option<&str>,
    options: &PreconditionOptions,
) -> PreconditionResult {
    let home = options.home_directory.clone().unwrap_or_else(default_home_directory);
    let cwd = expand_working_directory(working_directory, &home);
    if cwd.is_empty() || !Path::new(&cwd).is_dir() {
        return PreconditionResult::Failed {
            detail: lf!("Precondition working directory does not exist: %@", working_directory),
        };
    }
    let timeout = options.timeout.max(Duration::from_millis(50));
    let max_output = options.max_output_bytes.max(1);
    let base = options.base_environment.clone().unwrap_or_else(|| std::env::vars().collect());
    let env = build_environment(&base, task_id, task_name, fire_at, trigger_kind, time_zone_id, &home);
    let search_path = std::env::var("PATH").ok();
    let Some(bash) = find_bash(search_path.as_deref()) else {
        return PreconditionResult::Failed {
            detail: l("Precondition needs bash, which was not found on this server's PATH."),
        };
    };
    run_with_bash(&bash, script, &cwd, &env, timeout, max_output).await
}

/// Kills the script's whole process group (Unix) or the script (elsewhere) when dropped while
/// it still runs: a cancelled run leaves nothing behind.
struct GroupGuard {
    pid: Option<u32>,
    armed: bool,
}

impl GroupGuard {
    fn kill(&self) {
        #[cfg(unix)]
        if let Some(pid) = self.pid {
            let pid = pid as libc::pid_t;
            // SAFETY: signalling a process group we created; failure is ignored.
            unsafe {
                if libc::kill(-pid, libc::SIGKILL) != 0 {
                    libc::kill(pid, libc::SIGKILL);
                }
            }
        }
    }
}

impl Drop for GroupGuard {
    fn drop(&mut self) {
        if self.armed {
            self.kill();
        }
    }
}

async fn read_some<R: tokio::io::AsyncRead + Unpin>(reader: &mut Option<R>, buf: &mut [u8]) -> std::io::Result<usize> {
    match reader {
        Some(r) => r.read(buf).await,
        None => std::future::pending().await,
    }
}

async fn run_with_bash(
    bash: &Path,
    script: &str,
    cwd: &str,
    env: &HashMap<String, String>,
    timeout: Duration,
    max_output: usize,
) -> PreconditionResult {
    let bash_label = bash.to_string_lossy().into_owned();
    let mut command = tokio::process::Command::new(bash);
    command
        .arg("-c")
        .arg(script)
        .current_dir(cwd)
        .env_clear()
        .envs(env)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    command.process_group(0);
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(err) => return start_failure(&bash_label, &err.to_string()),
    };
    let mut guard = GroupGuard { pid: child.id(), armed: true };
    let mut stdout = child.stdout.take();
    let mut stderr = child.stderr.take();
    let mut out_buf = vec![0u8; 16 * 1024];
    let mut err_buf = vec![0u8; 16 * 1024];
    let mut captured: Vec<u8> = Vec::new();
    let mut total = 0usize;
    let mut exceeded = false;
    let mut timed_out = false;
    let mut status: Option<ExitStatus> = None;
    let mut exited_at: Option<Instant> = None;
    let mut killed_after_exit = false;
    let deadline = Instant::now() + timeout;

    loop {
        if stdout.is_none() && stderr.is_none() && status.is_some() {
            break;
        }
        let now = Instant::now();
        if status.is_none() && now >= deadline {
            timed_out = true;
            guard.kill();
            #[cfg(not(unix))]
            let _ = child.start_kill();
            break;
        }
        // Bash exited while something it started keeps the pipes open: end that group too.
        if let Some(at) = exited_at {
            let since = now.duration_since(at);
            if !killed_after_exit && since >= Duration::from_millis(50) {
                guard.kill();
            #[cfg(not(unix))]
            let _ = child.start_kill();
                killed_after_exit = true;
            }
            if since >= Duration::from_millis(250) {
                break;
            }
        }
        let tick = if status.is_some() {
            Duration::from_millis(10)
        } else {
            deadline.saturating_duration_since(now).min(Duration::from_millis(25)).max(Duration::from_millis(1))
        };
        tokio::select! {
            read = read_some(&mut stdout, &mut out_buf) => match read {
                Ok(0) | Err(_) => stdout = None,
                Ok(n) => {
                    let room = max_output.saturating_sub(captured.len());
                    captured.extend_from_slice(&out_buf[..n.min(room)]);
                    total += n;
                    if total > max_output { exceeded = true; }
                }
            },
            read = read_some(&mut stderr, &mut err_buf) => match read {
                Ok(0) | Err(_) => stderr = None,
                Ok(n) => {
                    total += n;
                    if total > max_output { exceeded = true; }
                }
            },
            waited = child.wait(), if status.is_none() => {
                match waited {
                    Ok(s) => status = Some(s),
                    Err(_) => status = Some(failed_status()),
                }
                exited_at = Some(Instant::now());
            },
            _ = tokio::time::sleep(tick) => {}
        }
        if exceeded {
            guard.kill();
            #[cfg(not(unix))]
            let _ = child.start_kill();
            break;
        }
    }
    drop(stdout);
    drop(stderr);
    if status.is_none() {
        // Killed above: reap it.
        status = tokio::time::timeout(Duration::from_millis(500), child.wait()).await.ok().and_then(Result::ok);
    }
    guard.armed = false;

    if exceeded {
        return PreconditionResult::Failed { detail: output_limit_failure(max_output) };
    }
    if timed_out {
        return PreconditionResult::Failed {
            detail: lf!("Precondition timed out after %@s.", format_timeout(timeout)),
        };
    }
    let Some(status) = status else {
        return PreconditionResult::Failed { detail: l("Precondition execution was cancelled.") };
    };
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(signal) = status.signal() {
            return PreconditionResult::Failed { detail: lf!("Precondition terminated by signal %d.", signal as i64) };
        }
    }
    let code = status.code().unwrap_or(-1);
    if code != 0 {
        return PreconditionResult::Failed { detail: lf!("Precondition exited with status %d.", code as i64) };
    }
    let text = String::from_utf8_lossy(&captured);
    if text.trim() == "1" {
        PreconditionResult::Pass
    } else {
        PreconditionResult::Skip { detail: skip_detail(&text, MAX_SKIP_DETAIL_CHARACTERS) }
    }
}

/// An exit status for a wait that failed (counted as a failure).
fn failed_status() -> ExitStatus {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        ExitStatus::from_raw(1 << 8)
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::ExitStatusExt;
        ExitStatus::from_raw(1)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn fire_at() -> DateTime<Utc> {
        // 2026-12-01 07:30 in Shanghai.
        Utc.with_ymd_and_hms(2026, 11, 30, 23, 30, 0).unwrap()
    }

    #[test]
    fn skip_detail_takes_the_first_line_and_ellipsizes() {
        assert_eq!(skip_detail("\n  skip: already ran today \nsecond\n", 200), "skip: already ran today");
        let long = "a".repeat(260);
        let detail = skip_detail(&long, 200);
        assert_eq!(detail.chars().count(), 200);
        assert!(detail.ends_with('…'));
        assert_eq!(skip_detail("abc", 1), "a");
        assert!(!skip_detail("  \r\n ", 200).is_empty());
    }

    #[test]
    fn working_directories_expand_against_the_home() {
        assert_eq!(expand_working_directory(" ~ ", "/h"), "/h");
        assert_eq!(expand_working_directory("~/repo", "/h"), Path::new("/h").join("repo").to_string_lossy());
        assert_eq!(expand_working_directory("/abs", "/h"), "/abs");
        assert_eq!(expand_working_directory("   ", "/h"), "");
    }

    #[test]
    fn timeouts_print_as_the_app_prints_them() {
        assert_eq!(format_timeout(Duration::from_secs(30)), "30");
        assert_eq!(format_timeout(Duration::from_millis(250)), "0.25");
        assert_eq!(format_timeout(Duration::from_millis(1500)), "1.5");
    }

    #[test]
    fn the_environment_carries_the_task_and_its_time_zone() {
        let base: HashMap<String, String> = [("PATH".to_string(), "/usr/bin:/bin".to_string())].into_iter().collect();
        let env = build_environment(&base, "t1", "Brief", fire_at(), TriggerKind::Manual, Some("Asia/Singapore"), "/h");
        assert_eq!(env["FUGUE_SCHEDULE_TASK_ID"], "t1");
        assert_eq!(env["FUGUE_SCHEDULE_TASK_NAME"], "Brief");
        assert_eq!(env["FUGUE_SCHEDULE_FIRE_AT"], "2026-11-30T23:30:00Z");
        assert_eq!(env["FUGUE_SCHEDULE_TRIGGER"], "manual");
        assert_eq!(env["TZ"], "Asia/Singapore");
        assert_eq!(env["FUGUE_SCHEDULE_TIME_ZONE"], "Asia/Singapore");
        let unknown = build_environment(&base, "t", "n", fire_at(), TriggerKind::Scheduled, Some("Mars/Olympus"), "/h");
        assert_eq!(unknown["TZ"], "Mars/Olympus");
    }

    #[cfg(unix)]
    mod unix_bash {
        use super::*;

        fn temp_dir(tag: &str) -> PathBuf {
            let dir = std::env::temp_dir().join(format!("fugue-precondition-{tag}-{}", uuid::Uuid::new_v4().simple()));
            std::fs::create_dir_all(&dir).unwrap();
            dir
        }

        async fn run_in(dir: &Path, script: &str, opts: PreconditionOptions) -> PreconditionResult {
            run(script, &dir.to_string_lossy(), "t1", "Brief", fire_at(), TriggerKind::Scheduled, None, &opts).await
        }

        // FeishuSchedulePreconditionSilentCleanupTests.testPreconditionRunnerPassEnvPathTildeCwdAndClosedStdin
        #[tokio::test]
        async fn precondition_runner_pass_env_path_tilde_cwd_and_closed_stdin() {
            let fake_home = temp_dir("home");
            let work = fake_home.join("repo");
            std::fs::create_dir_all(&work).unwrap();
            let home = fake_home.to_string_lossy().into_owned();

            let path_value = augmented_path(Some("/custom/bin:/usr/bin:/bin"), &home);
            let parts: Vec<&str> = path_value.split(':').collect();
            assert_eq!(parts[0], "/custom/bin");
            let local_bin = format!("{home}/.local/bin");
            for required in [local_bin.as_str(), "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
                assert!(parts.contains(&required), "missing {required}");
            }
            let unique: std::collections::HashSet<_> = parts.iter().collect();
            assert_eq!(unique.len(), parts.len());
            // The user's extras go before the first system directory.
            let homebrew = parts.iter().position(|p| *p == "/opt/homebrew/bin").unwrap();
            assert!(homebrew < parts.iter().position(|p| *p == "/usr/bin").unwrap());

            let script = r#"
if read -r stdin_line; then echo "stdin was open"; exit 0; fi
{
  printf 'PWD=%s\n' "$PWD"
  printf 'PATH=%s\n' "$PATH"
  printf 'TASK_ID=%s\n' "$FUGUE_SCHEDULE_TASK_ID"
  printf 'TASK_NAME=%s\n' "$FUGUE_SCHEDULE_TASK_NAME"
  printf 'FIRE_AT=%s\n' "$FUGUE_SCHEDULE_FIRE_AT"
  printf 'TRIGGER=%s\n' "$FUGUE_SCHEDULE_TRIGGER"
} > env-dump.txt
printf '  1  \n'
"#;
            let opts = PreconditionOptions {
                base_environment: Some([("PATH".to_string(), "/usr/bin:/bin".to_string())].into_iter().collect()),
                home_directory: Some(home.clone()),
                ..Default::default()
            };
            let result = run(script, "~/repo", "task-abc-123", "Morning Brief", fire_at(), TriggerKind::Scheduled, None, &opts).await;
            assert_eq!(result, PreconditionResult::Pass);
            let dumped = std::fs::read_to_string(work.join("env-dump.txt")).unwrap();
            assert!(dumped.contains("TASK_ID=task-abc-123"));
            assert!(dumped.contains("TASK_NAME=Morning Brief"));
            assert!(dumped.contains("FIRE_AT=2026-11-30T23:30:00Z"));
            assert!(dumped.contains("TRIGGER=scheduled"));
            assert!(dumped.contains("/opt/homebrew/bin"));
            assert!(dumped.contains(&local_bin));
            assert!(dumped.contains("repo"));

            let manual = run(
                r#"[[ "$FUGUE_SCHEDULE_TRIGGER" == "manual" ]] && echo 1 || echo "wrong trigger: $FUGUE_SCHEDULE_TRIGGER""#,
                &work.to_string_lossy(),
                "task-abc-123",
                "Morning Brief",
                fire_at(),
                TriggerKind::Manual,
                None,
                &PreconditionOptions { home_directory: Some(home), ..Default::default() },
            )
            .await;
            assert_eq!(manual, PreconditionResult::Pass);
            let _ = std::fs::remove_dir_all(&fake_home);
        }

        // FeishuSchedulePreconditionSilentCleanupTests.testPreconditionRunnerSkipFirstLineTruncationAndEmptyOutput
        #[tokio::test]
        async fn precondition_runner_skip_first_line_truncation_and_empty_output() {
            let dir = temp_dir("skip");
            let d = PreconditionOptions::default;
            assert_eq!(
                run_in(&dir, r"printf 'skip: already ran today\nsecond line ignored\n'", d()).await,
                PreconditionResult::Skip { detail: "skip: already ran today".into() }
            );
            assert_eq!(run_in(&dir, "echo 0", d()).await, PreconditionResult::Skip { detail: "0".into() });
            let long = "a".repeat(260);
            match run_in(&dir, &format!("printf '%s\\n' '{long}'"), d()).await {
                PreconditionResult::Skip { detail } => {
                    assert!(detail.chars().count() <= 200);
                    assert!(detail.starts_with(&"a".repeat(50)));
                    assert!(detail.ends_with('…'));
                }
                other => panic!("expected skip, got {other:?}"),
            }
            match run_in(&dir, ":", d()).await {
                PreconditionResult::Skip { detail } => assert!(!detail.is_empty()),
                other => panic!("expected skip, got {other:?}"),
            }
            let _ = std::fs::remove_dir_all(&dir);
        }

        fn pid_alive(pid: i32) -> bool {
            // SAFETY: signal 0 only checks for the process.
            unsafe { libc::kill(pid, 0) == 0 }
        }

        // FeishuSchedulePreconditionSilentCleanupTests.testPreconditionRunnerFailuresMissingCwdNonZeroTimeoutKillsProcessGroupAndOutputLimit
        #[tokio::test]
        async fn precondition_runner_failures_missing_cwd_non_zero_timeout_kills_process_group_and_output_limit() {
            let dir = temp_dir("fail");
            let missing = dir.join("does-not-exist");
            match run_in(&missing, "echo 1", PreconditionOptions::default()).await {
                PreconditionResult::Failed { detail } => assert!(detail.contains("does-not-exist"), "{detail}"),
                other => panic!("expected failed, got {other:?}"),
            }
            match run_in(&dir, "echo 1; exit 7", PreconditionOptions::default()).await {
                PreconditionResult::Failed { detail } => assert!(detail.contains('7'), "{detail}"),
                other => panic!("expected failed, got {other:?}"),
            }

            let pid_file = dir.join("grandchild.pid");
            let script = format!(
                "/bin/sleep 30 &\nchild_pid=$!\necho \"$child_pid\" > \"{}\"\nwait \"$child_pid\"\n",
                pid_file.display()
            );
            let started = Instant::now();
            let timed_out = run_in(&dir, &script, PreconditionOptions { timeout: Duration::from_millis(250), ..Default::default() }).await;
            assert!(started.elapsed() < Duration::from_secs(3));
            match timed_out {
                PreconditionResult::Failed { detail } => {
                    assert!(detail.contains("0.25"), "{detail}");
                }
                other => panic!("expected timeout failure, got {other:?}"),
            }
            let raw = std::fs::read_to_string(&pid_file).expect("the script wrote its child's pid");
            let child: i32 = raw.trim().parse().unwrap();
            let mut alive = true;
            for _ in 0..20 {
                if !pid_alive(child) {
                    alive = false;
                    break;
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
            if alive {
                unsafe { libc::kill(child, libc::SIGKILL) };
            }
            assert!(!alive, "the grandchild {child} must die with the process group");

            let cap = |max| PreconditionOptions { max_output_bytes: max, ..Default::default() };
            match run_in(&dir, "head -c 1024 /dev/zero | tr '\\0' 'x'", cap(512)).await {
                PreconditionResult::Failed { detail } => assert!(detail.contains("512"), "{detail}"),
                other => panic!("expected output-limit failure, got {other:?}"),
            }
            match run_in(&dir, "head -c 300 /dev/zero | tr '\\0' 'a'; head -c 300 /dev/zero | tr '\\0' 'b' >&2", cap(512)).await {
                PreconditionResult::Failed { detail } => assert!(detail.contains("512"), "{detail}"),
                other => panic!("expected output-limit failure, got {other:?}"),
            }
            assert_eq!(
                run_in(&dir, "head -c 510 /dev/zero | tr '\\0' 'b' >&2; printf '1\\n'", cap(512)).await,
                PreconditionResult::Pass
            );

            let orphan_start = Instant::now();
            assert_eq!(
                run_in(&dir, "/bin/sleep 30 & echo 1", PreconditionOptions { timeout: Duration::from_secs(3), ..Default::default() }).await,
                PreconditionResult::Pass
            );
            assert!(orphan_start.elapsed() < Duration::from_millis(1500));

            // Two at once: neither blocks the runtime.
            let (a, b) = tokio::join!(
                run_in(&dir, "/bin/sleep 0.2; echo 1", PreconditionOptions::default()),
                run_in(&dir, "echo 1", PreconditionOptions::default())
            );
            assert_eq!((a, b), (PreconditionResult::Pass, PreconditionResult::Pass));
            let _ = std::fs::remove_dir_all(&dir);
        }

        #[tokio::test]
        async fn output_limit_message_in_kib() {
            let dir = temp_dir("kib");
            match run_in(&dir, "head -c 3000 /dev/zero | tr '\\0' 'x'", PreconditionOptions { max_output_bytes: 2048, ..Default::default() }).await {
                PreconditionResult::Failed { detail } => assert!(detail.contains('2'), "{detail}"),
                other => panic!("expected failure, got {other:?}"),
            }
            let _ = std::fs::remove_dir_all(&dir);
        }

        // FeishuSchedulePreconditionSilentCleanupTests.testPreconditionRealMigrationScriptMorningBriefStructure
        #[tokio::test]
        async fn precondition_real_migration_script_morning_brief_structure() {
            let root = temp_dir("brief");
            let repo = root.join("copilot-repo");
            let ideas = repo.join("ideas");
            let runs = root.join("brief-runs");
            std::fs::create_dir_all(&ideas).unwrap();
            std::fs::write(ideas.join("01-notes.md"), "# Placeholder idea\n").unwrap();
            let script = format!(
                r#"export LC_ALL=C
week=${{IDEAS_WEEK:-$(/bin/date +%G-W%V)}}
today=${{BRIEF_DAY:-$(/bin/date +%F)}}
hour=${{BRIEF_HOUR:-$(/bin/date +%H)}}
dir=${{BRIEF_RUNS_DIR:-{runs}}}
if [ -e "$dir/$today" ]; then echo "skip: brief already ran today"; exit 0; fi
first=${{IDEAS_FIRST_WEEK:-2026-W48}}
if [ "$hour" -lt 8 ] && ! [[ "$week" < "$first" ]] && ! grep -Fqs "每周深挖（$week）" ideas/[0-9]*.md; then echo "skip: deep dive pending, brief moves to 08:30"; exit 0; fi
mkdir -p "$dir"
find "$dir" -type f -mtime +30 -delete
: > "$dir/$today"
echo 1
"#,
                runs = runs.display()
            );
            let env = |hour: &str| -> HashMap<String, String> {
                [
                    ("PATH", "/usr/bin:/bin"),
                    ("IDEAS_WEEK", "2026-W49"),
                    ("BRIEF_DAY", "2026-12-01"),
                    ("BRIEF_HOUR", hour),
                    ("IDEAS_FIRST_WEEK", "2026-W48"),
                ]
                .into_iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .chain([("BRIEF_RUNS_DIR".to_string(), runs.to_string_lossy().into_owned())])
                .collect()
            };
            let opts = |hour: &str| PreconditionOptions { base_environment: Some(env(hour)), ..Default::default() };
            assert_eq!(
                run_in(&repo, &script, opts("07")).await,
                PreconditionResult::Skip { detail: "skip: deep dive pending, brief moves to 08:30".into() }
            );
            assert!(!runs.join("2026-12-01").exists());
            std::fs::write(ideas.join("01-notes.md"), "## 每周深挖（2026-W49）\nDone.\n").unwrap();
            assert_eq!(run_in(&repo, &script, opts("07")).await, PreconditionResult::Pass);
            assert!(runs.join("2026-12-01").exists());
            assert_eq!(
                run_in(&repo, &script, opts("08")).await,
                PreconditionResult::Skip { detail: "skip: brief already ran today".into() }
            );
            let _ = std::fs::remove_dir_all(&root);
        }
    }
}
