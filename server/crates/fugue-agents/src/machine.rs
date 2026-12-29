//! The per-block activity state machine: signals in, one [`BlockActivity`] out.
//!
//! The rules are those of the server-state design (1.3–1.5). The first matching rule wins:
//!
//! 1. Exited / gone: the server drops working and blocked records on exit and at a prompt start;
//!    an exit with a non-zero code while the agent's own turn was working is an error (D7).
//! 2. Blocked: an app-server approval or question (A, wins a tie with native), a state-3 record,
//!    or a pending AskUserQuestion in Claude Code's log (L, wins over native working).
//! 3. Error: an app-server failure, a state-4 record, rule 1's exit error, or a failed request
//!    the log shows while native is not working.
//! 4. Working: an app-server turn; a working record (`turn`, `compacting`, or `background_only`
//!    when the agent's own turn is over and only work it started runs, D5, refined by the log);
//!    a turn the log saw open for a Claude Code that does not report; else a sent prompt the agent
//!    has not taken, for up to [`PROMPT_HOLD_MS`] (`pending_prompt`).
//! 5. Done: an app-server turn completed; a state-2 record, unless the block was restored and had
//!    not worked for [`RESTORED_DONE_MIN_WORKING_MS`]; a turn the log saw close for a Claude Code
//!    that does not report.
//! 6. Idle.
//!
//! Screen rules (S, step 3) are in `screen_rules`: a Claude session dialog (2c), interstitials and
//! approval prompts (2f), agy's prompt error (3), compacting / API retry / waiting for background
//! agents (4a), busy words for agents without native reports (4f). Cursor's rules (step 4) are in
//! `cursor_rules`: its probe machine blocked (2e), working (4d), done (5), with Ctrl+C, the Stop
//! hook and acknowledge. Claude log (L, step 5) and app-server (A, step 6) rules are in
//! `machine_hints`.
//!
//! Time is passed in (`now_ms`), so the machine is a pure function of its signals; deadlines it
//! needs (the prompt hold) are given by [`ActivityMachine::next_deadline`] and met by
//! [`ActivityMachine::tick`].

use crate::detect::{app_is_agent, detect_agent, is_shell, ProcessFacts};
use crate::facts::{AppServerReport, CursorObservation, LogFacts, ScreenFacts};
use crate::records::{self, NativeFold, ReportId, STATE_DONE, STATE_ERROR};
use crate::todos::{TodoSnapshot, TodoTracker};
use fugue_protocol::{
    AgentId, BlockActivity, BlockedDetail, Confidence, PendingPrompt, Phase, PrevActivity,
    ProgramStatusRecord, Source, WorkingDetail, WorkingSub,
};
use serde_json::{json, Value};
use std::collections::BTreeMap;

mod cursor_rules;
mod screen_rules;
use cursor_rules::CursorTrack;
use screen_rules::ScreenState;
pub use screen_rules::SCREEN_SETTLE_MS;

/// How long a sent prompt keeps a block working while the agent says nothing newer (Deck's
/// `sentPromptStartWait`: Claude Code and Codex report working within 15–140 ms of Enter).
pub const PROMPT_HOLD_MS: i64 = 10_000;

/// A restored block's done counts only after this much continuous work (Fugue's
/// `restoredDoneMinimumWorkingDuration`): a done reported while a restored agent starts up is
/// its last session's, not a newly finished task.
pub const RESTORED_DONE_MIN_WORKING_MS: i64 = 2_000;

/// An app-server report's lease is kept within these bounds (the client refreshes it every 10 s).
pub const APP_SERVER_LEASE_MIN_MS: i64 = 1_000;
pub const APP_SERVER_LEASE_MAX_MS: i64 = 120_000;

/// A shell that says nothing of its commands (no OSC 133;C) is done with the one it was given once
/// it has had the terminal to itself for this long: the command was not found, or is over.
const LAUNCH_IDLE_MS: i64 = 3_000;

/// The command a launch typed is the user's own for `agent` ([`Signal::LaunchedAs`]). Holds until
/// that command is over: what the user starts after it is not the agent.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(default)]
pub struct LaunchedAs {
    agent: AgentId,
    /// The process group of the terminal's own shell, which the command was typed into (0:
    /// unknown). A wrapper script's shell is in another.
    shell: i32,
    /// The program in front has not been read since the command was typed: it is that shell.
    front_unread: bool,
    /// Since when that shell has been in front, with no program of the command.
    idle_since_ms: Option<i64>,
    /// The shell said that it started the command (OSC 133;C): it says when it is over, too.
    began: bool,
    /// A program of it has come to the foreground since.
    ran: bool,
    /// One of them showed a terminal UI: it is the agent, and so is the command from then on.
    named: bool,
}

impl Default for LaunchedAs {
    fn default() -> Self {
        Self { agent: AgentId::Other(String::new()), shell: 0, front_unread: false, idle_since_ms: None, began: false, ran: false, named: false }
    }
}

/// One input to the machine.
#[derive(Debug, Clone)]
pub enum Signal {
    /// H: a launch types the user's own command for this agent (`claude-work`) into the shell in
    /// front, whose process group is `shell`: a program it runs whose name, arguments and reports
    /// say nothing of an agent is this one.
    LaunchedAs { agent: AgentId, shell: i32 },
    /// N: the block's records after the server applied a report (the whole map).
    Records(BTreeMap<String, ProgramStatusRecord>),
    /// P: the foreground process (program, argv, title, group).
    Process(ProcessFacts),
    /// P: OSC 133;A, the shell is back at its prompt.
    PromptStart,
    /// P: OSC 133;C, the shell started a command; not every shell says so.
    CommandStart,
    /// P: OSC 133;D, that command is over.
    CommandEnd,
    /// P: the block's process exited with this code.
    Exit(i32),
    /// H: a client showed the block while the user looked.
    Seen,
    /// H: the user typed or clicked in the terminal: done/error become idle.
    Acknowledge,
    /// H: a client typed a prompt for the user. `text_sha256`: `logs::claude::prompt_sha256` of
    /// its text, so the log can tell this prompt was answered.
    PromptSent {
        prompt_id: String,
        client: String,
        text_sha256: Option<String>,
    },
    /// H: Ctrl+C typed, or a client interrupted the agent.
    Interrupt,
    /// S: what the block's screen shows (`screen::read_screen`).
    Screen(ScreenFacts),
    /// S: Cursor's screen probe (`screen::cursor`), for the Cursor machine.
    Cursor(CursorObservation),
    /// H: an agent's hook (`block.agent_hook`); a Cursor "stop" ends its turn at once.
    AgentHook { event: String },
    /// L: what Claude Code's log says (only for a Claude Code block; ignored otherwise).
    Log(LogFacts),
    /// L: the async question (`request_user_input_async`, `codex_ask`) a Codex/TRAE rollout leaves
    /// unanswered, None once answered (only for a Codex/TRAE block; ignored otherwise).
    AsyncQuestion(Option<crate::codex_ask::Outstanding>),
    /// L: when the current answer began by agy's transcript, whose own state can stay `working`
    /// from one answer to the next (only for an agy block; ignored otherwise).
    AnswerSince(Option<i64>),
    /// A: a Codex/TRAE app-server thread's state for the tab it is linked to, valid for its lease.
    AppServer(AppServerReport),
    /// L: the agent's to-do list as its session's records have it now (`todos`). `session` names
    /// the log it was read from: another session starts a new list and history. `snapshot` None:
    /// the session keeps no list (any more).
    Todos {
        session: String,
        snapshot: Option<TodoSnapshot>,
    },
}

/// A machine's state handed from one server to the next ([`ActivityMachine::carry`]). Fields are
/// only added, with defaults.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct ActivityCarry {
    pub current: BlockActivity,
    #[serde(default)]
    pub records: BTreeMap<String, ProgramStatusRecord>,
    #[serde(default)]
    pub process: ProcessFacts,
    #[serde(default)]
    pub launched_as: Option<LaunchedAs>,
    #[serde(default)]
    pub native_owned: bool,
    #[serde(default)]
    pub acknowledged: Vec<(String, i64)>,
    #[serde(default)]
    pub exited: Option<i32>,
    #[serde(default)]
    pub exit_error: Option<String>,
    #[serde(default)]
    pub prompt_pending: Option<PendingPrompt>,
    #[serde(default)]
    pub prompt_sha256: Option<String>,
    #[serde(default)]
    pub prompt_log_mark: Option<u64>,
    #[serde(default)]
    pub restored: bool,
    #[serde(default)]
    pub restored_working_since: Option<i64>,
    #[serde(default)]
    pub restore_suppressed: Option<(String, i64)>,
    #[serde(default)]
    pub agent_hook: Option<String>,
    #[serde(default)]
    pub log_acked: Vec<(String, u64)>,
    #[serde(default)]
    pub app_server: Option<AppServerReport>,
    #[serde(default)]
    pub app_server_received_ms: i64,
    #[serde(default)]
    pub app_server_since_ms: i64,
    #[serde(default)]
    pub app_server_acked: bool,
    #[serde(default)]
    pub todos: TodoTracker,
    #[serde(default)]
    pub attention_seq: u64,
    #[serde(default)]
    pub seen_seq: u64,
    #[serde(default)]
    pub last_attention: Option<(Phase, Option<(String, i64)>)>,
    #[serde(default)]
    pub in_turn: bool,
    #[serde(default)]
    pub in_own_turn: bool,
    #[serde(default)]
    pub answer_over_ms: i64,
}

/// A change of a block's activity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transition {
    pub prev: PrevActivity,
    pub activity: BlockActivity,
    /// The to-do list changed (not only the phase).
    pub todos_changed: bool,
}

/// What the rules decided, before bookkeeping (since, turn, seen, rev).
struct Resolution {
    phase: Phase,
    source: Source,
    confidence: Confidence,
    working: Option<WorkingDetail>,
    blocked: Option<BlockedDetail>,
    error: Option<String>,
    /// When the deciding signal says the phase began (a record's `updated_at_ms`).
    since_hint: Option<i64>,
    /// The report the phase comes from, telling one attention from the next.
    report: Option<ReportId>,
    rule: &'static str,
}

#[derive(Debug, Clone)]
pub struct ActivityMachine {
    // Inputs.
    records: BTreeMap<String, ProgramStatusRecord>,
    fold: NativeFold,
    process: ProcessFacts,
    launched_as: Option<LaunchedAs>,
    agent: Option<AgentId>,
    /// A record from the foreground agent arrived since the foreground group last changed. Gates
    /// the screen and Cursor rules (later steps): native reports own the block.
    native_owned: bool,
    exited: Option<i32>,
    exit_error: Option<String>,
    prompt_pending: Option<PendingPrompt>,
    /// Done/error reports the user acknowledged; they count as gone until replaced.
    acknowledged: Vec<ReportId>,
    restored: bool,
    restored_working_since: Option<i64>,
    restore_suppressed: Option<ReportId>,
    screen: ScreenState,
    cursor: CursorTrack,
    agent_hook: Option<String>,
    log: Option<LogFacts>,
    /// The Codex/TRAE rollout's unanswered async question.
    async_question: Option<crate::codex_ask::Outstanding>,
    /// The last [`Signal::AnswerSince`].
    log_answer_since: Option<i64>,
    /// The log's prompt count when the held prompt was sent (None: no log read since).
    prompt_log_mark: Option<u64>,
    prompt_sha256: Option<String>,
    /// Log attention the user acknowledged (`"error"`/`"done"`, the log's prompt count then).
    log_acked: Vec<(&'static str, u64)>,
    app_server: Option<AppServerReport>,
    app_server_received_ms: i64,
    /// Since when the report says what it says now (thread, turn, phase).
    app_server_since_ms: i64,
    /// The report's done/error was acknowledged.
    app_server_acked: bool,
    /// The agent's to-do list and its history.
    todos: TodoTracker,
    /// The list changed since the last commit (its turn is stamped there).
    todos_dirty: bool,

    // Output bookkeeping.
    current: BlockActivity,
    /// +1 for every new attention (a new done, question, error).
    attention_seq: u64,
    /// The attention a client last marked seen.
    seen_seq: u64,
    last_attention: Option<(Phase, Option<ReportId>)>,
    in_turn: bool,
    /// As `in_turn`, for `own_turn`.
    in_own_turn: bool,
    /// When the last answer was over (0: none seen).
    answer_over_ms: i64,
    /// The app-server turn the current answer belongs to, once a report named it.
    answer_turn: Option<String>,
    rule: &'static str,
}

impl ActivityMachine {
    /// A new block. `restored`: reopened by a session restore (its first done may be stale).
    pub fn new(now_ms: i64, restored: bool) -> Self {
        Self {
            records: BTreeMap::new(),
            fold: NativeFold::empty(),
            process: ProcessFacts::default(),
            launched_as: None,
            agent: None,
            native_owned: false,
            exited: None,
            exit_error: None,
            prompt_pending: None,
            acknowledged: Vec::new(),
            restored,
            restored_working_since: None,
            restore_suppressed: None,
            screen: ScreenState::default(),
            cursor: CursorTrack::default(),
            agent_hook: None,
            log: None,
            async_question: None,
            log_answer_since: None,
            prompt_log_mark: None,
            prompt_sha256: None,
            log_acked: Vec::new(),
            app_server: None,
            app_server_received_ms: 0,
            app_server_since_ms: 0,
            app_server_acked: false,
            todos: TodoTracker::default(),
            todos_dirty: false,
            current: BlockActivity::idle(now_ms),
            attention_seq: 0,
            seen_seq: 0,
            last_attention: None,
            in_turn: false,
            in_own_turn: false,
            answer_over_ms: 0,
            answer_turn: None,
            rule: "6 idle",
        }
    }

    /// The Codex/TRAE rollout's unanswered async question the machine holds.
    pub fn log_answer_since(&self) -> Option<i64> {
        self.log_answer_since
    }

    pub fn async_question(&self) -> Option<&crate::codex_ask::Outstanding> {
        self.async_question.as_ref()
    }

    pub fn activity(&self) -> &BlockActivity {
        &self.current
    }

    /// The to-do list's tracker (the list and its history of status changes, `block.todos`).
    pub fn todos(&self) -> &TodoTracker {
        &self.todos
    }

    /// The agent left or another program runs: its list is over.
    fn forget_todos(&mut self) {
        if self.todos.clear() {
            self.todos_dirty = true;
        }
        // What the agent's rollout said goes with it.
        self.async_question = None;
        self.log_answer_since = None;
    }

    /// The block was reopened by a session restore after it was created: its first done may be
    /// its last session's (restore suppression).
    pub fn mark_restored(&mut self) {
        self.restored = true;
    }

    /// When [`tick`](Self::tick) must run next for a timer to take effect.
    pub fn next_deadline(&self) -> Option<i64> {
        let hold = self
            .prompt_pending
            .as_ref()
            .map(|p| p.sent_at_ms + PROMPT_HOLD_MS + 1);
        let lease = self
            .app_server
            .as_ref()
            .map(|r| self.app_server_received_ms + lease_ms(r) + 1);
        [hold, lease, self.screen.deadline(), self.cursor.deadline()]
            .into_iter()
            .flatten()
            .min()
    }

    /// Feeds one signal; Some when the block's activity changed.
    pub fn apply(&mut self, signal: Signal, now_ms: i64) -> Option<Transition> {
        match signal {
            Signal::Records(records) => self.take_records(records, now_ms),
            Signal::Process(process) => {
                let group_changed = process.foreground_group > 0
                    && self.process.foreground_group > 0
                    && process.foreground_group != self.process.foreground_group;
                if group_changed {
                    self.native_owned = false;
                    self.screen.clear();
                    self.cursor_left();
                }
                self.settle_launch(now_ms);
                self.process = process;
                if let Some(launched) = &mut self.launched_as {
                    launched.front_unread = false;
                }
                self.settle_launch(now_ms);
                let before = self.agent.clone();
                self.detect();
                if self.agent != Some(AgentId::Claude) {
                    self.forget_log();
                }
                if self.agent != before {
                    // Another program's screen: what was read off it is not this one's.
                    self.screen.clear();
                    self.cursor_left();
                    self.forget_todos();
                }
            }
            Signal::LaunchedAs { agent, shell } => {
                self.launched_as = Some(LaunchedAs { agent, shell, front_unread: true, idle_since_ms: Some(now_ms), ..Default::default() });
            }
            Signal::CommandStart => {
                if let Some(launched) = &mut self.launched_as {
                    launched.began = true;
                }
            }
            Signal::CommandEnd => {
                self.launched_as.take_if(|l| l.began);
            }
            Signal::PromptStart => {
                // Before the command has begun it is the prompt it was typed at, drawn again.
                self.launched_as.take_if(|l| l.began || l.ran);
                // The agent left the foreground: what it started is over. The server drops its
                // working and blocked records itself (a Records signal follows).
                self.prompt_pending = None;
                self.forget_log();
                self.screen.clear();
                self.cursor_left();
                self.forget_todos();
            }
            Signal::Exit(code) => {
                self.exited = Some(code);
                self.prompt_pending = None;
                self.forget_log();
                self.screen.clear();
                self.cursor_left();
                self.forget_todos();
                let own_turn_working = self.current.phase == Phase::Working
                    && self.current.working.as_ref().is_some_and(|w| {
                        matches!(
                            w.sub,
                            WorkingSub::Turn | WorkingSub::Compacting | WorkingSub::ApiRetry
                        )
                    });
                if code != 0 && own_turn_working {
                    self.exit_error = Some(format!("exited {code}"));
                }
            }
            Signal::Seen => {
                if self.current.phase.is_attention() {
                    self.seen_seq = self.attention_seq;
                }
            }
            Signal::Acknowledge => {
                for r in self.records.values() {
                    if matches!(r.state, STATE_DONE | STATE_ERROR) {
                        let id = ReportId {
                            id: r.id.clone(),
                            since_ms: r.updated_at_ms,
                        };
                        if !self.acknowledged.contains(&id) {
                            self.acknowledged.push(id);
                        }
                    }
                }
                self.exit_error = None;
                self.restored = false;
                self.cursor_acknowledged();
                self.acknowledge_hints();
                self.refold();
            }
            Signal::PromptSent {
                prompt_id,
                client,
                text_sha256,
            } => {
                self.restored = false;
                self.prompt_pending = Some(PendingPrompt {
                    prompt_id,
                    sent_at_ms: now_ms,
                    client,
                });
                self.prompt_log_mark = self.log.as_ref().map(|l| l.prompts);
                self.prompt_sha256 = text_sha256.map(|h| h.to_ascii_lowercase());
            }
            Signal::Interrupt => {
                self.prompt_pending = None;
                self.cursor_interrupted(now_ms);
            }
            Signal::Screen(facts) => self.screen.take(facts, now_ms),
            Signal::Cursor(observation) => self.take_cursor(observation, now_ms),
            Signal::AgentHook { event } => {
                self.cursor_hook(&event, now_ms);
                self.agent_hook = Some(event);
            }
            Signal::Log(facts) => self.take_log(facts),
            Signal::AsyncQuestion(question) => {
                let codex = matches!(self.agent, Some(AgentId::Codex | AgentId::Traex));
                self.async_question = question.filter(|_| codex && self.exited.is_none());
            }
            Signal::AppServer(report) => self.take_app_server(report, now_ms),
            Signal::AnswerSince(since) => {
                let agy = matches!(self.agent, Some(AgentId::Agy));
                self.log_answer_since = since.filter(|_| agy && self.exited.is_none());
            }
            Signal::Todos { session, snapshot } => {
                if self.exited.is_none()
                    && self
                        .todos
                        .update(&session, snapshot.as_ref(), now_ms, self.current.turn)
                {
                    self.todos_dirty = true;
                }
            }
        }
        self.expire(now_ms);
        self.commit(now_ms)
    }

    /// Runs timers due by `now_ms` (the prompt hold).
    pub fn tick(&mut self, now_ms: i64) -> Option<Transition> {
        self.expire(now_ms);
        self.commit(now_ms)
    }

    fn expire(&mut self, now_ms: i64) {
        self.settle_launch(now_ms);
        self.screen.expire(now_ms);
        self.cursor_tick(now_ms);
        if self
            .prompt_pending
            .as_ref()
            .is_some_and(|p| now_ms - p.sent_at_ms > PROMPT_HOLD_MS)
        {
            self.prompt_pending = None;
        }
        self.expire_app_server(now_ms);
    }

    fn take_records(&mut self, records: BTreeMap<String, ProgramStatusRecord>, now_ms: i64) {
        // Reports that arrived with this update (new or changed records).
        let arrived: Vec<String> = records
            .values()
            .filter(|r| match self.records.get(&r.id) {
                Some(old) => {
                    old.state != r.state
                        || old.updated_at_ms != r.updated_at_ms
                        || old.message != r.message
                }
                None => true,
            })
            .map(|r| r.id.clone())
            .collect();
        self.records = records;
        // Acknowledged reports stay ignored only while they are still there.
        let present: Vec<ReportId> = self
            .records
            .values()
            .map(|r| ReportId {
                id: r.id.clone(),
                since_ms: r.updated_at_ms,
            })
            .collect();
        self.acknowledged.retain(|a| present.contains(a));
        self.refold();
        self.detect();
        if let Some(agent) = &self.agent {
            let apps = records::effective_apps(&self.records);
            if arrived
                .iter()
                .any(|id| apps.get(id).is_some_and(|app| app_is_agent(app, agent)))
            {
                if !self.native_owned && *agent == AgentId::Cursor {
                    // Cursor reports natively after all: its own records take over.
                    self.cursor_native_took_over();
                }
                self.native_owned = true;
            }
        }

        // The agent took the prompt (or asks something about it).
        let took_prompt = match self.fold.phase {
            Phase::Blocked => true,
            Phase::Working => self.fold.working_sub != Some(WorkingSub::BackgroundOnly),
            _ => false,
        };
        if took_prompt {
            self.prompt_pending = None;
        }

        if self.restored {
            match self.fold.phase {
                Phase::Working => {
                    self.restored_working_since.get_or_insert(now_ms);
                }
                Phase::Done => {
                    if let Some(report) = self.fold.decided_by.clone() {
                        if self.restore_suppressed.as_ref() != Some(&report) {
                            let sustained = self.restored_working_since.is_some_and(|since| {
                                now_ms - since >= RESTORED_DONE_MIN_WORKING_MS
                            });
                            if sustained {
                                self.restored = false;
                            } else {
                                self.restore_suppressed = Some(report);
                            }
                        }
                    }
                    self.restored_working_since = None;
                }
                _ => self.restored_working_since = None,
            }
        }
    }

    fn refold(&mut self) {
        self.fold = records::fold(&self.records, &self.acknowledged);
        if let Some(open) = self.claude_log().and_then(|l| l.turn_open) {
            records::refine_own_turn(&mut self.fold, !open);
        }
    }

    /// Whether a launch's command ([`Signal::LaunchedAs`]) is not over yet.
    pub fn launched(&self) -> bool {
        self.launched_as.is_some()
    }

    /// Whether a shell is in front, and whether it is the terminal's own one, which `launched`
    /// was typed into.
    fn shell_in_front(&self, launched: &LaunchedAs) -> (bool, bool) {
        if launched.front_unread {
            return (true, true);
        }
        let shell = self.process.program_name.is_empty() || is_shell(&self.process.program_name);
        (shell, shell && (launched.shell <= 0 || self.process.foreground_group == launched.shell))
    }

    /// Forgets the launch's command once it is over, going by what is in front. A shell that says
    /// when its commands begin says when they end: a function may be busy in the shell itself.
    fn settle_launch(&mut self, now_ms: i64) {
        let Some(mut launched) = self.launched_as.take() else { return };
        if self.shell_in_front(&launched).1 {
            let since = *launched.idle_since_ms.get_or_insert(now_ms);
            if !launched.began && (launched.named || now_ms - since >= LAUNCH_IDLE_MS) {
                return;
            }
        } else {
            launched.idle_since_ms = None;
            launched.ran = true;
        }
        self.launched_as = Some(launched);
    }

    fn detect(&mut self) {
        let mut next = detect_agent(&self.process, &self.fold.apps);
        if let Some(mut launched) = self.launched_as.take() {
            let (shell, own_shell) = self.shell_in_front(&launched);
            launched.named |= !shell && self.process.entered_tui != Some(false);
            // The command goes on being the agent between its programs (a wrapper's `sh`).
            if launched.named && !own_shell && matches!(next, None | Some(AgentId::Other(_))) {
                next = Some(launched.agent.clone());
            }
            self.launched_as = Some(launched);
        }
        if next != self.agent {
            self.agent = next;
        }
    }

    fn resolve(&self) -> Resolution {
        let f = &self.fold;
        let native = |phase: Phase, rule: &'static str| Resolution {
            phase,
            source: Source::Native,
            confidence: Confidence::Native,
            working: None,
            blocked: None,
            error: None,
            since_hint: f.decided_by.as_ref().map(|r| r.since_ms),
            report: f.decided_by.clone(),
            rule,
        };

        // Rule 2: blocked. 2b first: an app-server approval wins a tie with native.
        if let Some(r) = self.app_server_says(Phase::Blocked) {
            return r;
        }
        if f.phase == Phase::Blocked {
            let mut r = native(Phase::Blocked, "2a native blocked");
            r.blocked = Some(BlockedDetail {
                kind: f.blocked_kind.unwrap_or(fugue_protocol::BlockedKind::Other),
                detail: None,
                // Codex and TRAE report the wait and not what for: the screen says it.
                message: if f.message.is_empty() { self.screen_asks().unwrap_or_default() } else { f.message.clone() },
            });
            return r;
        }
        // 2c a Claude session dialog; wins over native working.
        if let Some(r) = self.session_dialog_rule() {
            return r;
        }
        // 2d a pending AskUserQuestion in the log; wins over native working.
        if let Some(r) = self.log_question() {
            return r;
        }
        if let Some(r) = self.cursor_blocked_rule() {
            return r;
        }
        if let Some(r) = self.screen_prompt_rule(f) {
            return r;
        }

        // Rule 3: error.
        if let Some(r) = self.app_server_says(Phase::Error) {
            return r;
        }
        if f.phase == Phase::Error {
            let mut r = native(Phase::Error, "3 native error");
            r.error = (!f.message.is_empty()).then(|| f.message.clone());
            return r;
        }
        if let Some(message) = &self.exit_error {
            return Resolution {
                phase: Phase::Error,
                source: Source::Process,
                confidence: Confidence::Derived,
                working: None,
                blocked: None,
                error: Some(message.clone()),
                since_hint: None,
                report: None,
                rule: "3 exited mid-turn",
            };
        }
        if let Some(r) = self.log_error() {
            return r;
        }
        if let Some(r) = self.screen_error_rule(f) {
            return r;
        }

        // Rule 4: working. 4c first: an app-server turn wins a tie with native.
        if let Some(r) = self.app_server_says(Phase::Working) {
            return r;
        }
        if f.phase == Phase::Working {
            let (sub, retry) = self.screen_refined_sub(f.working_sub.unwrap_or(WorkingSub::Turn));
            // Work left in the background does not keep an async question (5a) from the user.
            let background_gives_way = self.prompt_pending.is_some() || self.async_question_rule().is_some();
            if sub != WorkingSub::BackgroundOnly || !background_gives_way {
                let mut r = native(
                    Phase::Working,
                    if sub == WorkingSub::BackgroundOnly {
                        "4b background only"
                    } else {
                        "4a native working"
                    },
                );
                r.working = Some(WorkingDetail {
                    sub,
                    retry,
                    message: f.message.clone(),
                });
                return r;
            }
        }
        if let Some(r) = self.cursor_working_rule() {
            return r;
        }
        if let Some(r) = self.log_turn(Phase::Working) {
            return r;
        }
        if let Some(pending) = &self.prompt_pending {
            // Only idle, done and background-only work give way to a prompt not yet taken.
            if matches!(f.phase, Phase::Idle | Phase::Done | Phase::Working) {
                return Resolution {
                    phase: Phase::Working,
                    source: Source::Hint,
                    confidence: Confidence::Derived,
                    working: Some(WorkingDetail {
                        sub: WorkingSub::PendingPrompt,
                        retry: None,
                        message: String::new(),
                    }),
                    blocked: None,
                    error: None,
                    since_hint: Some(pending.sent_at_ms),
                    report: None,
                    rule: "4e prompt pending",
                };
            }
        }
        if let Some(r) = self.generic_busy_rule(f) {
            return r;
        }

        // 5a a Codex/TRAE async question nobody answered, once the agent no longer works: the user
        // is what it waits for. It wins over done, not over working: the question holds nothing up.
        if let Some(r) = self.async_question_rule() {
            return r;
        }

        // Rule 5: done.
        if let Some(r) = self.app_server_says(Phase::Done) {
            return r;
        }
        if f.phase == Phase::Done {
            if self.restored
                && self.restore_suppressed.is_some()
                && self.restore_suppressed == f.decided_by
            {
                return Resolution {
                    phase: Phase::Idle,
                    source: Source::Hint,
                    confidence: Confidence::Derived,
                    working: None,
                    blocked: None,
                    error: None,
                    since_hint: None,
                    report: None,
                    rule: "5 restored done suppressed",
                };
            }
            return native(Phase::Done, "5 native done");
        }
        if let Some(r) = self.cursor_done_rule() {
            return r;
        }
        if let Some(r) = self.log_turn(Phase::Done) {
            return r;
        }

        // Rule 6: idle.
        Resolution {
            phase: Phase::Idle,
            source: if self.records.is_empty() {
                Source::Process
            } else {
                Source::Native
            },
            confidence: if self.records.is_empty() {
                Confidence::Derived
            } else {
                Confidence::Native
            },
            working: None,
            blocked: None,
            error: None,
            since_hint: None,
            report: None,
            rule: "6 idle",
        }
    }

    fn commit(&mut self, now_ms: i64) -> Option<Transition> {
        let res = self.resolve();
        self.rule = res.rule;
        let prev = self.current.clone();
        let mut next = prev.clone();

        let phase_changed = res.phase != prev.phase;
        let attention = res
            .phase
            .is_attention()
            .then(|| (res.phase, res.report.clone()));
        let new_attention = attention.is_some() && attention != self.last_attention;
        if new_attention {
            self.attention_seq += 1;
            self.last_attention = attention;
        }

        let was_in_turn = self.in_turn;
        // A turn starts when the agent goes to work or asks something, from idle, done or error.
        // A held prompt is not a turn: the agent has not taken it.
        if matches!(res.phase, Phase::Working | Phase::Blocked)
            && res.source != Source::Hint
            && !self.in_turn
        {
            next.turn += 1;
            self.in_turn = true;
        }
        if matches!(res.phase, Phase::Done | Phase::Error) && new_attention && !self.in_turn {
            // Its working report was not seen (several reports in one read): still a new turn.
            next.turn += 1;
        }
        if matches!(res.phase, Phase::Idle | Phase::Done | Phase::Error) {
            self.in_turn = false;
        }

        if phase_changed || new_attention {
            next.since_ms = res.since_hint.map(|h| h.min(now_ms)).unwrap_or(now_ms);
        }
        next.answering_since_ms = self.answering_since(&res, prev.answering_since_ms, now_ms);
        next.phase = res.phase;
        next.agent = self.agent.clone();
        next.working = res.working;
        next.blocked = res.blocked;
        next.error = res.error;
        next.background = self.screen_refined_background();
        if next.left_running() || !self.in_turn {
            // Here, too, its working report may not have been seen, also after what it asked.
            let unseen = matches!(res.phase, Phase::Done | Phase::Error) && new_attention && (!was_in_turn || prev.phase == Phase::Blocked);
            next.own_turn += (unseen && !self.in_own_turn) as u64;
            self.in_own_turn = false;
        } else if res.phase == Phase::Working && res.source != Source::Hint && !self.in_own_turn {
            next.own_turn += 1;
            self.in_own_turn = true;
        }
        next.prompt_pending = self.prompt_pending.clone();
        next.seen = !res.phase.is_attention() || self.seen_seq == self.attention_seq;
        next.group = res.phase.group();
        next.source = res.source;
        next.confidence = res.confidence;
        if std::mem::take(&mut self.todos_dirty) {
            // The list changed with this commit: it belongs to the turn the block is in now.
            self.todos.set_turn(next.turn);
            next.todos = self.todos.list().cloned();
        }

        if next == prev {
            return None;
        }
        next.rev = prev.rev + 1;
        self.current = next.clone();
        Some(Transition {
            prev: prev.prev(),
            todos_changed: next.todos != prev.todos,
            activity: next,
        })
    }

    /// When the answer the agent works on began ([`BlockActivity::answering_since_ms`]). Only the
    /// end of the answer ends it: the phase leaves working and blocked, only background work is
    /// left, the app-server goes on with another turn, or agy's transcript with another answer.
    fn answering_since(&mut self, res: &Resolution, held: Option<i64>, now_ms: i64) -> Option<i64> {
        let answering = match res.phase {
            Phase::Blocked => true,
            Phase::Working => res.working.as_ref().is_none_or(|w| w.sub != WorkingSub::BackgroundOnly),
            Phase::Idle | Phase::Done | Phase::Error => false,
        };
        if !answering {
            if held.is_some() {
                self.answer_over_ms = now_ms;
            }
            self.answer_turn = None;
            return None;
        }
        let turn = self
            .app_server
            .as_ref()
            .filter(|_| res.source == Source::AppServer)
            .and_then(|r| r.turn_id.clone());
        let next_turn = turn.is_some() && self.answer_turn.is_some() && turn != self.answer_turn;
        if turn.is_some() {
            self.answer_turn = turn;
        }
        // agy's transcript began another answer while its state stayed `working`.
        let by_log = self.log_answer_since.map(|t| t.min(now_ms));
        if let Some(held) = held.filter(|_| !next_turn) {
            return Some(by_log.map_or(held, |t| t.max(held)));
        }
        // A record keeps its time while its state stays: one from before the last answer was over
        // (Claude Code back at work after its subagents) does not say when this one began.
        let hint = res.since_hint.max(by_log);
        Some(hint.filter(|h| *h > self.answer_over_ms).map_or(now_ms, |h| h.min(now_ms)))
    }

    /// What a server that hands its terminals to the next one keeps of this machine
    /// (`server.restart {keep_terminals}`): the activity as published, the reports and their
    /// acknowledgements, attention bookkeeping, the held prompt, the app-server report and the
    /// to-do list with its history.
    pub fn carry(&self) -> ActivityCarry {
        ActivityCarry {
            current: self.current.clone(),
            records: self.records.clone(),
            process: self.process.clone(),
            launched_as: self.launched_as.clone(),
            native_owned: self.native_owned,
            acknowledged: self.acknowledged.iter().map(|r| (r.id.clone(), r.since_ms)).collect(),
            exited: self.exited,
            exit_error: self.exit_error.clone(),
            prompt_pending: self.prompt_pending.clone(),
            prompt_sha256: self.prompt_sha256.clone(),
            prompt_log_mark: self.prompt_log_mark,
            restored: self.restored,
            restored_working_since: self.restored_working_since,
            restore_suppressed: self.restore_suppressed.as_ref().map(|r| (r.id.clone(), r.since_ms)),
            agent_hook: self.agent_hook.clone(),
            log_acked: self.log_acked.iter().map(|(what, n)| (what.to_string(), *n)).collect(),
            app_server: self.app_server.clone(),
            app_server_received_ms: self.app_server_received_ms,
            app_server_since_ms: self.app_server_since_ms,
            app_server_acked: self.app_server_acked,
            todos: self.todos.clone(),
            attention_seq: self.attention_seq,
            seen_seq: self.seen_seq,
            last_attention: self
                .last_attention
                .as_ref()
                .map(|(phase, report)| (*phase, report.as_ref().map(|r| (r.id.clone(), r.since_ms)))),
            in_turn: self.in_turn,
            in_own_turn: self.in_own_turn,
            answer_over_ms: self.answer_over_ms,
        }
    }

    /// The machine a [`carry`](Self::carry) was made from, in the next server. What is read live
    /// (the screen, Cursor's probe, Claude Code's log) starts empty and comes again with the next
    /// reads; until a signal changes it, the activity stays what it was (same `rev`, `turn`,
    /// `seen`), so clients see no change and no attention twice.
    pub fn resume(carry: ActivityCarry) -> Self {
        let report = |(id, since_ms): (String, i64)| ReportId { id, since_ms };
        let mut machine = Self::new(carry.current.since_ms, carry.restored);
        machine.records = carry.records;
        machine.process = carry.process;
        machine.launched_as = carry.launched_as;
        machine.native_owned = carry.native_owned;
        machine.acknowledged = carry.acknowledged.into_iter().map(report).collect();
        machine.exited = carry.exited;
        machine.exit_error = carry.exit_error;
        machine.prompt_pending = carry.prompt_pending;
        machine.prompt_sha256 = carry.prompt_sha256;
        machine.prompt_log_mark = carry.prompt_log_mark;
        machine.restored_working_since = carry.restored_working_since;
        machine.restore_suppressed = carry.restore_suppressed.map(report);
        machine.agent_hook = carry.agent_hook;
        machine.log_acked = carry
            .log_acked
            .into_iter()
            .filter_map(|(what, n)| match what.as_str() {
                "error" => Some(("error", n)),
                "done" => Some(("done", n)),
                _ => None,
            })
            .collect();
        machine.app_server = carry.app_server;
        machine.app_server_received_ms = carry.app_server_received_ms;
        machine.app_server_since_ms = carry.app_server_since_ms;
        machine.app_server_acked = carry.app_server_acked;
        machine.todos = carry.todos;
        machine.attention_seq = carry.attention_seq;
        machine.seen_seq = carry.seen_seq;
        machine.last_attention = carry.last_attention.map(|(phase, r)| (phase, r.map(report)));
        machine.in_turn = carry.in_turn;
        machine.in_own_turn = carry.in_own_turn;
        machine.answer_over_ms = carry.answer_over_ms;
        machine.refold();
        machine.detect();
        machine.current = carry.current;
        // From a server older than the field: the phase's start is the nearest it knows.
        if machine.current.answering_since_ms.is_none()
            && (machine.current.phase == Phase::Blocked
                || machine.current.phase == Phase::Working
                    && machine.current.working.as_ref().is_none_or(|w| w.sub != WorkingSub::BackgroundOnly))
        {
            machine.current.answering_since_ms = Some(machine.current.since_ms);
        }
        machine.rule = "restored from a handoff";
        machine
    }

    /// The machine's inputs and the rule that decided, for `block.activity {debug: true}`.
    pub fn debug(&self) -> Value {
        json!({
            "rule": self.rule,
            "agent": self.agent,
            "native_owned": self.native_owned,
            "process": {
                "program_name": self.process.program_name,
                "argv": self.process.argv,
                "title": self.process.title,
                "foreground_group": self.process.foreground_group,
                "entered_tui": self.process.entered_tui,
            },
            "native": {
                "records": self.records.len(),
                "phase": self.fold.phase,
                "decided_by": self.fold.decided_by.as_ref().map(|r| json!({"id": r.id, "since_ms": r.since_ms})),
                "working_sub": self.fold.working_sub,
                "apps": self.fold.apps,
            },
            "exited": self.exited,
            "exit_error": self.exit_error,
            "prompt_pending": self.prompt_pending,
            "hints": self.hints_debug(),
            "acknowledged": self.acknowledged.iter().map(|r| json!({"id": r.id, "since_ms": r.since_ms})).collect::<Vec<_>>(),
            "restored": self.restored,
            "attention_seq": self.attention_seq,
            "seen_seq": self.seen_seq,
            "in_turn": self.in_turn,
            "next_deadline_ms": self.next_deadline(),
            "screen": {
                "reading": self.screen.raw(),
                "applied": self.screen.facts(),
            },
            "cursor": self.cursor.debug(),
            "agent_hook": self.agent_hook,
            "todos": {
                "session": self.todos.session(),
                "items": self.todos.list().map(|l| l.items.len()),
                "history": self.todos.history().len(),
            },
        })
    }
}

// Log (step 5) and app-server/hint (step 6) rules live beside the machine, with its fields.
#[path = "machine_hints.rs"]
mod hints;
use hints::lease_ms;

#[cfg(test)]
mod carry_tests {
    use super::*;

    fn record(id: &str, state: i32, at: i64) -> ProgramStatusRecord {
        serde_json::from_value(json!({
            "id": id, "state": state, "kind": 0, "progress": -1, "app": "claude-code",
            "message": "", "title": "", "updated_at_ms": at,
        }))
        .unwrap()
    }

    /// A done the user has not seen yet survives a handoff as the same, unseen attention: the next
    /// server neither loses it nor raises it again.
    #[test]
    fn a_carried_machine_keeps_its_activity_and_attention() {
        let mut m = ActivityMachine::new(1_000, false);
        let process = ProcessFacts {
            program_name: "claude".into(),
            foreground_group: 42,
            entered_tui: Some(true),
            ..Default::default()
        };
        m.apply(Signal::Process(process.clone()), 1_000);
        m.apply(Signal::Records(BTreeMap::from([("".into(), record("", 1, 1_100))])), 1_100);
        m.apply(Signal::Records(BTreeMap::from([("".into(), record("", STATE_DONE, 1_200))])), 1_200);
        let before = m.activity().clone();
        assert_eq!(before.phase, Phase::Done);
        assert!(!before.seen);

        let carried: ActivityCarry = serde_json::from_value(serde_json::to_value(m.carry()).unwrap()).unwrap();
        let mut next = ActivityMachine::resume(carried);
        assert_eq!(next.activity(), &before, "published as it was");
        // The same facts and records again (what the next server feeds first): no change.
        assert_eq!(next.apply(Signal::Process(process), 2_000), None);
        assert_eq!(
            next.apply(Signal::Records(BTreeMap::from([("".into(), record("", STATE_DONE, 1_200))])), 2_000),
            None
        );
        // Seeing it works as before.
        let seen = next.apply(Signal::Seen, 2_100).expect("seen");
        assert!(seen.activity.seen);
        assert_eq!(seen.activity.turn, before.turn);
    }

    /// The question holds nothing up: a Codex that goes on with its turn is working, whether its
    /// own report or the screen says so. The turn over, it waits on the user, not done; also
    /// while work of its goes on in the background.
    #[test]
    fn a_codex_async_question_waits_only_once_the_turn_is_over() {
        use crate::codex_ask::{Outstanding, Question};
        let question = Outstanding { call_id: "call_q".into(), questions: vec![Question { title: "Rebase or merge?".into(), options: vec![] }] };
        let codex = ProcessFacts { program_name: "codex".into(), foreground_group: 7, entered_tui: Some(true), ..Default::default() };
        let mut m = ActivityMachine::new(1_000, false);
        m.apply(Signal::Process(codex), 1_000);
        let says = |state, at| {
            let mut r = record("", state, at);
            r.app = "codex".into();
            Signal::Records(BTreeMap::from([("".into(), r)]))
        };
        m.apply(says(records::STATE_WORKING, 1_100), 1_100);
        m.apply(Signal::AsyncQuestion(Some(question.clone())), 1_200);
        assert_eq!(m.activity().phase, Phase::Working, "it works on");
        assert!(m.activity().blocked.is_none());
        m.apply(says(STATE_DONE, 1_300), 1_300);
        assert_eq!(m.activity().phase, Phase::Blocked, "the turn is over, the question is not answered");
        assert_eq!(m.activity().blocked.as_ref().map(|b| b.message.as_str()), Some("Rebase or merge?"));
        // It goes on by itself (a goal's next turn): working again.
        m.apply(says(records::STATE_WORKING, 1_400), 1_400);
        assert_eq!(m.activity().phase, Phase::Working);
        m.apply(says(STATE_DONE, 1_500), 1_500);
        m.apply(Signal::AsyncQuestion(None), 1_600);
        assert_eq!(m.activity().phase, Phase::Done, "answered: what is left is a finished turn");
        // A Codex that does not report: its screen says that it works.
        let mut m = ActivityMachine::new(1_000, false);
        m.apply(Signal::Process(ProcessFacts { program_name: "codex".into(), foreground_group: 7, entered_tui: Some(true), ..Default::default() }), 1_000);
        m.apply(Signal::AsyncQuestion(Some(question)), 1_100);
        assert_eq!(m.activity().phase, Phase::Blocked);
        m.apply(Signal::Screen(ScreenFacts { generic_busy: true, ..Default::default() }), 1_200);
        assert_eq!(m.activity().phase, Phase::Working);
    }

    /// A Codex tab at rest whose rollout holds an unanswered async question
    /// (`request_user_input_async`) waits on the user: blocked, a question, its title; answered,
    /// the rule lets go; another agent's block ignores it, and the agent leaving drops it.
    #[test]
    fn a_codex_async_question_blocks_until_answered() {
        use crate::codex_ask::{Outstanding, Question};
        let question = Outstanding { call_id: "call_q".into(), questions: vec![Question { title: "Rebase or merge?".into(), options: vec![] }] };
        let codex = ProcessFacts { program_name: "codex".into(), foreground_group: 7, entered_tui: Some(true), ..Default::default() };
        let mut m = ActivityMachine::new(1_000, false);
        m.apply(Signal::Process(codex), 1_000);
        m.apply(Signal::AsyncQuestion(Some(question.clone())), 1_100);
        let a = m.activity().clone();
        assert_eq!(a.phase, Phase::Blocked);
        let blocked = a.blocked.expect("blocked detail");
        assert_eq!((blocked.kind, blocked.message.as_str()), (fugue_protocol::BlockedKind::Question, "Rebase or merge?"));
        m.apply(Signal::AsyncQuestion(None), 1_200);
        assert_ne!(m.activity().phase, Phase::Blocked);
        // The agent leaves: what its rollout said goes.
        m.apply(Signal::AsyncQuestion(Some(question.clone())), 1_300);
        m.apply(Signal::PromptStart, 1_400);
        assert_ne!(m.activity().phase, Phase::Blocked);
        // Claude Code's block takes no Codex question.
        let mut c = ActivityMachine::new(1_000, false);
        c.apply(Signal::Process(ProcessFacts { program_name: "claude".into(), foreground_group: 8, entered_tui: Some(true), ..Default::default() }), 1_000);
        c.apply(Signal::AsyncQuestion(Some(question)), 1_100);
        assert_ne!(c.activity().phase, Phase::Blocked);
    }

    fn in_front(program: &str, group: i32, entered_tui: Option<bool>) -> Signal {
        Signal::Process(ProcessFacts { program_name: program.into(), foreground_group: group, entered_tui, ..Default::default() })
    }

    /// `own_turn` counts each piece of the agent's own work, also when it is woken by what it left
    /// running, which `turn` counts as one. Looking at the terminal is none, nor is a question the
    /// agent asks with no work before it.
    #[test]
    fn an_agent_woken_by_what_it_left_running_is_at_a_turn_of_its_own() {
        let claude = |state: i32, message: &str, since: i64| {
            let record = ProgramStatusRecord {
                id: String::new(), state, kind: 0, progress: -1, app: "claude-code".into(), message: message.into(), title: String::new(), updated_at_ms: since, seen: false,
            };
            Signal::Records([(String::new(), record)].into())
        };
        let mut m = ActivityMachine::new(0, false);
        m.apply(in_front("claude", 2, Some(true)), 0);
        let mut turns = Vec::new();
        for (state, message, since) in [
            (1, "Thinking", 1),
            (1, "2 shells still running", 1),
            (1, "Thinking", 1),
            (1, "Check whether 1 shell is still running", 1),
            (1, "1. Check if the shell is still running", 1),
            (1, "1 background agent and 1 shell still running", 1),
            (3, "", 2),
            (1, "Thinking", 3),
            (1, "1 shell still running", 3),
            (2, "", 4),
            (1, "Thinking", 5),
        ] {
            m.apply(claude(state, message, since), 10);
            m.apply(Signal::Seen, 10);
            m = ActivityMachine::resume(m.carry());
            turns.push((m.activity().turn, m.activity().own_turn, m.activity().left_running()));
        }
        assert_eq!(
            turns,
            [
                (1, 1, false), (1, 1, true), (1, 2, false), (1, 2, false), (1, 2, false), (1, 2, true),
                (1, 2, false), (1, 3, false), (1, 3, true), (1, 3, false), (2, 4, false)
            ]
        );

        // It asks before it begins: no work, until there is some, seen or only told with its end.
        for (reports, own) in [(vec![3, 0], 0), (vec![3, 0, 1, 2], 1), (vec![3, 1, 3, 1, 2], 1), (vec![3, 2], 1), (vec![2], 1), (vec![1, 2, 0], 1)] {
            let mut m = ActivityMachine::new(0, false);
            m.apply(in_front("claude", 2, Some(true)), 0);
            for (at, state) in reports.iter().enumerate() {
                m.apply(claude(*state, "", at as i64 + 1), 10);
            }
            assert_eq!(m.activity().own_turn, own, "{reports:?}");
        }
    }

    fn says(message: &str) -> Signal {
        let record = ProgramStatusRecord {
            id: String::new(), state: 1, kind: 0, progress: -1, app: "claude-code".into(), message: message.into(), title: String::new(), updated_at_ms: 1, seen: false,
        };
        Signal::Records([(String::new(), record)].into())
    }

    /// A client says that it sent a prompt after a turn that left a shell running.
    fn prompt_sent_with_a_shell_left_running() -> ActivityMachine {
        let mut m = ActivityMachine::new(0, false);
        m.apply(in_front("claude", 2, Some(true)), 0);
        m.apply(says("Thinking"), 10);
        m.apply(says("1 shell still running"), 20);
        m.apply(Signal::PromptSent { prompt_id: "p1".into(), client: "deck".into(), text_sha256: None }, 1_000);
        assert_eq!(m.activity().working.as_ref().map(|w| w.sub), Some(WorkingSub::PendingPrompt));
        m
    }

    /// It is no turn until the agent takes it, and none if it never does.
    #[test]
    fn a_prompt_sent_is_no_turn_before_the_agent_takes_it() {
        let mut m = prompt_sent_with_a_shell_left_running();
        assert_eq!(m.activity().own_turn, 1);
        m.tick(1_000 + PROMPT_HOLD_MS + 1);
        assert_eq!((m.activity().own_turn, m.activity().left_running()), (1, true));
        m.apply(says("Thinking"), 20_000);
        assert_eq!(m.activity().own_turn, 2);
    }

    /// It is one once the agent takes it, also when the server was updated in between from one
    /// that did not count `own_turn`.
    #[test]
    fn a_prompt_taken_after_an_update_is_a_turn() {
        let mut m = prompt_sent_with_a_shell_left_running();
        let mut old = serde_json::to_value(m.carry()).unwrap();
        m.apply(says("Thinking"), 1_200);
        assert_eq!(m.activity().own_turn, 2);
        old.as_object_mut().unwrap().remove("in_own_turn");
        old["current"].as_object_mut().unwrap().remove("own_turn");
        let mut m = ActivityMachine::resume(serde_json::from_value(old).unwrap());
        assert_eq!(m.activity().own_turn, 0);
        m.apply(says("Thinking"), 1_200);
        assert_eq!(m.activity().own_turn, 1);
    }

    /// A zsh in front (group 1) that was just given the user's own command for Claude Code. Its
    /// prompt's own mark is read a moment late, and drawing it again marks it once more.
    fn launched() -> ActivityMachine {
        let mut m = ActivityMachine::new(1_000, false);
        m.apply(in_front("zsh", 1, None), 1_000);
        m.apply(Signal::LaunchedAs { agent: AgentId::Claude, shell: 1 }, 2_000);
        m.apply(Signal::PromptStart, 2_001);
        m.apply(Signal::PromptStart, 2_004);
        m
    }

    /// Whether an editor the user opens `at` is taken for the agent. The process poll comes every
    /// half second until then, and finds the shell in front.
    fn editor_is_the_agent(mut m: ActivityMachine, since: i64, at: i64) -> bool {
        for poll in (since..at).step_by(500) {
            m.tick(poll);
        }
        m.apply(in_front("vim", 9, Some(true)), at);
        m.agent.is_some()
    }

    /// The user's own command for an agent runs a program whose name says nothing: it is that
    /// agent while it shows a terminal UI, and what the user starts after it is not.
    #[test]
    fn a_launched_command_names_the_agent_of_an_unknown_program_until_it_is_over() {
        for marks in [false, true] {
            let mut m = launched();
            if marks {
                m.apply(Signal::CommandStart, 2_010);
            }
            assert_eq!(m.agent, None, "a shell in front runs no agent");
            m.apply(in_front("acme", 2, Some(false)), 2_100);
            assert_eq!(m.agent, None, "a step that only prints is none");
            m.apply(in_front("acme", 2, Some(true)), 2_200);
            assert_eq!(m.agent, Some(AgentId::Claude));
            // The next server knows it too.
            let mut m = ActivityMachine::resume(m.carry());
            m.apply(in_front("acme", 2, Some(true)), 2_300);
            assert_eq!(m.agent, Some(AgentId::Claude));
            if marks {
                m.apply(Signal::CommandEnd, 8_990);
                m.apply(Signal::PromptStart, 8_991);
            }
            m.apply(in_front("zsh", 1, None), 9_000);
            assert_eq!(m.agent, None);
            assert!(!editor_is_the_agent(m, 9_000, 9_500), "the command is over");
        }

        // A program that says what it is keeps its own name.
        let mut m = launched();
        m.apply(in_front("codex", 2, Some(true)), 2_200);
        assert_eq!(m.agent, Some(AgentId::Codex));
        let mut m = ActivityMachine::new(1_000, false);
        m.apply(in_front("acme", 2, Some(true)), 2_200);
        assert_eq!(m.agent, None, "and without such a launch nothing is guessed");
    }

    /// Not found, or over at once: a shell is back at its prompt within 10 to 50 ms, before any
    /// poll of the process in front, and the user may open an editor in that terminal.
    #[test]
    fn a_launched_command_that_never_ran_leaves_nothing_behind() {
        // The shell says when a command begins and ends (Fugue's own zsh and bash integration).
        for (back, end) in [(10, Signal::CommandEnd), (50, Signal::CommandEnd), (50, Signal::PromptStart)] {
            let mut m = launched();
            m.apply(Signal::CommandStart, 2_000 + back / 2);
            m.apply(end, 2_000 + back);
            assert!(!editor_is_the_agent(m, 2_100, 2_400), "known at once");
        }
        // It only marks its prompts, or says nothing at all.
        for marked in [true, false] {
            let mut m = launched();
            if marked {
                m.apply(Signal::PromptStart, 2_030);
            }
            assert!(!editor_is_the_agent(m, 2_500, 5_500), "marked={marked}");
        }
        // The same when no poll came in between, and in the next server.
        let mut m = launched();
        m.apply(in_front("vim", 9, Some(true)), 5_500);
        assert_eq!(m.agent, None);
        assert!(!editor_is_the_agent(ActivityMachine::resume(launched().carry()), 2_500, 5_500));
        // A step that only printed ran, and nothing came of it: the next prompt says so at once.
        let mut m = launched();
        m.apply(in_front("acme", 2, Some(false)), 2_100);
        m.apply(Signal::PromptStart, 2_130);
        assert!(!editor_is_the_agent(m, 2_200, 2_600));
        let mut m = launched();
        m.apply(in_front("acme", 2, Some(false)), 2_100);
        m.apply(in_front("zsh", 1, None), 2_600);
        assert!(!editor_is_the_agent(m, 2_600, 5_700));
    }

    /// The command is typed into the shell in front, whatever was read last before: a step of the
    /// shell's own startup, in the shell's process group or its own, with the input mode of the
    /// prompt taken for its own. The prompt's mark comes late, and once more as it is drawn again.
    #[test]
    fn what_was_in_front_before_is_no_part_of_the_command() {
        let typed_after = |step: Signal| {
            let mut m = ActivityMachine::new(1_000, false);
            m.apply(step, 1_500);
            m.apply(Signal::LaunchedAs { agent: AgentId::Claude, shell: 1 }, 2_000);
            m.apply(Signal::PromptStart, 2_001);
            m.tick(2_010);
            m.apply(Signal::PromptStart, 2_020);
            m
        };
        for (group, tui) in [(1, false), (1, true), (7, false), (7, true)] {
            for (begins, read) in [(true, true), (true, false), (false, true), (false, false)] {
                let case = format!("group={group} tui={tui} begins={begins} read={read}");
                let mut m = typed_after(in_front("sleep", group, Some(tui)));
                assert_eq!(m.agent, None, "{case}");
                if begins {
                    m.apply(Signal::CommandStart, 2_021);
                }
                if read {
                    m.apply(in_front("zsh", 1, None), 2_100);
                }
                m.apply(in_front("acme", 2, Some(true)), 2_600);
                assert_eq!(m.agent, Some(AgentId::Claude), "{case}");
            }
            // One that was not found is forgotten all the same.
            let m = typed_after(in_front("sleep", group, Some(tui)));
            assert!(!editor_is_the_agent(m, 2_500, 5_500), "group={group} tui={tui}");
        }
    }

    /// The same after an agent known by its own name, in a shell that marks nothing.
    #[test]
    fn nothing_is_left_behind_by_an_agent_that_says_what_it_is() {
        let mut m = launched();
        m.apply(in_front("claude", 2, Some(true)), 2_500);
        assert_eq!(m.agent, Some(AgentId::Claude));
        m.apply(in_front("zsh", 1, None), 60_000);
        assert!(!editor_is_the_agent(m, 60_000, 60_400));
    }

    /// A command may take its time before the agent shows: a wrapper script, whose `sh` is not
    /// the terminal's own shell, lets the user pick something first; a function is busy in the
    /// terminal's own shell, which says that the command goes on.
    #[test]
    fn a_launched_command_is_the_agent_through_all_its_steps() {
        let mut m = launched();
        m.apply(in_front("sh", 2, Some(false)), 2_500);
        assert_eq!(m.agent, None);
        m.apply(in_front("fzf", 2, Some(true)), 3_000);
        for (program, at) in [("sh", 9_000), ("npm", 9_500), ("acme", 20_000)] {
            m.apply(in_front(program, 2, Some(false)), at);
            assert_eq!(m.agent, Some(AgentId::Claude), "{program}");
            m.tick(at + 400);
        }
        m.apply(in_front("acme", 2, Some(true)), 21_000);
        m.apply(in_front("zsh", 1, None), 30_000);
        assert!(!editor_is_the_agent(m, 30_000, 30_400));

        let mut m = launched();
        m.apply(Signal::CommandStart, 2_010);
        for at in (2_500..12_000).step_by(500) {
            m.tick(at);
        }
        m.apply(in_front("acme", 2, Some(true)), 12_000);
        assert_eq!(m.agent, Some(AgentId::Claude));
    }
}
