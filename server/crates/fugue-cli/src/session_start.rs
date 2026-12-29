//! `fugue __internal session-start`: an agent's SessionStart hook. Prints the terminal's live
//! ids for the agent's context and tells Fugue that the agent's session began (the Swift CLI's
//! `ControlCLIRunner` branch, with its deadlines: the agent kills a hook after five seconds).

use crate::client;
use crate::failure::{Failure, Result};
use crate::parser::{self, Stdin};
use crate::request::{Request, PANE_ENV, SOCKET_ENV, STATE_DIR_ENV, TERMINAL_CREATOR};
use crate::runner::{err, println_out};
use crate::state_dir::{self, Env};
use serde_json::{Map, Value};
use std::path::PathBuf;
use std::time::{Duration, Instant};

/// The whole hook must be done well inside the agent's five seconds.
const HOOK_BUDGET_MS: i64 = 4500;

/// What the agent's SessionStart payload says (`parseSessionStartHookInput`).
#[derive(Debug, Default, PartialEq, Eq)]
pub struct HookInput {
    /// Lower case: `startup`, `resume`, `clear`, `compact`.
    pub source: Option<String>,
    pub session_id: Option<String>,
    pub hook_event_name: Option<String>,
}

pub fn parse_hook_input(data: &[u8]) -> HookInput {
    let Ok(Value::Object(object)) = serde_json::from_slice::<Value>(data) else {
        return HookInput::default();
    };
    let first = |keys: &[&str]| -> Option<String> {
        keys.iter()
            .filter_map(|key| object.get(*key).and_then(Value::as_str))
            .map(str::trim)
            .find(|value| !value.is_empty())
            .map(str::to_string)
    };
    HookInput {
        source: first(&["source"]).map(|s| s.to_lowercase()),
        session_id: first(&["session_id", "sessionId", "conversationId", "conversation_id", "thread_id", "threadId"]),
        hook_event_name: first(&["hook_event_name", "hookEventName"]),
    }
}

const NESTED_AGENT_BOUNDARY_NAMES: &[&str] =
    &["fugue", "fuguedev", "fugueqa", "fuguedebug", "xctest", "swift-test", "swiftpm-testing-helper"];

const CODING_AGENT_EXECUTABLES: &[&str] = &[
    "claude", "claude-code", "claudecode", "codex", "openai-codex", "agy", "antigravity", "antigravity-cli",
    "cursor-agent", "trae", "traex", "trae-cli", "trae-agent",
];

/// True when the ancestors (from the parent upwards) hold two coding agents before Fugue or a
/// test runner: an agent run by another agent's tool (`codex exec` inside `claude`) is not the
/// terminal's own session.
pub fn is_nested_coding_agent_chain(ancestor_names: &[String]) -> bool {
    let mut agents = 0;
    for raw in ancestor_names {
        let base = raw.rsplit('/').next().unwrap_or("").trim().to_lowercase();
        if base.is_empty() {
            continue;
        }
        if NESTED_AGENT_BOUNDARY_NAMES.contains(&base.as_str()) {
            break;
        }
        if CODING_AGENT_EXECUTABLES.contains(&base.as_str()) {
            agents += 1;
            if agents >= 2 {
                return true;
            }
        }
    }
    false
}

/// The executable names of this process's ancestors, the parent first.
#[cfg(target_os = "macos")]
fn ancestor_names(max_depth: usize) -> Vec<String> {
    let mut names = Vec::new();
    let mut pid = unsafe { libc::getppid() };
    let mut visited = std::collections::HashSet::new();
    for _ in 0..max_depth {
        if pid <= 1 || !visited.insert(pid) {
            break;
        }
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of::<libc::proc_bsdinfo>() as libc::c_int;
        let got = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&mut info as *mut libc::proc_bsdinfo).cast(), size) };
        if got != size {
            break;
        }
        let mut path = [0u8; 4096];
        let len = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
        if len > 0 {
            let full = String::from_utf8_lossy(&path[..len as usize]).into_owned();
            let base = full.rsplit('/').next().unwrap_or("").to_string();
            if !base.is_empty() {
                names.push(base);
            }
        } else {
            let comm: Vec<u8> = info.pbi_comm.iter().take_while(|c| **c != 0).map(|c| *c as u8).collect();
            if !comm.is_empty() {
                names.push(String::from_utf8_lossy(&comm).into_owned());
            }
        }
        let parent = info.pbi_ppid as libc::pid_t;
        if parent == pid {
            break;
        }
        pid = parent;
    }
    names
}

#[cfg(target_os = "linux")]
fn ancestor_names(max_depth: usize) -> Vec<String> {
    let mut names = Vec::new();
    let mut pid = unsafe { libc::getppid() } as i64;
    let mut visited = std::collections::HashSet::new();
    for _ in 0..max_depth {
        if pid <= 1 || !visited.insert(pid) {
            break;
        }
        let Ok(stat) = std::fs::read_to_string(format!("/proc/{pid}/stat")) else { break };
        // `pid (comm) state ppid …`; the name may hold spaces and parentheses.
        let (Some(open), Some(close)) = (stat.find('('), stat.rfind(')')) else { break };
        let exe = std::fs::read_link(format!("/proc/{pid}/exe")).ok();
        let base = exe
            .as_ref()
            .and_then(|p| p.file_name())
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| stat[open + 1..close].to_string());
        if !base.is_empty() {
            names.push(base);
        }
        let Some(parent) = stat[close + 1..].split_whitespace().nth(1).and_then(|p| p.parse::<i64>().ok()) else { break };
        if parent == pid {
            break;
        }
        pid = parent;
    }
    names
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn ancestor_names(_max_depth: usize) -> Vec<String> {
    Vec::new()
}

/// Where a failed hook leaves a line (`sessionStartFailureLogURL`).
pub fn failure_log_path(env: &Env) -> PathBuf {
    if let Some(raw) = env.get(STATE_DIR_ENV).filter(|raw| !raw.trim().is_empty()) {
        if let Ok(dir) = state_dir::resolve(raw, false) {
            return dir.join("logs/session-start.log");
        }
    }
    state_dir::effective_home().join("Library/Logs/Fugue/session-start.log")
}

struct FailureNote<'a> {
    agent: Option<&'a str>,
    source: Option<&'a str>,
    attempts: usize,
    elapsed_ms: i64,
    socket: &'a str,
    pane: &'a str,
    reason: &'a str,
}

/// Appends one line to the failure log; never disturbs the hook.
fn log_failure(env: &Env, note: FailureNote) {
    use std::io::Write;
    let path = failure_log_path(env);
    let Some(dir) = path.parent() else { return };
    if !dir.exists() {
        if std::fs::create_dir_all(dir).is_err() {
            return;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700));
        }
    }
    let reason = note.reason.replace(['\r', '\n'], " ");
    let or_missing = |value: &str| if value.is_empty() { "(missing)".to_string() } else { value.to_string() };
    let line = format!(
        "{} agent={} source={} attempts={} elapsed_ms={} pane={} socket={} reason={}\n",
        chrono::Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ"),
        note.agent.unwrap_or("unknown"),
        note.source.unwrap_or("unknown"),
        note.attempts,
        note.elapsed_ms,
        or_missing(note.pane),
        or_missing(note.socket),
        reason.trim(),
    );
    const MAX_LOG_BYTES: usize = 256 * 1024;
    if let Ok(existing) = std::fs::read(&path) {
        if existing.len() > MAX_LOG_BYTES {
            let _ = std::fs::write(&path, &existing[existing.len() - MAX_LOG_BYTES / 2..]);
        }
    }
    let mut options = std::fs::OpenOptions::new();
    options.append(true).create(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    if let Ok(mut file) = options.open(&path) {
        let _ = file.write_all(line.as_bytes());
    }
}

struct WhoamiFailure {
    underlying: Failure,
    attempts: usize,
}

/// `whoami` until it names a live terminal or `max_wait` is over: a terminal that has only just
/// started may not be known to the app yet (`exchangeSessionStartWhoamiWithDiagnostics`).
fn whoami_with_retries(
    request: &Request,
    path: &str,
    max_wait: Duration,
    per_attempt: Duration,
    exchange: &dyn Fn(&Request, &str, Duration) -> Result<Value>,
) -> std::result::Result<(Value, usize), WhoamiFailure> {
    const RETRY_DELAYS_MS: [u64; 4] = [100, 200, 350, 500];
    let deadline = Instant::now() + max_wait.max(Duration::from_millis(100));
    let mut attempts = 0;
    let mut last: Failure;
    loop {
        attempts += 1;
        let remaining = deadline.saturating_duration_since(Instant::now());
        let timeout = if remaining.is_zero() { Duration::from_millis(200) } else { per_attempt.min(remaining) }
            .max(Duration::from_millis(200));
        match exchange(request, path, timeout) {
            Ok(value) => {
                if value.get("block_id").and_then(Value::as_str).is_some_and(|id| !id.is_empty()) {
                    return Ok((value, attempts));
                }
                last = Failure::new("No matching live terminal (whoami returned null block_id)");
            }
            Err(failure) => last = failure,
        }
        let left = deadline.saturating_duration_since(Instant::now());
        // Under 150 ms after the pause there would be no time left to log and print.
        if left <= Duration::from_millis(150) {
            break;
        }
        let delay = Duration::from_millis(RETRY_DELAYS_MS[(attempts - 1).min(RETRY_DELAYS_MS.len() - 1)]);
        std::thread::sleep(delay.min(left - Duration::from_millis(150)));
    }
    Err(WhoamiFailure { underlying: last, attempts })
}

/// Runs the hook with the whole command line (`__internal session-start …`).
pub fn run(args: &[String], env: &Env) -> i32 {
    if is_nested_coding_agent_chain(&ancestor_names(16)) {
        return 0;
    }
    let input = parse_hook_input(&crate::hook_stdin::read_waiting(64 * 1024, Duration::from_millis(50)));
    let mut naming = false;
    let mut target_agent: Option<String> = None;
    let mut index = 2;
    while index < args.len() {
        if args[index] == "--agent" {
            index += 1;
            match args.get(index).and_then(|a| parser::normalize_coding_agent(a)) {
                Some(a) => target_agent = Some(a.to_string()),
                None => {
                    err("fugue: Unknown agent\n");
                    return 1;
                }
            }
        } else {
            match parser::parse_session_naming_flag(&args[index]) {
                Ok(n) => naming = n,
                Err(e) => {
                    err(&format!("fugue: {}\n", e.message));
                    return 1;
                }
            }
        }
        index += 1;
    }
    let agent = target_agent.as_deref();
    let started = Instant::now();
    let elapsed_ms = || started.elapsed().as_millis() as i64;
    let socket = env.get(SOCKET_ENV).cloned().unwrap_or_default();
    let pane = env.get(PANE_ENV).cloned().unwrap_or_default();
    let fallback = || {
        if let Some(text) = parser::session_start_output(None, agent, naming) {
            println_out(&text);
        }
        0
    };
    let log = |attempts: usize, reason: &str| {
        let note = FailureNote {
            agent,
            source: input.source.as_deref(),
            attempts,
            elapsed_ms: elapsed_ms(),
            socket: &socket,
            pane: &pane,
            reason,
        };
        log_failure(env, note);
    };
    if socket.is_empty() || pane.is_empty() {
        if !socket.is_empty() || !pane.is_empty() {
            let missing = if socket.is_empty() { SOCKET_ENV } else { PANE_ENV };
            log(0, &format!("Missing {missing} in terminal environment"));
        }
        return fallback();
    }
    let prepared = (|| -> Result<(Request, String)> {
        let invocation = parser::parse(&["whoami".to_string(), "--json".to_string()], env, &Stdin::real())?;
        Ok((invocation.request, client::discover(env)?))
    })();
    let (request, path) = match prepared {
        Ok(pair) => pair,
        Err(failure) => {
            log(1, &failure.message);
            return fallback();
        }
    };
    let (mut value, _) = match whoami_with_retries(
        &request,
        &path,
        Duration::from_millis(3800),
        Duration::from_millis(1200),
        &client::exchange_within,
    ) {
        Ok(found) => found,
        Err(failure) => {
            log(failure.attempts, &failure.underlying.message);
            return fallback();
        }
    };
    let block_id = value.get("block_id").and_then(Value::as_str).filter(|id| !id.is_empty()).map(str::to_string);
    // Tells Fugue the agent's session began; whatever it answers, the hook goes on.
    let forward = |timeout_ms: i64| -> Option<Value> {
        let (agent, block_id) = (agent?, block_id.as_deref()?);
        let mut hook_args = Map::new();
        hook_args.insert("block_id".into(), Value::from(block_id));
        hook_args.insert("agent".into(), Value::from(agent));
        hook_args.insert("event".into(), Value::from("SessionStart"));
        if let Some(source) = &input.source {
            hook_args.insert("source".into(), Value::from(source.clone()));
        }
        if let Some(session_id) = &input.session_id {
            hook_args.insert("session_id".into(), Value::from(session_id.clone()));
        }
        let request = Request::call(&format!("{TERMINAL_CREATOR}.agent_hook"), hook_args);
        client::exchange_within(&request, &path, Duration::from_millis(timeout_ms.max(1) as u64)).ok()
    };
    // After `/clear` the tab's label is reset by the app: ask first, so the label printed is the new one.
    let clear_first = input.source.as_deref() == Some("clear")
        && agent.is_some()
        && block_id.is_some()
        && HOOK_BUDGET_MS - elapsed_ms() >= 600;
    if clear_first {
        let remaining = HOOK_BUDGET_MS - elapsed_ms();
        if let Some(reply) = forward((remaining - 300).clamp(100, 300)) {
            let label = reply
                .get("result")
                .and_then(|r| r.get("window_label"))
                .and_then(Value::as_str)
                .or_else(|| reply.get("window_label").and_then(Value::as_str))
                .map(str::to_string);
            if let (Some(label), Some(map)) = (label, value.as_object_mut()) {
                map.insert("window_label".into(), Value::from(label));
            }
        }
    }
    // The context is printed before the other hook calls, so a slow one cannot cost the agent it.
    if let Some(text) = parser::session_start_output(Some(&value), agent, naming) {
        println_out(&text);
    }
    if !clear_first && agent.is_some() && block_id.is_some() {
        let remaining = HOOK_BUDGET_MS - elapsed_ms();
        if remaining >= 200 {
            let _ = forward(remaining.min(800));
        }
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::cell::Cell;

    fn names(list: &[&str]) -> Vec<String> {
        list.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn the_hook_payload_gives_the_source_and_the_session() {
        let input = parse_hook_input(br#"{"source":" Clear ","sessionId":"abc","hook_event_name":"SessionStart"}"#);
        assert_eq!(input.source.as_deref(), Some("clear"));
        assert_eq!(input.session_id.as_deref(), Some("abc"));
        assert_eq!(input.hook_event_name.as_deref(), Some("SessionStart"));
        // The first key that has text wins; blank values and other types are skipped.
        let input = parse_hook_input(br#"{"session_id":"  ","conversationId":7,"thread_id":"t1"}"#);
        assert_eq!(input.session_id.as_deref(), Some("t1"));
        assert_eq!(input.source, None);
        assert_eq!(parse_hook_input(b""), HookInput::default());
        assert_eq!(parse_hook_input(b"[1]"), HookInput::default());
        assert_eq!(parse_hook_input(b"not json"), HookInput::default());
    }

    #[test]
    fn an_agent_started_by_another_agent_is_nested() {
        assert!(!is_nested_coding_agent_chain(&names(&["claude", "zsh", "Fugue"])));
        assert!(is_nested_coding_agent_chain(&names(&["codex", "zsh", "claude", "zsh", "Fugue"])));
        assert!(is_nested_coding_agent_chain(&names(&["/usr/local/bin/AGY", "bash", "/opt/Claude"])));
        // Fugue or a test runner ends the chain: what is above it is another terminal.
        assert!(!is_nested_coding_agent_chain(&names(&["claude", "zsh", "fugue", "claude"])));
        assert!(!is_nested_coding_agent_chain(&names(&["claude", "xctest", "codex"])));
        assert!(!is_nested_coding_agent_chain(&names(&["", "zsh", "node"])));
    }

    #[test]
    fn whoami_is_asked_again_until_the_terminal_is_known() {
        let request = Request::op("whoami");
        let calls = Cell::new(0);
        let exchange = |_: &Request, _: &str, timeout: Duration| -> Result<Value> {
            assert!(timeout >= Duration::from_millis(200) && timeout <= Duration::from_millis(1200));
            calls.set(calls.get() + 1);
            match calls.get() {
                1 => Err(Failure::new("Fugue is not running at this socket")),
                2 => Ok(json!({"ok": true, "block_id": null})),
                _ => Ok(json!({"ok": true, "block_id": "block:1"})),
            }
        };
        let (value, attempts) =
            whoami_with_retries(&request, "/x", Duration::from_millis(3800), Duration::from_millis(1200), &exchange)
                .unwrap_or_else(|f| panic!("{}", f.underlying.message));
        assert_eq!(value["block_id"], "block:1");
        assert_eq!(attempts, 3);
    }

    #[test]
    fn whoami_gives_up_at_the_deadline_with_the_last_reason() {
        let request = Request::op("whoami");
        let exchange = |_: &Request, _: &str, _: Duration| -> Result<Value> { Ok(json!({"ok": true})) };
        let started = Instant::now();
        let failure = whoami_with_retries(&request, "/x", Duration::from_millis(400), Duration::from_millis(1200), &exchange)
            .err()
            .expect("no terminal");
        assert!(started.elapsed() < Duration::from_millis(1500));
        assert!(failure.attempts >= 2);
        assert_eq!(failure.underlying.message, "No matching live terminal (whoami returned null block_id)");
    }

    #[test]
    fn the_failure_log_is_in_the_state_directory_when_one_is_named() {
        let dir = std::env::temp_dir().join(format!("fugue-session-start-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let env: Env = [(STATE_DIR_ENV.to_string(), dir.to_string_lossy().into_owned())].into_iter().collect();
        let path = failure_log_path(&env);
        assert!(path.ends_with("logs/session-start.log"));
        log_failure(
            &env,
            FailureNote { agent: Some("claude"), source: None, attempts: 2, elapsed_ms: 7, socket: "", pane: "p", reason: "a\nb " },
        );
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.ends_with(" agent=claude source=unknown attempts=2 elapsed_ms=7 pane=p socket=(missing) reason=a b\n"), "{text}");
        let _ = std::fs::remove_dir_all(&dir);
        assert!(failure_log_path(&Env::new()).ends_with("Library/Logs/Fugue/session-start.log"));
    }
}
