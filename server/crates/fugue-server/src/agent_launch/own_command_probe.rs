//! What a registered command (`own_commands`) really starts, found by running it: the agent, its
//! version, the folder it keeps its account and conversations in, and its models.
//!
//! - `agent.commands.check {id}`, or `{command, agent?, config_dir?}` as the form has them unsaved →
//!   `{code, message, details, agent, agent_name, version, config_dir, models}`. `code` is null when the
//!   command can be used, else an `OwnCommandError`'s (`agent_command_missing`, …) with its text.
//!   `agent` is null when Fugue cannot tell which one it is. `models`: how many it lists, null when
//!   it listed none. Run only when the user asks; nothing is saved.
//! - `agent.commands.models {id, refresh?}` → an `agent.catalog` entry for the command, with
//!   `models_state` `ok` or `failed` (`models_error`, `message`, `details`). No built-in list stands in for one
//!   the command did not give.
//!
//! The folder is read off the agent's own process ([`look`]): the command is run by the user's
//! login shell, as a terminal runs it, so an alias, a function and a script that names the
//! program by its path are all followed. Its arguments have the agent wait for requests on an
//! input that stays silent, and it is ended as soon as its process has been seen. No request is
//! made and no conversation begins.
//!
//! [`verify`] does this before each launch of a command registered with a folder. A launch passes
//! the first prompt on the command line, so this is the last moment to keep it from another
//! account.

use super::agents::Agent;
use super::claude_setup::{folder_readable, is_runtime_or_shell, is_version_name, process_folder, same_folder};
use super::models::{self, Prober, RunRequest, CLAUDE_REQUESTS_ARGS};
use super::own_commands::{self, OwnCommand};
use super::shell::posix;
use crate::state::ServerState;
use anyhow::Result;
use fugue_agents::detect::{agent_by_program, agent_by_text, detect_agent, ProcessFacts};
use fugue_conversations::agent_command::command_word;
use fugue_conversations::own_command::OwnCommandError;
use fugue_protocol::AgentId;
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How long a command may take to have its agent running, its shell's startup included.
const LOOK_TIMEOUT: Duration = Duration::from_secs(25);
/// How long a program that is no agent by its name runs before it is taken for the one the
/// command starts, not for a step on the way there.
const SETTLED: Duration = Duration::from_millis(1500);
const VERSION_TIMEOUT: Duration = Duration::from_secs(15);

/// The agent a command started.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Seen {
    /// None: a program that does not say which agent it is.
    pub agent: Option<Agent>,
    pub folder: Option<PathBuf>,
}

fn known(id: &AgentId) -> Option<Agent> {
    Agent::parse(id.as_str())
}

/// The agent whose own program process `pid` is, by its file or its script; none for a wrapper,
/// whatever it is called (`claude-work`), as what it starts may be set up differently.
pub(super) fn agent_of_program(executable: &str, argv: &[String]) -> Option<Agent> {
    let name = |path: &str| path.rsplit(['/', '\\']).next().unwrap_or("").trim_start_matches('-').to_string();
    let named = |path: &str| agent_by_program(&name(path)).as_ref().and_then(known);
    let file = name(executable);
    let first = argv.first().map(String::as_str).unwrap_or("");
    if fugue_pty::is_known_shell(&file) {
        return None;
    }
    if let Some(agent) = named(&file).or_else(|| named(first)) {
        return Some(agent);
    }
    if is_version_name(&file) && executable.contains("claude") {
        return Some(Agent::Claude);
    }
    let script = argv.iter().skip(1).find(|a| !a.starts_with('-')).filter(|_| is_runtime_or_shell(&file))?;
    if script.contains("/claude-code/") {
        return Some(Agent::Claude);
    }
    let script = name(script);
    named(script.split('.').next().unwrap_or(&script))
}

/// What runs below the shell `shell` now.
enum Running {
    Nothing,
    /// An agent's own program.
    Agent(Agent, i32),
    /// Another program, by its pid.
    Other(i32),
}

fn running_below(shell: i32) -> Running {
    for pid in fugue_pty::job_pids(shell, shell).into_iter().filter(|pid| *pid != shell) {
        let executable = fugue_pty::executable_path(pid).unwrap_or_default();
        if let Some(agent) = agent_of_program(&executable, &fugue_pty::read_process_argv(pid)) {
            return Running::Agent(agent, pid);
        }
    }
    let front = fugue_pty::inspect_process(None, shell);
    let waiting = front.foreground_pid <= 0 || front.foreground_pid == shell || fugue_pty::is_known_shell(&front.program_name);
    if waiting { Running::Nothing } else { Running::Other(front.foreground_pid) }
}

/// Which agent program `pid` is by what else tells it, as a tab's is told.
fn detected(shell: i32, pid: i32) -> Option<Agent> {
    let facts = ProcessFacts {
        program_name: fugue_pty::inspect_process(None, shell).program_name,
        argv: fugue_pty::read_process_argv(pid),
        ..Default::default()
    };
    detect_agent(&facts, &[]).as_ref().and_then(known)
}

struct Ran {
    /// The shell knows the command.
    found: bool,
    timed_out: bool,
    output: String,
}

/// Runs `command` with `args` in the user's login shell, until `watch` (given the shell's pid) is
/// satisfied. None where there is no such shell (Windows), or it does not start.
fn run(command: &str, args: &[&str], cwd: Option<&Path>, timeout: Duration, hold_stdin: bool, watch: &(dyn Fn(i32) -> bool + Sync)) -> Option<Ran> {
    let prober = Prober::of_command(command);
    let shell = prober.shell.as_deref()?;
    let token = models::next_probe_token();
    let (found, begin, end) = (format!("__FUGUE_FOUND_{token}__"), format!("__FUGUE_BEGIN_{token}__"), format!("__FUGUE_END_{token}__"));
    let word = command_word(command).ok()?;
    let line = args.iter().fold(command.to_string(), |line, arg| format!("{line} {}", posix::quote(arg)));
    let same_job = in_the_shells_job(shell);
    // Read by zsh, bash, fish and sh alike.
    let script = format!(
        "{same_job}type {word} >/dev/null 2>&1 && command printf '%s\\n' {found}; command printf '%s\\n' {begin}; {line}; command printf '\\n%s\\n' {end}"
    );
    let mut shell_args = models::login_shell_flags(shell).to_vec();
    shell_args.push(&script);
    let out = models::run_with_session(
        RunRequest {
            stop_when: Some(&|text: &str| text.contains(&end)),
            watch: Some(&|pid| watch(pid as i32)),
            hold_stdin,
            cwd: cwd.filter(|dir| dir.is_dir()),
            ..RunRequest::new(shell, &shell_args, &prober.search_path, timeout)
        },
        true,
    )?;
    let output = out.stdout.split_once(&begin).map(|(_, rest)| rest.split(&end).next().unwrap_or(rest)).unwrap_or("");
    Some(Ran { found: out.stdout.contains(&found), timed_out: out.timed_out, output: output.trim().to_string() })
}

/// Has an interactive shell run its commands in its own process group, where they are looked for
/// ([`running_below`]) and ended with it. (bash and fish give each a group of its own.)
fn in_the_shells_job(shell: &Path) -> &'static str {
    match shell.file_name().and_then(|name| name.to_str()) {
        Some("fish") => "status job-control none; ",
        _ => "set +m; ",
    }
}

/// The arguments that have `agent` wait for requests on its standard input.
fn waiting_args(agent: Agent) -> &'static [&'static str] {
    match agent {
        Agent::Claude => &CLAUDE_REQUESTS_ARGS,
        Agent::Agy => &["acp"],
        _ => &["app-server"],
    }
}

fn missing(command: &str) -> OwnCommandError {
    OwnCommandError::Missing { word: command_word(command).unwrap_or_default().to_string() }
}

/// What `command` starts, in `cwd`, for an agent of the kind `agent` whose folder can be read.
pub fn look(command: &str, agent: Agent, cwd: Option<&Path>) -> Result<Seen, OwnCommandError> {
    let seen: Mutex<Option<Seen>> = Mutex::new(None);
    let other: Mutex<Option<(i32, Instant)>> = Mutex::new(None);
    let watch = |shell: i32| {
        let found = match running_below(shell) {
            Running::Nothing => {
                *other.lock() = None;
                return false;
            }
            Running::Agent(is, pid) => Seen { agent: Some(is), folder: process_folder(is, pid) },
            Running::Other(pid) => {
                let mut other = other.lock();
                match *other {
                    Some((same, since)) if same == pid && since.elapsed() >= SETTLED => {}
                    Some((same, _)) if same == pid => return false,
                    _ => {
                        *other = Some((pid, Instant::now()));
                        return false;
                    }
                }
                let is = detected(shell, pid);
                Seen { agent: is, folder: process_folder(is.unwrap_or(agent), pid) }
            }
        };
        *seen.lock() = Some(found);
        true
    };
    let ran = run(command, waiting_args(agent), cwd, LOOK_TIMEOUT, true, &watch).ok_or(OwnCommandError::DidNotStart)?;
    match seen.into_inner() {
        Some(seen) => Ok(seen),
        // (A shell that has not come to the command says nothing of it.)
        None if !ran.found && !ran.timed_out => Err(missing(command)),
        None => Err(OwnCommandError::DidNotStart),
    }
}

/// Whether the login shell knows the command. Yes when it does not answer: typed into a
/// terminal, the command says so itself.
fn exists(command: &str, cwd: Option<&Path>) -> bool {
    let word = command_word(command).unwrap_or_default();
    let prober = Prober::of_command(command);
    let Some(shell) = prober.shell.as_deref() else { return true };
    let token = models::next_probe_token();
    let (found, end) = (format!("__FUGUE_FOUND_{token}__"), format!("__FUGUE_END_{token}__"));
    let script = format!("type {word} >/dev/null 2>&1 && command printf '%s\\n' {found}; command printf '%s\\n' {end}");
    let mut args = models::login_shell_flags(shell).to_vec();
    args.push(&script);
    let request = RunRequest {
        stop_when: Some(&|text: &str| text.contains(&end)),
        cwd: cwd.filter(|dir| dir.is_dir()),
        ..RunRequest::new(shell, &args, &prober.search_path, VERSION_TIMEOUT)
    };
    models::run_with_session(request, true).is_none_or(|out| out.stdout.contains(&found) || !out.stdout.contains(&end))
}

/// Whether `command` may be started in `cwd`: it is there and, when it is registered with a
/// folder that can be read, it starts the registered agent in that folder. Takes a start of the
/// user's shell; call it off the async runtime.
pub fn verify(command: &OwnCommand, cwd: Option<&Path>) -> Result<(), OwnCommandError> {
    let result = match command.config_folder().filter(|_| folder_readable(command.agent)) {
        None => exists(&command.command, cwd).then_some(()).ok_or_else(|| missing(&command.command)),
        Some(_) => look(&command.command, command.agent, cwd).and_then(|seen| compare(command.agent, command.config_dir.as_deref(), &seen)),
    };
    if let Err(error) = &result {
        tracing::warn!(id = %command.id, code = error.code(), "a registered agent command is not started");
    }
    result
}

/// `seen` against what is registered: `agent`, and `config_dir` when it is filled in.
fn compare(agent: Agent, config_dir: Option<&str>, seen: &Seen) -> Result<(), OwnCommandError> {
    if let Some(found) = seen.agent.filter(|found| *found != agent) {
        return Err(OwnCommandError::OtherAgent { registered: agent.display_name().into(), found: found.display_name().into() });
    }
    let Some(registered) = config_dir else { return Ok(()) };
    match (&seen.folder, own_commands::folder(registered)) {
        (Some(found), Some(folder)) if same_folder(found, &folder) => Ok(()),
        (Some(found), _) => Err(OwnCommandError::ConfigDir { registered: registered.into(), found: shown(found) }),
        (None, _) => Err(OwnCommandError::ConfigDirUnreadable),
    }
}

/// A folder as the user would write it (`~/.claude-work`).
fn shown(folder: &Path) -> String {
    fugue_feishu::bridge::launcher::abbreviate_home(&folder.to_string_lossy())
}

/// What `--version` says: the version, and the agent when its text or its process tells it.
fn version(command: &str) -> Result<(Option<String>, Option<Agent>), OwnCommandError> {
    let seen: Mutex<Option<Agent>> = Mutex::new(None);
    let watch = |shell: i32| {
        if let Running::Agent(agent, _) = running_below(shell) {
            *seen.lock() = Some(agent);
        }
        false
    };
    let ran = run(command, &["--version"], None, VERSION_TIMEOUT, false, &watch).ok_or(OwnCommandError::DidNotStart)?;
    if !ran.found {
        return Err(if ran.timed_out { OwnCommandError::DidNotStart } else { missing(command) });
    }
    let output = models::strip_ansi(&ran.output);
    let said = output.lines().find_map(|line| Some((version_in(line)?, agent_by_text(line).as_ref().and_then(known))));
    let (version, named) = said.unzip();
    Ok((version, seen.into_inner().or(named.flatten())))
}

/// `2.1.348` in `2.1.348 (Claude Code)`, `codex-cli 0.180.0` or `v1.2.3`.
fn version_in(line: &str) -> Option<String> {
    let words = line.split_whitespace().map(|w| w.trim_matches(|c: char| !c.is_ascii_alphanumeric()));
    let version = words.map(|w| w.strip_prefix('v').unwrap_or(w)).find(|w| w.starts_with(|c: char| c.is_ascii_digit()) && w.contains('.'))?;
    (version.len() <= 64).then(|| version.to_string())
}

fn check(command: &str, agent: Option<Agent>, config_dir: Option<&str>) -> Value {
    let readable = |agent: &Agent| folder_readable(*agent);
    let look_as = |agent: Agent| look(command, agent, None);
    // Two starts of the shell at once.
    let (version, seen) = std::thread::scope(|scope| {
        let looking = agent.filter(readable).map(|agent| scope.spawn(move || look_as(agent)));
        (version(command), looking.and_then(|l| l.join().ok()))
    });
    let mut error = version.as_ref().err().cloned();
    let (version, named) = version.unwrap_or_default();
    let is = seen.as_ref().and_then(|s| s.as_ref().ok()).and_then(|s| s.agent).or(named);
    let kind = is.or(agent);
    // Not picked yet, or another one than picked: what it is tells how to look.
    let seen = match kind.filter(readable) {
        Some(kind) if error.is_none() && Some(kind) != agent => Some(look_as(kind)),
        _ => seen,
    };
    let folder = match seen {
        Some(Ok(seen)) => {
            error = error.or_else(|| compare(agent.unwrap_or(seen.agent.or(kind)?), config_dir, &Seen { agent: is, ..seen.clone() }).err());
            seen.folder
        }
        Some(Err(found)) => {
            error = error.or(Some(found));
            None
        }
        None => {
            error = error.or_else(|| compare(agent?, None, &Seen { agent: is, folder: None }).err());
            None
        }
    };
    let usable = !matches!(error, Some(OwnCommandError::Missing { .. } | OwnCommandError::DidNotStart));
    let models = kind.filter(|_| usable).and_then(|kind| models::list_own_cached(kind, &Prober::of_command(command), true));
    json!({
        "code": error.as_ref().map(OwnCommandError::code),
        "message": error.as_ref().map(OwnCommandError::text),
        "details": error.as_ref().map(OwnCommandError::details),
        "agent": is.map(Agent::id),
        "agent_name": is.map(Agent::display_name),
        "version": version,
        "config_dir": folder.as_deref().map(shown),
        "models": models.map(|m| m.len()),
    })
}

fn check_rpc(state: &ServerState, params: &Value) -> Result<Value> {
    if params.get("id").is_some_and(|id| !id.is_null()) {
        let saved = own_commands::registered(state, params)?;
        return Ok(check(&saved.command, Some(saved.agent), saved.config_dir.as_deref()));
    }
    // The form as it is: an agent not picked yet is no error.
    let picked = params.get("agent").and_then(Value::as_str).is_some_and(|a| !a.trim().is_empty());
    let mut form = params.clone();
    if !picked {
        form["agent"] = json!(Agent::Claude.id());
    }
    let form = own_commands::from_form(&form, None)?;
    Ok(check(&form.command, picked.then_some(form.agent), form.config_dir.as_deref()))
}

/// The command's agent and models, as an `agent.catalog` entry has an agent's.
fn models_rpc(state: &ServerState, params: &Value) -> Result<Value> {
    let command = own_commands::registered(state, params)?;
    let agent = command.agent;
    let refresh = params.get("refresh").and_then(Value::as_bool).unwrap_or(false);
    let mut entry = command.json();
    for (key, value) in [
        ("supports_model", json!(agent.supports_model())),
        ("supports_resume", json!(agent.supports_resume())),
        ("supports_prompt", json!(agent.supports_prompt())),
        ("supports_fast_mode", json!(agent.supports_fast_mode())),
        ("permission_modes", json!(agent.permission_modes())),
        ("default_permission_mode", json!("default")),
        // `agent.quota` is the usual account's.
        ("shows_quota", json!(false)),
    ] {
        entry[key] = value;
    }
    // Another agent would take the request for its models as a prompt.
    let right_agent = || match folder_readable(agent) {
        true => look(&command.command, agent, None).and_then(|seen| compare(agent, None, &seen)),
        false => exists(&command.command, None).then_some(()).ok_or_else(|| missing(&command.command)),
    };
    let (found, error) = match right_agent() {
        Ok(()) => (models::list_own_cached(agent, &Prober::of_command(&command.command), refresh), None),
        Err(error) => (None, Some(error)),
    };
    entry["models_state"] = json!(if found.is_some() { "ok" } else { "failed" });
    if found.is_none() {
        entry["models_error"] = json!(error.as_ref().map_or("agent_command_no_models", OwnCommandError::code));
        entry["message"] = json!(error.as_ref().map(OwnCommandError::text));
        entry["details"] = json!(error.as_ref().map(OwnCommandError::details));
    }
    let found = found.unwrap_or_default();
    entry["capabilities"] = json!({
        "default": models::capability(agent, "", &found),
        "custom": models::capability(agent, "__custom__", &found),
    });
    entry["models"] = json!(found);
    Ok(entry)
}

/// Answers `agent.commands.check` and `agent.commands.models`; None for any other method.
pub fn dispatch(state: &Arc<ServerState>, method: &str, params: &Value) -> Option<Result<Value>> {
    Some(match method {
        "agent.commands.check" => check_rpc(state, params),
        "agent.commands.models" => models_rpc(state, params),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_agents_own_program_is_told_from_a_wrapper_around_it() {
        let words = |line: &str| line.split(' ').map(String::from).collect::<Vec<_>>();
        for (executable, argv, agent) in [
            ("/opt/bin/claude", "claude --print", Some(Agent::Claude)),
            ("/home/me/.local/share/claude/versions/2.1.339", "claude --print", Some(Agent::Claude)),
            ("/home/me/.local/share/claude/versions/2.1.339", "/x/claude-work", Some(Agent::Claude)),
            ("/usr/bin/node", "node /lib/node_modules/@anthropic-ai/claude-code/cli.js --print", Some(Agent::Claude)),
            ("/usr/bin/node", "node --no-warnings /lib/node_modules/@openai/codex/bin/codex.js app-server", Some(Agent::Codex)),
            ("/usr/bin/node", "cursor-agent models", Some(Agent::Cursor)),
            ("/opt/my tools/codex", "codex app-server", Some(Agent::Codex)),
            // Wrappers, and steps on the way.
            ("/usr/bin/python3", "python3 /home/me/bin/claude-work --print", None),
            ("/bin/sh", "/bin/sh /home/me/bin/codex app-server", None),
            ("/home/me/bin/codex-lab", "codex-lab app-server", None),
            ("/usr/bin/node", "node /home/me/bin/token.js codex", None),
            ("/bin/sleep", "sleep 1", None),
        ] {
            assert_eq!(agent_of_program(executable, &words(argv)), agent, "{argv}");
        }
    }

    #[test]
    fn versions_are_found_in_what_agents_print() {
        for (line, version) in [
            ("2.1.348 (Claude Code)", Some("2.1.348")),
            ("codex-cli 0.180.0", Some("0.180.0")),
            ("tool v1.2.3-beta", Some("1.2.3-beta")),
            ("starting the tunnel", None),
            ("ok.", None),
        ] {
            assert_eq!(version_in(line).as_deref(), version, "{line}");
        }
    }

    #[test]
    fn only_the_registered_agent_in_the_registered_folder_passes() {
        let seen = |agent: Option<Agent>, folder: Option<&str>| Seen { agent, folder: folder.map(PathBuf::from) };
        let code = |config_dir: Option<&str>, seen: Seen| compare(Agent::Codex, config_dir, &seen).err().map(|e| e.code());
        assert_eq!(code(Some("/lab/"), seen(Some(Agent::Codex), Some("/lab"))), None);
        assert_eq!(code(Some("/lab"), seen(None, Some("/lab"))), None, "the user says what it is");
        assert_eq!(code(None, seen(Some(Agent::Codex), None)), None);
        assert_eq!(code(Some("/lab"), seen(Some(Agent::Codex), Some("/home/me/.codex"))), Some("agent_command_config_dir"));
        assert_eq!(code(Some("/lab"), seen(Some(Agent::Codex), None)), Some("agent_command_config_dir_unreadable"));
        assert_eq!(code(None, seen(Some(Agent::Claude), Some("/lab"))), Some("agent_command_other_agent"));
    }
}
