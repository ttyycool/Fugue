//! Which registered command (`agent_launch/own_commands`) a terminal's agent runs on, and what
//! clients are told of it (`BlockSnapshot::agent_command`, `own_account`).
//!
//! - A launch with one says so itself ([`BlockActor::begin_command_run`]): the terminal keeps its
//!   id from then until the command is over, across a server's handoff, too. One that is over
//!   before an agent came up has failed, and stays so until the next command.
//! - An agent the user started by hand is told by its own process: the kind of agent and the folder
//!   it keeps its account in name exactly one command registered with a folder. The usual folder
//!   names none, as the usual command uses it as well. Nothing is read of what the user types.
//!
//! What a launched agent's process says is looked at as well: with another folder than the
//! registered one it does not run on that command, and nothing reopens it by itself.

use super::{BlockActor, BlockMetadata, ServerState};
use crate::agent_launch::agents::Agent;
use crate::agent_launch::claude_setup::{self, folder_readable, running_folder, same_folder, usual_folder};
use crate::agent_launch::command::LaunchOptions;
use crate::agent_launch::own_commands::OwnCommand;
use chrono::Utc;
use fugue_agents::Signal;
use fugue_feishu::own_command::OwnCommandError;
use fugue_protocol::{AgentCommandDetails, AgentCommandRun};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::sync::Arc;

/// How often an agent whose process does not say enough yet is looked at again.
const LOOK_AGAIN_MS: i64 = 2_000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
enum Stage {
    /// Its terminal is there; the command is not typed yet.
    Waiting,
    Typed,
    Running,
    Failed {
        code: String,
        message: String,
        #[serde(default)]
        details: AgentCommandDetails,
    },
}

/// A launch with a registered command.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct CommandRun {
    id: String,
    name: String,
    #[serde(default)]
    agent: Option<String>,
    /// The conversation it reopens.
    #[serde(default)]
    resume_id: Option<String>,
    #[serde(default)]
    permission_mode: Option<String>,
    stage: Stage,
}

/// What a block knows of the command its agent runs on.
#[derive(Debug, Clone, Default)]
pub(crate) struct OwnRun {
    pub(super) launched: Option<CommandRun>,
    /// The launched agent runs on something else than the command it was launched with.
    disowned: bool,
    /// The command (id, name) an agent started by hand runs on.
    matched: Option<(String, String)>,
    own_account: bool,
    /// The shell has drawn its prompt and runs no command.
    at_prompt: bool,
    /// It has drawn one before.
    prompted: bool,
    /// The next command only says why the launch failed.
    says_why: bool,
}

impl OwnRun {
    pub(super) fn carried(launched: Option<CommandRun>) -> Self {
        Self { launched, ..Self::default() }
    }

    /// Before the activity machine takes `signal`.
    pub(super) fn heard(&mut self, signal: &Signal) {
        match signal {
            Signal::PromptStart => (self.at_prompt, self.prompted) = (true, true),
            Signal::CommandStart => {
                self.at_prompt = false;
                if !std::mem::take(&mut self.says_why) {
                    self.launched.take_if(|run| matches!(run.stage, Stage::Failed { .. }));
                }
            }
            _ => {}
        }
    }

    /// After it: whether an agent is there, and the launch's command still runs.
    pub(super) fn settle(&mut self, agent: bool, command_runs: bool) {
        let Some(run) = &mut self.launched else { return };
        match (&run.stage, agent) {
            (Stage::Typed, true) => run.stage = Stage::Running,
            (Stage::Typed, false) if !command_runs => run.fail(&OwnCommandError::DidNotStart),
            (Stage::Running, false) if !command_runs => self.launched = None,
            // Another one, started by hand since.
            (Stage::Failed { .. }, true) => self.launched = None,
            _ => {}
        }
    }
}

impl CommandRun {
    fn fail(&mut self, error: &OwnCommandError) {
        self.stage = Stage::Failed { code: error.code().into(), message: error.text(), details: error.details() };
    }
}

/// The command an agent runs on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum RunsOn {
    Command(OwnCommand),
    /// Launched with a command that is not registered any more, or that no longer fits it.
    Lost,
    /// None that is registered.
    Other,
}

/// What there is to look at again when it changed.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Looked {
    agent: Option<&'static str>,
    pid: i32,
    launched: Option<String>,
    commands: u64,
}

#[derive(Debug, Default)]
pub(super) struct OwnRunTracker {
    looked: Option<Looked>,
    at_ms: i64,
    settled: bool,
}

impl BlockMetadata {
    pub(super) fn agent_command(&self) -> Option<AgentCommandRun> {
        let said = |id: &str, name: &str, state: &str| AgentCommandRun { id: id.into(), name: name.into(), state: state.into(), ..AgentCommandRun::default() };
        if self.exited.is_some() {
            return None;
        }
        let Some(run) = &self.own_command.launched else {
            let (id, name) = self.canonical_agent().and(self.own_command.matched.as_ref())?;
            return Some(said(id, name, "running"));
        };
        let said = |id: &str, name: &str, state: &str| AgentCommandRun { agent: run.agent.clone(), ..said(id, name, state) };
        Some(match &run.stage {
            Stage::Waiting | Stage::Typed => said(&run.id, &run.name, "starting"),
            Stage::Running if self.own_command.disowned => return None,
            Stage::Running => said(&run.id, &run.name, "running"),
            Stage::Failed { code, message, details } => AgentCommandRun {
                code: Some(code.clone()),
                details: Some(details.clone()),
                message: Some(message.clone()),
                resume_id: run.resume_id.clone(),
                permission_mode: run.permission_mode.clone(),
                ..said(&run.id, &run.name, "failed")
            },
        })
    }

    /// Whether the agent is on another account or provider than `agent.quota` tells of.
    pub(super) fn own_account(&self) -> bool {
        self.canonical_agent().is_some() && (self.own_command.own_account || self.launched_command().is_some())
    }

    /// The launched command while it is under way.
    fn launched_command(&self) -> Option<&CommandRun> {
        self.own_command.launched.as_ref().filter(|run| !matches!(run.stage, Stage::Failed { .. }))
    }
}

impl ServerState {
    /// The terminals with a Claude Code on the login `agent.quota` tells of, by their statusline
    /// folder.
    pub(crate) fn usual_claude_panes(&self) -> HashSet<String> {
        let blocks: Vec<Arc<BlockActor>> = self.registry.read().blocks.values().cloned().collect();
        blocks
            .iter()
            .filter(|block| {
                let meta = block.meta.read();
                meta.canonical_agent() == Some("claude") && !meta.own_account()
            })
            .filter_map(|block| fugue_cli::statusline::normalized_pane_key(&block.id))
            .collect()
    }
}

impl BlockActor {
    /// `command` is about to be started here, to reopen `opts.resume_id` when that is given.
    pub(crate) fn begin_command_run(&self, state: &ServerState, command: &OwnCommand, opts: &LaunchOptions) {
        let run = CommandRun {
            id: command.id.clone(),
            name: command.display_name().into(),
            agent: Some(command.agent.id().into()),
            resume_id: opts.resume_id.clone(),
            permission_mode: opts.permission_mode.clone(),
            stage: Stage::Waiting,
        };
        {
            let own = &mut self.meta.write().own_command;
            *own = OwnRun { launched: Some(run), at_prompt: own.at_prompt, prompted: own.prompted, ..OwnRun::default() };
        }
        self.broadcast_meta(state);
    }

    pub(super) fn command_is_typed(&self) {
        if let Some(run) = self.meta.write().own_command.launched.as_mut().filter(|run| run.stage == Stage::Waiting) {
            run.stage = Stage::Typed;
        }
    }

    /// The command begun here was not started. Nothing else is started for it. `says_why`: a line
    /// typed next tells the user.
    pub(crate) fn fail_command_run(&self, state: &ServerState, error: &OwnCommandError, says_why: bool) {
        let begun = {
            let own = &mut self.meta.write().own_command;
            own.says_why = says_why;
            own.launched.as_mut().map(|run| run.fail(error)).is_some()
        };
        if begun {
            self.broadcast_meta(state);
        }
    }

    /// Whether a command typed here now is the terminal's own shell's.
    pub(crate) fn shell_in_front(&self) -> bool {
        let meta = self.meta.read();
        let shell = fugue_agents::detect::is_shell(&meta.program_name) || meta.program_name.is_empty();
        meta.exited.is_none() && shell && meta.foreground_group == meta.pid
    }

    /// Whether the terminal's own shell takes a command now, or soon: one still starting runs its
    /// profile's programs first.
    pub(crate) fn takes_a_command(&self) -> bool {
        self.shell_in_front() || !self.meta.read().own_command.prompted
    }

    /// Its session's and window's ids.
    pub(crate) fn placement(&self) -> (String, String) {
        let meta = self.meta.read();
        (meta.session_id.clone(), meta.window_id.clone())
    }

    pub(crate) fn at_prompt(&self) -> bool {
        self.meta.read().own_command.at_prompt
    }

    pub(super) fn launched_with_command(&self) -> bool {
        self.meta.read().launched_command().is_some()
    }

    /// The registered command the agent here runs on, by how it was launched, else by its
    /// process, as both are now.
    pub(crate) fn runs_on(&self, state: &ServerState) -> RunsOn {
        let (agent, _, pid, group, foreground) = self.agent_processes();
        let folder = agent.and_then(|agent| running_folder(agent, pid, group, foreground));
        let launched = self.meta.read().launched_command().map(|run| run.id.clone());
        if let Some(id) = launched {
            let Some(command) = state.own_commands().get(&id) else { return RunsOn::Lost };
            let elsewhere = match (command.config_folder().filter(|_| folder_readable(command.agent)), &folder) {
                (Some(registered), Some(found)) => !same_folder(&registered, found),
                _ => false,
            };
            return if elsewhere || agent.is_some_and(|agent| agent != command.agent) { RunsOn::Lost } else { RunsOn::Command(command) };
        }
        let (Some(agent), Some(folder)) = (agent, folder) else { return RunsOn::Other };
        if usual_folder(agent).is_none_or(|usual| same_folder(&usual, &folder)) {
            return RunsOn::Other;
        }
        let mut there = state.own_commands().all().into_iter().filter(|c| c.agent == agent && c.config_folder().is_some_and(|f| same_folder(&f, &folder)));
        match (there.next(), there.next()) {
            (Some(command), None) => RunsOn::Command(command),
            _ => RunsOn::Other,
        }
    }

    /// Looks at what the agent runs on when it, or the list of commands, changed, and tells
    /// clients. Runs on the poll task's blocking thread.
    pub(super) fn refresh_own_command(&self, state: &ServerState) {
        let looked = {
            let meta = self.meta.read();
            Looked {
                agent: meta.canonical_agent(),
                pid: meta.foreground_pid,
                launched: meta.launched_command().map(|run| run.id.clone()),
                commands: state.own_commands().revision(),
            }
        };
        let now = Utc::now().timestamp_millis();
        {
            let mut tracker = self.own_run.lock();
            if tracker.looked.as_ref() == Some(&looked) && (tracker.settled || now - tracker.at_ms < LOOK_AGAIN_MS) {
                return;
            }
            tracker.at_ms = now;
            tracker.looked = Some(looked.clone());
            tracker.settled = looked.agent.is_none();
        }
        let (runs_on, own_setup) = if looked.agent.is_some() { (self.runs_on(state), self.agent_own_setup()) } else { (RunsOn::Other, None) };
        self.own_run.lock().settled |= own_setup.is_some();
        let changed = {
            let mut meta = self.meta.write();
            let before = (meta.agent_command(), meta.own_account());
            let own = &mut meta.own_command;
            own.disowned = runs_on == RunsOn::Lost;
            own.own_account = own_setup == Some(true);
            own.matched = None;
            if let RunsOn::Command(command) = &runs_on {
                match &mut own.launched {
                    Some(run) => run.name = command.display_name().into(),
                    None => own.matched = Some((command.id.clone(), command.display_name().into())),
                }
            }
            before != (meta.agent_command(), meta.own_account())
        };
        if changed {
            self.broadcast_meta(state);
        }
    }
}

impl BlockActor {
    /// Whether this block's Claude Code, Codex, TRAE or Antigravity is left to reopen by hand
    /// (`claude_setup`), from the program in front and its job's processes. One of the last three of
    /// which that cannot be told is, unless its conversation is in the usual folder. False when none
    /// is in front.
    ///
    /// Yes for one launched with a registered command: whoever asks would reopen it with the
    /// usual one.
    pub fn resume_by_hand(&self) -> bool {
        if self.launched_with_command() {
            return true;
        }
        let (agent, argv, pid, group, foreground) = self.agent_processes();
        match agent {
            Some(Agent::Claude) => claude_setup::block_needs_manual_resume(&argv, pid, group, foreground),
            Some(agent @ (Agent::Codex | Agent::Traex | Agent::Agy)) => claude_setup::block_own_setup(agent, &argv, pid, group, foreground).unwrap_or_else(|| {
                let session = fugue_feishu::bridge::sync::track_a::conversation_of(&self.snapshot())
                    .map(|(_, id)| id)
                    .or_else(|| session_from_argv(agent, &argv));
                !session.is_some_and(|id| claude_setup::usual_folder_has(agent, &id))
            }),
            _ => false,
        }
    }

    /// Whether the agent in front was started with an account or config folder a new terminal
    /// would not give it (`claude_setup::block_own_setup`); None while that cannot be told, and
    /// with no agent in front.
    pub fn agent_own_setup(&self) -> Option<bool> {
        if self.launched_with_command() {
            return Some(true);
        }
        let (agent, argv, pid, group, foreground) = self.agent_processes();
        claude_setup::block_own_setup(agent?, &argv, pid, group, foreground)
    }

    pub(super) fn agent_processes(&self) -> (Option<Agent>, Vec<String>, i32, i32, i32) {
        let meta = self.meta.read();
        (meta.canonical_agent().and_then(Agent::parse), meta.argv.clone(), meta.pid, meta.foreground_group, meta.foreground_pid)
    }
}

/// The session an agent was started on, from its arguments: `--resume <id>`, `--resume=<id>`,
/// `-r <id>`, `--session-id <id>`, or `resume <id>` for Codex and TRAE.
pub(super) fn session_from_argv(agent: Agent, argv: &[String]) -> Option<String> {
    let args = argv.get(1..)?;
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if let Some(id) = a.strip_prefix("--resume=").or_else(|| a.strip_prefix("--session-id=")) {
            return Some(id.to_string()).filter(|s| !s.is_empty());
        }
        if matches!(a, "--resume" | "-r" | "--session-id") {
            return args.get(i + 1).filter(|v| !v.starts_with('-')).cloned();
        }
        if a == "resume" && matches!(agent, Agent::Codex | Agent::Traex) {
            return args[i + 1..].iter().find(|v| !v.starts_with('-')).cloned();
        }
        i += 1;
    }
    None
}
