//! Codex's and TRAE's own queue for a prompt a client sends to a tab that is not on the hosted
//! app-server (`ServerBridge::queue_agent_prompt`, `fugue_feishu::agent_input`):
//! `<cli> queue --thread <id> --message=<text>` hands the message to the session's app-server,
//! and the running terminal UI starts it at once when idle, after the turn when busy, as if it had
//! been typed, without the TUI's key handling (which takes a fast burst and its Enter as a paste,
//! a newline). The same as Fugue Agents' desktop does for a local tab (`DeckPromptDelivery`).
//!
//! The target is found on the server's machine: the TUI process in the tab's foreground job
//! (the group leader, else another member: npm's `codex` runs the native binary as a child), the
//! file it runs (`proc_pidpath`; a TUI run under another file name is found by an absolute
//! `argv[0]`), and the thread from the TUI's open thread lock, else the agent's record
//! (`track_a::conversation_of`). A TUI attached with `--remote` is skipped: it reads another
//! app-server's queue (the hosted one is reached with `app_server.prompt`). `queue` runs with the
//! login-shell environment and PATH the server gives agent commands, and in the TUI's own folder
//! (its process's variables for it and its home, else the folder of its thread lock): another one is
//! another account's. A TUI whose folder cannot be told gets the prompt typed.
//!
//! [`take`] takes a message out again: from the queue that Codex 0.180 stops at an interrupt.

use super::agents::Agent;
use super::claude_setup::{folder_vars, usual_folder_has};
use super::locate::{self, LocateEnv};
use crate::app_server::Provider;
use crate::state::ServerState;
use anyhow::{bail, Result};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, Instant};

/// How long `queue` may take (Fugue Agents' `DeckPromptDelivery.runQueue`).
pub const QUEUE_TIMEOUT: Duration = Duration::from_secs(10);
/// What `queue` prints when it took the message.
const QUEUED: &str = "Queued message";

/// Where `queue` sends a tab's message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueueTarget {
    pub provider: Provider,
    pub executable: PathBuf,
    pub thread_id: String,
    /// The variables that name the TUI's folder, and its `HOME`, as it has them (None: not set
    /// there); empty for a login shell's.
    pub folder: Vec<(&'static str, Option<String>)>,
}

/// The provider a program file or `argv[0]` names: `codex`, `traex`, `traecli`, or npm's native
/// `codex-<target triple>`.
fn provider_named(program: &str) -> Option<Provider> {
    if let Some(p) = Provider::from_program(program) {
        return Some(p);
    }
    let base = program.rsplit(['/', '\\']).next().unwrap_or(program).to_ascii_lowercase();
    if base.starts_with("codex-") {
        Some(Provider::Codex)
    } else if base.starts_with("traex-") || base.starts_with("traecli-") {
        Some(Provider::Traex)
    } else {
        None
    }
}

/// What the TUI process looks like: the file it runs and its arguments.
#[derive(Debug, Clone, Default)]
pub struct ProcessView {
    pub pid: i32,
    pub executable: Option<String>,
    pub argv: Vec<String>,
}

/// The CLI to run `queue` with for the agent among `processes` (the tab's foreground job, leader
/// first), and its provider: the file the process runs when its name says Codex/TRAE, else its
/// `argv[0]` when that is a path naming one. Never a bare name looked up on PATH: that could be
/// another install than the one the tab runs. None when none of them is Codex/TRAE, or the first
/// that is runs on a remote app-server.
pub fn pick_cli(processes: &[ProcessView]) -> Option<(Provider, PathBuf, i32)> {
    for view in processes {
        let by_file = view.executable.as_deref().and_then(provider_named);
        let by_arg = view.argv.first().and_then(|a| provider_named(a));
        let Some(provider) = by_file.or(by_arg) else { continue };
        if view.argv.iter().any(|a| a == "--remote" || a.starts_with("--remote=")) {
            return None;
        }
        let executable = match (by_file, view.executable.as_deref(), view.argv.first()) {
            (Some(_), Some(file), _) => PathBuf::from(file),
            (_, _, Some(arg0)) if std::path::Path::new(arg0).is_absolute() => PathBuf::from(arg0),
            _ => continue,
        };
        return Some((provider, executable, view.pid));
    }
    None
}

/// The terminals' PATH (the login shell's), as agent commands get it.
fn terminal_locate_env() -> LocateEnv {
    let mut env = LocateEnv::current();
    let path = crate::terminal_env::cli_environment()
        .into_iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| v)
        .unwrap_or_else(|| locate::search_path_value(&env));
    env.path = Some(path);
    env
}

/// The target for the block's Codex/TRAE TUI, when it can be named for certain.
pub fn target(state: &ServerState, block_id: &str) -> Option<QueueTarget> {
    let snap = state.get_block(block_id)?.snapshot();
    if snap.exited.is_some() || !matches!(snap.agent.as_deref(), Some("codex" | "traex")) {
        return None;
    }
    // On the hosted app-server: `app_server.prompt` reaches it.
    if state.app_server_if_started().is_some_and(|hub| hub.connection(block_id).is_some()) {
        return None;
    }
    // The foreground job (the agent's own process when the tab was started with it).
    let group = snap.foreground_group;
    if group <= 0 {
        return None;
    }
    let mut pids = vec![group];
    for pid in fugue_pty::process_group_members(group) {
        if !pids.contains(&pid) {
            pids.push(pid);
        }
    }
    let processes: Vec<ProcessView> = pids
        .into_iter()
        .map(|pid| ProcessView { pid, executable: fugue_pty::executable_path(pid), argv: fugue_pty::read_process_argv(pid) })
        .collect();
    let (provider, executable, pid) = pick_cli(&processes)?;
    let hint = fugue_pty::locate_agent_session_from_process(provider.id(), pid, group)
        .filter(|hint| hint.agent == provider.id() && !hint.session_id.is_empty());
    let thread_id = hint
        .as_ref()
        // Not a side chat's (`/btw`): it would take the prompt, and lose it once closed.
        .map(|hint| fugue_feishu::codex_lookup::main_thread(std::path::Path::new(&hint.data_dir), hint.session_id.clone()))
        .or_else(|| {
            fugue_feishu::bridge::sync::track_a::conversation_of(&snap)
                .filter(|(agent, _)| Provider::parse(agent) == Some(provider))
                .map(|(_, id)| id)
        })?;
    let agent = Agent::parse(provider.id())?;
    let vars = folder_vars(agent);
    let own = |name: &'static str| fugue_pty::read_process_env_var(pid, name).map(|value| (name, value));
    let folder = match (vars.iter().copied().chain(["HOME"]).map(own).collect::<Option<Vec<_>>>(), hint) {
        (Some(folder), _) => folder,
        (None, Some(hint)) if !hint.data_dir.is_empty() => vec![(vars[0], Some(hint.data_dir))],
        _ if usual_folder_has(agent, &thread_id) => Vec::new(),
        _ => return None,
    };
    Some(QueueTarget { provider, executable, thread_id, folder })
}

/// `queue`'s arguments: `--message=` keeps a text that starts with a dash from being read as an
/// option (`DeckPromptDelivery.queueArguments`).
pub fn queue_args(target: &QueueTarget, text: &str) -> Vec<String> {
    vec!["queue".into(), "--thread".into(), target.thread_id.clone(), format!("--message={text}")]
}

/// `target`'s CLI, with the login-shell environment, the terminals' PATH and the TUI's own folder.
fn command(target: &QueueTarget) -> Command {
    let mut cmd = Command::new(&target.executable);
    let path = terminal_locate_env().path.unwrap_or_default();
    for (k, v) in crate::terminal_env::login_environment() {
        if k != "PATH" {
            cmd.env(k, v);
        }
    }
    cmd.env("PATH", path);
    for (name, value) in &target.folder {
        match value {
            Some(value) => cmd.env(name, value),
            None => cmd.env_remove(name),
        };
    }
    for key in ["FUGUE_PANE", "FUGUE_BLOCK", "FUGUE_SESSION", crate::app_server::TOKEN_ENV] {
        cmd.env_remove(key);
    }
    if let Some(home) = locate::home_dir() {
        cmd.current_dir(home);
    }
    cmd
}

/// Runs `queue` for `target`; Ok once it says it queued the message, Err with what it printed
/// otherwise, or when it takes longer than `timeout` (it is stopped).
pub fn run(target: &QueueTarget, text: &str, timeout: Duration) -> Result<()> {
    let mut cmd = command(target);
    cmd.args(queue_args(target, text));
    cmd.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
    let mut child = cmd.spawn().map_err(|e| anyhow::anyhow!("could not run {}: {e}", target.executable.display()))?;
    let read = |pipe: Option<Box<dyn Read + Send>>| {
        std::thread::spawn(move || {
            let mut out = String::new();
            if let Some(mut p) = pipe {
                let _ = p.read_to_string(&mut out);
            }
            out
        })
    };
    let out = read(child.stdout.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    let err = read(child.stderr.take().map(|p| Box::new(p) as Box<dyn Read + Send>));
    let started = Instant::now();
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if started.elapsed() >= timeout {
            let _ = child.kill();
            let _ = child.wait();
            bail!("queue timed out");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let output = format!("{}{}", out.join().unwrap_or_default(), err.join().unwrap_or_default());
    if !status.success() || !output.contains(QUEUED) {
        bail!("queue failed: {}", output.trim());
    }
    Ok(())
}

/// `ServerBridge::queue_agent_prompt`: Ok(false) when the block's agent cannot be reached through
/// its queue, Ok(true) once queued.
pub fn queue_prompt(state: &ServerState, block_id: &str, text: &str) -> Result<bool> {
    let Some(target) = target(state, block_id) else { return Ok(false) };
    send_to_queue(state, block_id, &target, text)?;
    Ok(true)
}

fn send_to_queue(state: &ServerState, block_id: &str, target: &QueueTarget, text: &str) -> Result<()> {
    state.note_client_input(block_id)?;
    run(target, text, QUEUE_TIMEOUT)?;
    tracing::info!(block = %block_id, provider = target.provider.id(), "a prompt went to the agent's own queue");
    Ok(())
}

/// `ServerBridge::take_queued_prompt`: from the queue of a Codex TUI that runs its own app-server.
pub fn take_prompt(state: &ServerState, block_id: &str, prompts: &[String]) -> Result<Option<String>> {
    match target(state, block_id).filter(|target| target.provider == Provider::Codex) {
        Some(target) => take(&target, prompts, QUEUE_TIMEOUT),
        None => Ok(None),
    }
}

/// Takes the first message of `target`'s queue that is one of `prompts` (spaces aside) out of it,
/// through a `codex app-server` of its own on the TUI's folder: `queue` only adds, and the queue is
/// a database there that all of them share. None when none is, or the TUI took it meanwhile.
pub fn take(target: &QueueTarget, prompts: &[String], timeout: Duration) -> Result<Option<String>> {
    let mut server = AppServer::start(target, timeout)?;
    let flat = |text: &str| text.split_whitespace().collect::<String>();
    let wanted: Vec<String> = prompts.iter().map(|p| flat(p)).collect();
    let mut cursor = Value::Null;
    loop {
        let page = server.call("thread/queue/list", json!({ "threadId": target.thread_id, "cursor": cursor }))?;
        for item in page["data"].as_array().into_iter().flatten() {
            // Text alone: an image could not be typed again.
            let texts: Option<Vec<&str>> = item["input"].as_array().map(|parts| parts.iter().map(|p| p["text"].as_str()).collect()).unwrap_or(None);
            let (Some(id), Some(text)) = (item["id"].as_str(), texts.map(|t| t.concat())) else { continue };
            if !wanted.contains(&flat(&text)) {
                continue;
            }
            let gone = server.call("thread/queue/delete", json!({ "threadId": target.thread_id, "queuedSubmissionId": id }))?;
            return Ok((gone["deleted"] == true).then_some(text));
        }
        cursor = page["nextCursor"].clone();
        if cursor.is_null() {
            return Ok(None);
        }
    }
}

/// `<cli> app-server` on its standard input and output, one JSON-RPC message a line; ended when
/// dropped.
struct AppServer {
    child: Child,
    stdin: ChildStdin,
    lines: mpsc::Receiver<String>,
    until: Instant,
    last_id: u64,
}

impl AppServer {
    fn start(target: &QueueTarget, timeout: Duration) -> Result<Self> {
        let mut cmd = command(target);
        cmd.arg("app-server").stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        let mut child = cmd.spawn().map_err(|e| anyhow::anyhow!("could not run {}: {e}", target.executable.display()))?;
        let (stdin, stdout) = (child.stdin.take().expect("piped"), child.stdout.take().expect("piped"));
        let (send, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines().map_while(Result::ok) {
                if send.send(line).is_err() {
                    break;
                }
            }
        });
        let mut server = Self { child, stdin, lines, until: Instant::now() + timeout, last_id: 0 };
        let client = json!({ "name": "fugue-server", "version": env!("CARGO_PKG_VERSION") });
        server.call("initialize", json!({ "clientInfo": client, "capabilities": { "experimentalApi": true } }))?;
        server.write(&json!({ "method": "initialized" }))?;
        Ok(server)
    }

    fn write(&mut self, message: &Value) -> Result<()> {
        writeln!(self.stdin, "{message}")?;
        Ok(self.stdin.flush()?)
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        self.last_id += 1;
        let id = self.last_id;
        self.write(&json!({ "id": id, "method": method, "params": params }))?;
        loop {
            let left = self.until.saturating_duration_since(Instant::now());
            let line = self.lines.recv_timeout(left).map_err(|_| anyhow::anyhow!("{method}: no answer"))?;
            let Ok(mut answer) = serde_json::from_str::<Value>(&line) else { continue };
            if answer["id"] != id || answer.get("method").is_some() {
                continue;
            }
            if let Some(error) = answer.get("error") {
                bail!("{method}: {}", error["message"].as_str().unwrap_or("refused"));
            }
            return Ok(answer["result"].take());
        }
    }
}

impl Drop for AppServer {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn view(pid: i32, exe: Option<&str>, argv: &[&str]) -> ProcessView {
        ProcessView { pid, executable: exe.map(String::from), argv: argv.iter().map(|s| s.to_string()).collect() }
    }

    #[test]
    fn the_cli_is_the_file_the_tui_runs_or_its_argv0() {
        // The native binary in the group leader (a standalone install, links resolved).
        let native = [view(7, Some("/opt/codex/0.179/bin/codex"), &["codex", "resume", "--yolo", "t"])];
        assert_eq!(pick_cli(&native), Some((Provider::Codex, PathBuf::from("/opt/codex/0.179/bin/codex"), 7)));
        // npm's node launcher leads; its child is the native binary.
        let npm = [
            view(7, Some("/usr/local/bin/node"), &["node", "/usr/local/bin/codex"]),
            view(8, Some("/usr/local/lib/node_modules/@openai/codex/vendor/codex-aarch64-apple-darwin"), &["codex-aarch64-apple-darwin"]),
        ];
        assert_eq!(pick_cli(&npm).map(|(p, _, pid)| (p, pid)), Some((Provider::Codex, 8)));
        // Run under another file name: an argv[0] path says which CLI; a bare name is not looked
        // up (it could be another install, or a stand-in's name).
        let traex = if cfg!(windows) { "C:/w/bin/traex" } else { "/w/bin/traex" };
        let renamed = [view(7, Some("/bin/sleep"), &[traex, "resume", "t"])];
        assert_eq!(pick_cli(&renamed), Some((Provider::Traex, PathBuf::from(traex), 7)));
        assert_eq!(pick_cli(&[view(7, Some("/bin/sleep"), &["codex"])]), None);
        assert_eq!(pick_cli(&[view(7, Some("/usr/bin/python3"), &["/usr/bin/python3", "-u", "stub.py", "codex"])]), None);
        // On a remote app-server: not this queue.
        let remote = [view(7, Some("/opt/codex/bin/codex"), &["codex", "--remote", "ws://127.0.0.1:4100", "resume", "t"])];
        assert_eq!(pick_cli(&remote), None);
        let remote_eq = [view(7, Some("/opt/codex/bin/codex"), &["codex", "--remote=ws://x"])];
        assert_eq!(pick_cli(&remote_eq), None);
        // Another program (a shell script, opencodex) is no Codex.
        let other = [view(7, Some("/bin/zsh"), &["-zsh"]), view(9, Some("/x/opencodex"), &["opencodex"])];
        assert_eq!(pick_cli(&other), None);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn a_queue_submission_marks_input_even_if_the_cli_cannot_start() {
        let dir = std::env::temp_dir().join(format!("fg-queue-{}", uuid::Uuid::new_v4()));
        let state = ServerState::new(dir.clone(), None);
        let s = state.create_session(None, None, Some(vec!["/bin/cat".into()]), 80, 24).unwrap();
        let id = &s.windows[0].blocks[0].block_id;
        let input = || state.feishu().web_terminal().bridge().block_last_user_input_ms(id);
        assert!(input().is_none());
        let target = QueueTarget { provider: Provider::Traex, executable: dir.join("missing"), thread_id: "one".into(), folder: vec![] };
        assert!(send_to_queue(&state, id, &target, "go").is_err());
        assert!(input().is_some());
        state.shutdown_all();
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_dash_prompt_stays_the_message() {
        let target = QueueTarget { provider: Provider::Codex, executable: "/c".into(), thread_id: "t-1".into(), folder: Vec::new() };
        assert_eq!(queue_args(&target, "--help me"), ["queue", "--thread", "t-1", "--message=--help me"]);
    }

    /// A stand-in `app-server` over a queue of three messages in two pages: `answers` its delete
    /// requests so, and writes them to `asked`.
    #[cfg(unix)]
    fn app_server(dir: &std::path::Path, deleted: &str) -> QueueTarget {
        use std::os::unix::fs::PermissionsExt;
        let script = format!(
            r#"#!/bin/sh
[ "$1" = app-server ] || exit 1
while read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*) echo 'a line that is no JSON'; echo '{{"id":'$id',"result":{{}}}}' ;;
    *'"cursor":"more"'*) echo '{{"id":'$id',"result":{{"data":[{{"id":"q3","input":[{{"type":"text","text":"fix the login page"}}]}}],"nextCursor":null}}}}' ;;
    *thread/queue/list*) echo '{{"method":"note","params":{{}}}}'; echo '{{"id":'$id',"result":{{"data":[{{"id":"q1","input":[{{"type":"text","text":"not Fugue'"'"'s"}}]}},{{"id":"q2","input":[{{"type":"text","text":"with a picture"}},{{"type":"localImage","path":"/a.png"}}]}}],"nextCursor":"more"}}}}' ;;
    *thread/queue/delete*) printf '%s\n' "$line" >> '{asked}'; echo '{{"id":'$id',"result":{{"deleted":{deleted}}}}}' ;;
  esac
done
"#,
            asked = dir.join("asked").display(),
        );
        std::fs::create_dir_all(dir).unwrap();
        let cli = dir.join("codex");
        std::fs::write(&cli, script).unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        QueueTarget { provider: Provider::Codex, executable: cli, thread_id: "t-1".into(), folder: Vec::new() }
    }

    #[cfg(unix)]
    #[test]
    fn a_message_is_taken_out_of_the_queue() {
        let dir = std::env::temp_dir().join(format!("fugue-queue-take-{}", std::process::id()));
        let wait = Duration::from_secs(10);
        let target = app_server(&dir, "true");
        let prompts = |texts: &[&str]| texts.iter().map(|t| t.to_string()).collect::<Vec<_>>();
        assert_eq!(take(&target, &prompts(&["another", "fix  the login\npage"]), wait).unwrap().as_deref(), Some("fix the login page"));
        let asked = std::fs::read_to_string(dir.join("asked")).unwrap();
        assert!(asked.contains(r#""queuedSubmissionId":"q3""#) && asked.contains(r#""threadId":"t-1""#), "{asked}");
        // None of Fugue's, and one whose picture could not be typed again.
        assert_eq!(take(&target, &prompts(&["another", "with a picture"]), wait).unwrap(), None);
        // The TUI took it meanwhile.
        assert_eq!(take(&app_server(&dir, "false"), &prompts(&["fix the login page"]), wait).unwrap(), None);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
