//! What the server learns about a block's activity besides its records and process (server-state
//! design 1.4, 2.3): Claude Code's log (L), the input users type (interrupt, acknowledge), and the
//! hints clients send (a prompt they typed, an app-server thread's state, the restore flag).
//! A child module of `state`, so it works on the block's own metadata and machine.

use super::{apply_process_snapshot, BlockActor, ServerState};
use anyhow::Result;
use chrono::Utc;
use fugue_agents::facts::AppServerReport;
use fugue_agents::input::classify_input;
use fugue_agents::logs::claude::{ClaudeLogTail, ClaudeLogTarget};
use fugue_agents::Signal;
use fugue_protocol::{AgentId, Phase};
use std::path::PathBuf;

/// Record states the user acknowledges by typing or clicking (done, error).
const STATE_DONE: i32 = 2;
const STATE_ERROR: i32 = 4;

/// The home whose `.claude` the log tail reads for a Claude Code without its own
/// `CLAUDE_CONFIG_DIR`: `FUGUE_AGENT_HOME` (tests, diagnosis), else the user's.
fn agent_home() -> Option<PathBuf> {
    std::env::var_os("FUGUE_AGENT_HOME")
        .or_else(|| std::env::var_os("HOME"))
        .or_else(|| std::env::var_os("USERPROFILE"))
        .filter(|h| !h.is_empty())
        .map(PathBuf::from)
}

impl BlockActor {
    /// A launch is about to type the user's own command for `agent` here.
    pub fn note_launched_as(&self, state: &ServerState, agent: AgentId) {
        let pid = self.meta.read().pid;
        // Read now: the shell the command is typed into is in front. The last poll may have seen
        // a step of its startup there, which is none of the command's.
        let info = fugue_pty::inspect_process(self.master_fd, pid);
        let shell = info.foreground_group;
        let (changed, transition) = {
            let mut meta = self.meta.write();
            let changed = apply_process_snapshot(&mut meta, info, cfg!(windows));
            let process = Signal::Process(meta.process_facts());
            (changed, meta.feed_activity(vec![process, Signal::LaunchedAs { agent, shell }]))
        };
        if changed || transition.is_some() {
            self.broadcast_meta(state);
        }
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
        self.command_is_typed();
    }

    /// Feeds hint signals; with `acknowledge`, first drops the done and error records too (as
    /// Fugue's own acknowledge does, so no client brings them back). Publishes what changed.
    /// True when the records or the activity changed.
    fn apply_hints(
        &self,
        state: &ServerState,
        mut signals: Vec<Signal>,
        acknowledge: bool,
    ) -> bool {
        let (records_changed, transition) = {
            let mut meta = self.meta.write();
            // What clients see, Cursor's synthesised record included (`outbound_statuses`).
            let outbound_before = meta.outbound_statuses();
            if acknowledge {
                let before = meta.statuses.len();
                meta.statuses
                    .retain(|_, r| r.state != STATE_DONE && r.state != STATE_ERROR);
                signals.insert(0, Signal::Acknowledge);
                if meta.statuses.len() != before {
                    let records = meta.statuses.clone();
                    signals.push(Signal::Records(records));
                }
            }
            let transition = meta.feed_activity(signals);
            (meta.outbound_statuses() != outbound_before, transition)
        };
        let changed = records_changed || transition.is_some();
        if changed {
            self.broadcast_meta(state);
        }
        if let Some(t) = transition {
            self.publish_activity(state, t);
        }
        changed
    }

    /// Record intent before handing a request to a hosted agent or external queue.
    /// Activity reports may arrive much later, or not at all for a decision.
    pub(crate) fn note_client_input(&self) {
        if !fugue_feishu::agent_input::is_trigger_input(&self.id) {
            self.meta.write().last_user_input_ms = Some(Utc::now().timestamp_millis());
        }
    }

    /// Input a user's client sends (keys, pastes, a prompt a client types for the user): Ctrl+C
    /// interrupts and anything typed acknowledges, then it is written to the PTY. In that order,
    /// so what the input makes the program report (its echo, a new turn) is published after the
    /// hint's change, never before it. A terminal's own replies (and the server's, which use
    /// `write_input`) do neither.
    pub fn write_user_input(&self, state: &ServerState, data: &[u8]) -> Result<()> {
        if !data.is_empty() && !self.is_closed() {
            let facts = classify_input(data);
            if facts.typed {
                self.last_prompt.note_input();
                self.note_client_input();
            }
            let signals = if facts.interrupt {
                vec![Signal::Interrupt]
            } else {
                Vec::new()
            };
            let acknowledge = facts.typed && self.has_attention_to_acknowledge();
            if acknowledge || !signals.is_empty() {
                self.apply_hints(state, signals, acknowledge);
            }
        }
        self.write_input(data)
    }

    /// Whether an acknowledge would change anything (skips the work on most keystrokes).
    fn has_attention_to_acknowledge(&self) -> bool {
        let meta = self.meta.read();
        meta.statuses
            .values()
            .any(|r| r.state == STATE_DONE || r.state == STATE_ERROR)
            || matches!(meta.activity.activity().phase, Phase::Done | Phase::Error)
    }

    /// `block.acknowledge`: the user typed or clicked in this terminal; its done or error is
    /// over (decision D1). False when there was nothing to acknowledge.
    pub fn acknowledge(&self, state: &ServerState) -> bool {
        self.apply_hints(state, Vec::new(), true)
    }

    /// `block.prompt_sent`: a client is about to type a prompt for the user. The block shows
    /// working for up to 10 s until the agent takes it. False when the block has exited.
    pub fn prompt_sent(
        &self,
        state: &ServerState,
        prompt_id: String,
        client: String,
        text_sha256: Option<String>,
    ) -> bool {
        if self.meta.read().exited.is_some() {
            return false;
        }
        self.meta.write().last_user_input_ms = Some(Utc::now().timestamp_millis());
        self.apply_hints(
            state,
            vec![Signal::PromptSent {
                prompt_id,
                client,
                text_sha256,
            }],
            false,
        );
        true
    }

    /// `block.interrupted`: a client interrupted the agent (Deck's app-server interrupt).
    pub fn interrupted(&self, state: &ServerState) -> bool {
        self.meta.write().last_user_input_ms = Some(Utc::now().timestamp_millis());
        self.apply_hints(state, vec![Signal::Interrupt], false)
    }

    /// `block.report_activity`: an app-server thread's state for the tab it is linked to.
    pub fn report_activity(&self, state: &ServerState, report: AppServerReport) -> bool {
        self.apply_hints(state, vec![Signal::AppServer(report)], false)
    }

    /// The block was created by a session restore: its first done may be its last session's.
    pub fn mark_restored(&self) {
        let mut meta = self.meta.write();
        meta.activity.mark_restored();
        meta.restored_at_ms = Some(Utc::now().timestamp_millis());
    }

    /// Reads what Claude Code appended to its log, while the block runs Claude Code, and feeds the
    /// facts and its to-do list when they changed. The tail is dropped when the block runs something else.
    pub(super) fn refresh_agent_log(&self, state: &ServerState) {
        let target = {
            let meta = self.meta.read();
            let claude =
                meta.exited.is_none() && meta.activity.activity().agent == Some(AgentId::Claude);
            match (claude, agent_home()) {
                (true, Some(home)) => Some((home, meta.pid, meta.foreground_group, meta.cwd.clone())),
                _ => None,
            }
        }
        // Each process is looked up in its own config folder (`CLAUDE_CONFIG_DIR`), read without
        // the block's lock.
        .map(|(home, pid, group, cwd)| ClaudeLogTarget { home, pids: fugue_pty::job_pids(pid, group), cwd });
        let (facts, todos) = {
            let mut tail = self.log_tail.lock();
            let Some(target) = target else {
                *tail = None;
                return;
            };
            let tail = tail.get_or_insert_with(ClaudeLogTail::new);
            let facts = tail.poll(
                &target,
                Utc::now().timestamp_millis(),
                &fugue_feishu::dual_track::process_claude_config_dir,
            );
            (facts, self.claude_todo_signal(tail))
        };
        let signals: Vec<Signal> = facts.map(Signal::Log).into_iter().chain(todos).collect();
        if !signals.is_empty() {
            self.apply_hints(state, signals, false);
        }
    }
}
