//! Restarting a block's holder under the server's control, for a fix in the holder itself
//! (`pty_holders.restart.v1`):
//!
//! - **handover** (holder protocol 2 and later): a successor holder on the binary now on disk takes
//!   the master, the program's pid and process group, the ring with its sequence numbers and the
//!   size from the old holder. The old host exits after its last terminal moves. The program
//!   keeps running while the successor holds the master, even if its parent exits. The block
//!   keeps its screen and simply goes on from the output it had taken.
//! - **respawn** (an older holder, or asked for): the terminal ends as closing its tab does and a
//!   new holder starts in the same block (same id, layout, label, Feishu binding) with a fresh
//!   shell in the terminal's current folder; an agent conversation that ran in it is reopened with
//!   the agent's resume command, built by the same `agent_launch` rules the apps' session restore
//!   asks the server for. The scrollback is lost, as in a restore.
//!
//! When to do this unasked is the clients' decision; `server.info.pty_holders.blocks[].outdated`,
//! `server.busy_terminals` and the activity say what each terminal is and does.

use super::holders::{self, Attach};
use super::own_command_run::{session_from_argv, RunsOn};
use super::{BlockActor, ServerState, SERVER_VERSION};
use crate::agent_launch::agents::Agent;
use crate::agent_launch::command::{self, LaunchOptions};
use crate::agent_launch::locate::{self, LocateEnv};
use crate::agent_launch::own_commands::OwnCommand;
use crate::agent_launch::shell::{CommandLine, ShellKind, Word};
use anyhow::{anyhow, bail, Result};
use fugue_pty::holder::{self as pty_holder, protocol::HANDOVER_VERSION};
use serde_json::{json, Value};
use std::path::PathBuf;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tracing::{info, warn};

/// What `block.restart_holder` is to do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RestartMode {
    /// Hand the program over to a successor holder; refused when the holder cannot.
    Handover,
    /// End the terminal and start it again in the same block.
    Respawn,
    /// Handover when the holder can hand over, respawn otherwise. A handover that is tried and
    /// fails is reported, not followed by a respawn (that would end the programs).
    Auto,
}

impl RestartMode {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "handover" => Some(Self::Handover),
            "respawn" => Some(Self::Respawn),
            "auto" => Some(Self::Auto),
            _ => None,
        }
    }
}

/// A conversation to reopen in a respawned terminal.
struct ResumePlan {
    agent: Agent,
    session_id: String,
    line: String,
    /// The line only shows how to reopen the conversation (`claude_setup`).
    manual: bool,
    /// Reopened with the registered command it ran on, once that is checked.
    own: Option<(OwnCommand, LaunchOptions)>,
}

impl ServerState {
    /// `block.restart_holder`: restarts block `block_id`'s holder as `mode` says.
    pub fn restart_holder(self: &Arc<Self>, block_id: &str, mode: RestartMode) -> Result<Value> {
        let _start = self.terminal_start()?;
        let actor = self.get_block(block_id).ok_or_else(|| anyhow!("block not found: {block_id}"))?;
        match mode {
            RestartMode::Handover => self.hand_over_holder(&actor),
            RestartMode::Respawn => self.respawn_block(&actor),
            RestartMode::Auto => match handover_blocker(&actor) {
                None => self.hand_over_holder(&actor),
                Some(_) => self.respawn_block(&actor),
            },
        }
    }

    /// `server.restart_holders`: the same for `blocks` (every block with a holder when None),
    /// with `only_outdated` only those whose holder is outdated. Per block what was done, or why
    /// not.
    pub fn restart_holders(self: &Arc<Self>, blocks: Option<Vec<String>>, mode: RestartMode, only_outdated: bool) -> Value {
        let targets: Vec<Arc<BlockActor>> = match blocks {
            Some(ids) => ids.iter().filter_map(|id| self.get_block(id)).collect(),
            None => self.registry.read().blocks.values().filter(|b| b.is_holder_backed()).cloned().collect(),
        };
        let exe = self.holder_config().map(|c| c.exe);
        let results: Vec<Value> = targets
            .iter()
            .map(|actor| {
                if only_outdated && actor.holder_outdated(exe.as_deref()) != Some(true) {
                    return json!({ "block_id": actor.id, "skipped": "its holder is up to date" });
                }
                // Asked for handovers only (what an updater runs unattended): a holder that cannot
                // hand over is left alone, never respawned.
                if mode == RestartMode::Handover {
                    if let Some(why) = handover_blocker(actor) {
                        return json!({ "block_id": actor.id, "skipped": format!("cannot hand over: {why}") });
                    }
                }
                match self.restart_holder(&actor.id, mode) {
                    Ok(done) => done,
                    Err(err) => json!({ "block_id": actor.id, "error": err.to_string() }),
                }
            })
            .collect();
        json!({ "results": results })
    }

    fn hand_over_holder(self: &Arc<Self>, actor: &Arc<BlockActor>) -> Result<Value> {
        if let Some(why) = handover_blocker(actor) {
            bail!("cannot hand over: {why}");
        }
        let config = self.holder_config().ok_or_else(|| anyhow!("PTY holders are off on this server"))?;
        let (socket, previous) = {
            let h = actor.holder.lock();
            let h = h.as_ref().ok_or_else(|| anyhow!("the block has no holder"))?;
            (h.socket.clone(), h.holder_pid)
        };
        let dir = self.holders_dir();
        actor.handing_over.store(true, Ordering::Release);
        let started = pty_holder::spawn_successor(pty_holder::AdoptOptions {
            exe: &config.exe,
            socket: &socket,
            block_id: &actor.id,
            log: Some(&dir.join("holders.log")),
            server_version: SERVER_VERSION,
            disclaim_responsibility: pty_holder::should_disclaim_responsibility(&config.exe),
        });
        let result = started.map_err(|e| anyhow!("{e}")).and_then(|link| {
            // Go on from the output this block has taken: the successor has the ring and its
            // numbers, so nothing is lost or repeated. The block keeps its own copy of the master.
            let from = actor.vt.lock().output_seq;
            let attach = Attach { link, resume_from: from, catchup_end: 0, replay: false };
            let (_, start) = attach.open()?;
            holders::start(actor, self, start)
        });
        actor.handing_over.store(false, Ordering::Release);
        if let Err(err) = result {
            warn!(block_id = %actor.id, error = %err, "holder handover failed");
            // The old holder carries on when its successor did not take over: talk to it again.
            if holders::process_alive(previous) && !actor.reattach_holder(self, &socket) {
                warn!(block_id = %actor.id, "could not reattach to the old holder after a failed handover");
            }
            bail!("handover failed: {err}");
        }
        let (holder_pid, child_pid) = {
            let h = actor.holder.lock();
            let h = h.as_ref().expect("the successor's side");
            (h.holder_pid, h.child_pid)
        };
        info!(block_id = %actor.id, previous, holder_pid, child_pid, "handed the block's program over to a new holder");
        let done = json!({
            "block_id": actor.id,
            "done": "handover",
            "holder_pid": holder_pid,
            "previous_holder_pid": previous,
            "child_pid": child_pid,
        });
        self.announce_restarted(actor, &done);
        Ok(done)
    }

    fn respawn_block(self: &Arc<Self>, actor: &Arc<BlockActor>) -> Result<Value> {
        let snap = actor.snapshot();
        let argv = actor.meta.read().argv.clone();
        let cwd = PathBuf::from(&snap.cwd);
        let plan = resume_plan(self, &snap, &argv, || actor.runs_on(self), || actor.resume_by_hand());
        let previous_pid = snap.pid;
        // The terminal ends as closing its tab ends it; its subscribers move to the new terminal.
        let subscribers = actor.take_subscribers();
        actor.close();
        actor.wait_holder_gone(Instant::now() + Duration::from_secs(3));
        let config = self.holder_config();
        let exe = config.as_ref().map(|c| c.exe.clone());
        let command = config.and_then(|c| c.respawn_command);
        let next = BlockActor::spawn(
            Arc::clone(self),
            actor.id.clone(),
            snap.window_id.clone(),
            snap.session_id.clone(),
            cwd,
            command,
            snap.label.clone(),
            snap.cols,
            snap.rows,
        )?;
        // Its first done may be the last session's (the same rule as a restored tab).
        next.meta.write().activity.mark_restored();
        self.registry.write().blocks.insert(actor.id.clone(), Arc::clone(&next));
        for (sub_id, stream_id, format, tx) in subscribers {
            let _ = next.subscribe_framed(sub_id, stream_id, format, tx);
        }
        let fallback = Duration::from_secs(5);
        match &plan {
            Some(ResumePlan { own: Some((command, opts)), .. }) => {
                let shell = ShellKind::from_program(&fugue_pty::default_shell_program_name());
                crate::agent_launch::rpc::start_in_terminal(self, Arc::clone(&next), command.clone(), opts.clone(), shell, fallback);
            }
            Some(plan) => crate::agent_launch::rpc::type_at_first_prompt(self, Arc::clone(&next), plan.line.clone(), fallback, None),
            None => {}
        }
        let pid = next.snapshot().pid;
        info!(block_id = %actor.id, previous_pid, pid, resumed = plan.is_some(), "respawned the block's terminal");
        let done = json!({
            "block_id": actor.id,
            "done": "respawn",
            "pid": pid,
            "previous_pid": previous_pid,
            "holder": next.holder_info(exe.as_deref()),
            "resumed": plan.as_ref().map(|p| json!({
                "agent": p.agent.id(),
                "session_id": p.session_id,
                "command_line": p.line,
                "manual": p.manual,
                "command_id": p.own.as_ref().map(|(command, _)| &command.id),
            })),
        });
        next.broadcast_meta(self);
        self.announce_restarted(&next, &done);
        Ok(done)
    }

    /// `block.holder_restarted` to every client: a handover changed nothing they draw; after a
    /// respawn the terminal is a new one (subscribers got a fresh snapshot).
    fn announce_restarted(&self, actor: &BlockActor, done: &Value) {
        let (session_id, window_id) = {
            let m = actor.meta.read();
            (m.session_id.clone(), m.window_id.clone())
        };
        self.emit_event("block.holder_restarted", Some(session_id), Some(window_id), Some(actor.id.clone()), done.clone());
    }
}

/// Why the block's holder cannot hand its program over, when it cannot.
fn handover_blocker(actor: &BlockActor) -> Option<&'static str> {
    if !actor.is_holder_backed() {
        return Some("the server started this terminal itself");
    }
    if actor.meta.read().exited.is_some() {
        return Some("its program has ended");
    }
    match actor.holder.lock().as_ref() {
        None => Some("its holder is not connected"),
        Some(h) if h.version < HANDOVER_VERSION => Some("its holder's protocol is too old to hand over"),
        Some(_) => None,
    }
}

/// The conversation the block's agent runs and the line that reopens it in a shell: the session
/// from the agent's own record (as the Feishu bridge and Fugue Deck read it), else from the
/// agent's arguments (`--resume <id>`, `resume <id>`), and the line from `agent_launch` with the
/// permission bypass the agent ran with. Other launch flags are not carried over (the apps'
/// restore sanitizes them in Swift, `CodingAgent.sanitizeResumeArguments`). A Claude Code, Codex or
/// TRAE a new terminal would start with another account, backend or config folder (`by_hand`,
/// `claude_setup`) is not reopened: the line only shows its session and how to reopen it. One that
/// runs on a registered command (`runs_on`) is reopened with that one, and with no other.
fn resume_plan(
    state: &Arc<ServerState>,
    snap: &fugue_protocol::BlockSnapshot,
    argv: &[String],
    runs_on: impl Fn() -> RunsOn,
    by_hand: impl Fn() -> bool,
) -> Option<ResumePlan> {
    let (agent, session_id) = match fugue_feishu::bridge::sync::track_a::conversation_of(snap) {
        Some((agent, id)) => (Agent::parse(&agent)?, id),
        None => {
            let agent = Agent::parse(snap.agent.as_deref()?)?;
            (agent, session_from_argv(agent, argv)?)
        }
    };
    if !agent.supports_resume() {
        return None;
    }
    let env = LocateEnv::current();
    let opts = LaunchOptions {
        resume_id: Some(session_id.clone()),
        permission_mode: bypass_in_argv(agent, argv).then(|| "bypass".to_string()),
        executable: Some(agent.launch_executable_in(|name| locate::resolve(name, &env).is_some())),
        ..Default::default()
    };
    let shell = ShellKind::from_program(&fugue_pty::default_shell_program_name());
    if let RunsOn::Command(command) = runs_on() {
        let opts = LaunchOptions { agent_command: Some(command.command.clone()), ..opts };
        let line = command::build(agent, &opts).ok()?.line.render(shell);
        return Some(ResumePlan { agent, session_id, line, manual: false, own: Some((command, opts)) });
    }
    // (`by_hand` says yes to an agent of any kind only when a registered command started it.)
    if by_hand() {
        let line = manual_resume_line(agent, &session_id).render(shell);
        return Some(ResumePlan { agent, session_id, line, manual: true, own: None });
    }
    let mut built = command::build(agent, &opts).ok()?;
    let mut line = built.line.render(shell);
    // Codex and TRAE run on the hosted app-server, as `agent.launch` starts them.
    if let Some(provider) = crate::app_server::Provider::parse(agent.id()) {
        if let Some(url) = state.app_server().url_for(provider, None) {
            if crate::app_server::rewrite::attach_line(&mut built.line, &url, Some(&snap.cwd)) {
                line = built.line.render(shell);
            }
        }
    }
    Some(ResumePlan { agent, session_id, line, manual: false, own: None })
}

/// A line that only shows the conversation and how to reopen it.
fn manual_resume_line(agent: Agent, session_id: &str) -> CommandLine {
    let resume = agent.resume_words(session_id);
    CommandLine {
        env: Vec::new(),
        words: vec![
            Word::Lit("echo".into()),
            Word::Quoted(format!(
                "Fugue: this {} conversation was started with its own launcher or settings, so it is not reopened by itself. Reopen it the way you started it, adding {resume}",
                agent.display_name()
            )),
        ],
    }
}

/// Whether the agent runs with its permission prompts off (the flags `permission_mode: bypass`
/// gives it again).
fn bypass_in_argv(agent: Agent, argv: &[String]) -> bool {
    let has = |flag: &str| argv.iter().any(|a| a == flag);
    match agent {
        Agent::Claude | Agent::Agy => has("--dangerously-skip-permissions"),
        Agent::Codex => has("--dangerously-bypass-approvals-and-sandbox") || has("--yolo"),
        Agent::Traex => argv.windows(2).any(|w| w[0] == "--permission-mode" && w[1] == "bypass_permissions"),
        Agent::Cursor => has("--yolo") || has("-f") || has("--force"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn a_session_is_read_from_the_agents_arguments() {
        assert_eq!(session_from_argv(Agent::Claude, &args("claude --model opus --resume abc-1")), Some("abc-1".into()));
        assert_eq!(session_from_argv(Agent::Claude, &args("claude --resume=abc-2")), Some("abc-2".into()));
        assert_eq!(session_from_argv(Agent::Cursor, &args("cursor-agent -r abc-3 --yolo")), Some("abc-3".into()));
        assert_eq!(session_from_argv(Agent::Codex, &args("codex resume --yolo abc-4")), Some("abc-4".into()));
        assert_eq!(session_from_argv(Agent::Claude, &args("claude resume abc")), None);
        assert_eq!(session_from_argv(Agent::Claude, &args("claude --resume")), None);
        assert!(bypass_in_argv(Agent::Claude, &args("claude --dangerously-skip-permissions")));
        assert!(bypass_in_argv(Agent::Traex, &args("traex --permission-mode bypass_permissions")));
        assert!(!bypass_in_argv(Agent::Codex, &args("codex --model x")));
    }

    fn words(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }
    /// The line left for a conversation to reopen by hand only shows it (the rule is
    /// `claude_setup`'s, tested there).
    #[test]
    fn a_conversation_left_to_reopen_by_hand_is_only_shown() {
        let id = "5d1c2b3a-4e5f-4a6b-8c7d-9e0f1a2b3c4d";
        let line = manual_resume_line(Agent::Claude, id).render(ShellKind::Posix);
        assert!(line.starts_with("echo '") && line.contains(id) && !line.contains("claude --resume"), "{line}");
        assert!(manual_resume_line(Agent::Claude, id).render(ShellKind::PowerShell).starts_with("echo "));
        let line = manual_resume_line(Agent::Codex, id).render(ShellKind::Posix);
        assert!(line.starts_with("echo '") && line.contains(&format!("adding resume {id}")) && !line.contains("codex resume"), "{line}");
    }
}
