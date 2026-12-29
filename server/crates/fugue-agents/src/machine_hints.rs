//! The machine's Claude log (L, rollout step 5) and app-server (A, step 6) rules, and the hint
//! bookkeeping they need (prompt hold release, acknowledge). A child module of `machine`, so it
//! works on the machine's own fields; `resolve` calls these at the rule numbers of the design.

use super::{ActivityMachine, Resolution, APP_SERVER_LEASE_MAX_MS, APP_SERVER_LEASE_MIN_MS};
use crate::facts::{AppServerReport, LogFacts};
use crate::records::ReportId;
use fugue_protocol::{
    AgentId, BlockedDetail, BlockedKind, Confidence, Phase, Source, WorkingDetail, WorkingSub,
};
use serde_json::{json, Value};

/// A report's lease, within bounds.
pub(super) fn lease_ms(report: &AppServerReport) -> i64 {
    report
        .lease_ms
        .clamp(APP_SERVER_LEASE_MIN_MS, APP_SERVER_LEASE_MAX_MS)
}

fn resolution(
    phase: Phase,
    source: Source,
    confidence: Confidence,
    rule: &'static str,
) -> Resolution {
    Resolution {
        phase,
        source,
        confidence,
        working: None,
        blocked: None,
        error: None,
        since_hint: None,
        report: None,
        rule,
    }
}

impl ActivityMachine {
    // MARK: Claude log (L)

    /// The log facts, while the block runs Claude Code.
    pub(super) fn claude_log(&self) -> Option<&LogFacts> {
        self.log
            .as_ref()
            .filter(|_| self.agent == Some(AgentId::Claude) && self.exited.is_none())
    }

    /// The agent left (prompt start, exit, another program): its log says nothing about the block.
    pub(super) fn forget_log(&mut self) {
        self.log = None;
        self.log_acked.clear();
        self.prompt_log_mark = None;
        self.refold();
    }

    pub(super) fn take_log(&mut self, facts: LogFacts) {
        if self.agent != Some(AgentId::Claude) {
            self.log = None;
            return;
        }
        if self.prompt_pending.is_some() {
            match self.prompt_log_mark {
                // The first log read since the prompt was sent: the count to beat.
                None => self.prompt_log_mark = Some(facts.prompts),
                Some(mark) => {
                    let same_text = match (&self.prompt_sha256, &facts.last_prompt_sha256) {
                        (Some(sent), Some(logged)) => sent == logged,
                        _ => true,
                    };
                    // A turn the agent answered before any reading saw it working.
                    if facts.prompts > mark && facts.last_prompt_answered == Some(true) && same_text
                    {
                        self.prompt_pending = None;
                    }
                }
            }
        }
        if facts.pending_question.is_some() {
            // The agent asks about the prompt: it took it.
            self.prompt_pending = None;
        }
        // An acknowledgement is of one turn's error or done.
        self.log_acked
            .retain(|(_, prompts)| *prompts == facts.prompts);
        self.log = Some(facts);
        self.refold();
    }

    /// 2d: Claude Code asks with AskUserQuestion. It reports working meanwhile, so this wins over
    /// native working (not over a native blocked report, 2a).
    pub(super) fn log_question(&self) -> Option<Resolution> {
        let log = self.claude_log()?;
        let id = log.pending_question.as_ref()?;
        let mut r = resolution(
            Phase::Blocked,
            Source::Log,
            Confidence::Derived,
            "2d log question",
        );
        r.blocked = Some(BlockedDetail {
            kind: BlockedKind::Question,
            detail: Some("ask_user_question".into()),
            message: log.question.clone().unwrap_or_default(),
        });
        r.report = Some(ReportId {
            id: format!("log:question:{id}"),
            since_ms: 0,
        });
        Some(r)
    }

    /// 5a: Codex or TRAE asked the user with `request_user_input_async` (`codex_ask`) and no reply
    /// came yet: blocked, a question. Asked for only once nothing says that it works: the call
    /// returns at once and the turn goes on without the answer.
    pub(super) fn async_question_rule(&self) -> Option<Resolution> {
        if !matches!(self.agent, Some(AgentId::Codex | AgentId::Traex)) || self.exited.is_some() {
            return None;
        }
        let question = self.async_question.as_ref()?;
        let mut r = resolution(
            Phase::Blocked,
            Source::Log,
            Confidence::Derived,
            "5a codex async question",
        );
        r.blocked = Some(BlockedDetail {
            kind: BlockedKind::Question,
            detail: Some(crate::codex_ask::ASK_TOOL.into()),
            message: question.message(),
        });
        r.report = Some(ReportId {
            id: format!("log:async-question:{}", question.call_id),
            since_ms: 0,
        });
        Some(r)
    }

    /// 3: the conversation stopped on a failed request, and the agent does not say it works.
    pub(super) fn log_error(&self) -> Option<Resolution> {
        let log = self.claude_log()?;
        let message = log.last_turn_system_error.as_ref()?;
        if self.fold.phase == Phase::Working || self.log_acked.contains(&("error", log.prompts)) {
            return None;
        }
        let mut r = resolution(
            Phase::Error,
            Source::Log,
            Confidence::Derived,
            "3 log error",
        );
        r.error = Some(message.clone());
        r.report = Some(ReportId {
            id: "log:error".into(),
            since_ms: log.prompts as i64,
        });
        Some(r)
    }

    /// 4/5 for a Claude Code that does not report natively: a turn the log saw open is working,
    /// one it saw close (not by an interrupt) is done. Only turns that began while the server read
    /// the log count, never the backlog.
    pub(super) fn log_turn(&self, phase: Phase) -> Option<Resolution> {
        if self.native_owned || !self.records.is_empty() {
            return None;
        }
        let log = self.claude_log()?;
        if !log.live_turn {
            return None;
        }
        match (phase, log.turn_open) {
            (Phase::Working, Some(true)) => {
                let mut r = resolution(
                    Phase::Working,
                    Source::Log,
                    Confidence::Derived,
                    "4g log turn open",
                );
                r.working = Some(WorkingDetail {
                    sub: WorkingSub::Turn,
                    retry: None,
                    message: String::new(),
                });
                Some(r)
            }
            (Phase::Done, Some(false))
                if !log.interrupted && !self.log_acked.contains(&("done", log.prompts)) =>
            {
                let mut r = resolution(
                    Phase::Done,
                    Source::Log,
                    Confidence::Derived,
                    "5 log turn closed",
                );
                r.report = Some(ReportId {
                    id: "log:turn".into(),
                    since_ms: log.prompts as i64,
                });
                Some(r)
            }
            _ => None,
        }
    }

    // MARK: App-server (A)

    pub(super) fn take_app_server(&mut self, report: AppServerReport, now_ms: i64) {
        let key = |r: &AppServerReport| (r.thread_id.clone(), r.turn_id.clone(), r.phase);
        if self.app_server.as_ref().map(key) != Some(key(&report)) {
            self.app_server_since_ms = now_ms;
            self.app_server_acked = false;
        }
        self.app_server_received_ms = now_ms;
        if matches!(report.phase, Phase::Working | Phase::Blocked) {
            // The thread took the prompt.
            self.prompt_pending = None;
        }
        self.app_server = Some(report);
    }

    pub(super) fn expire_app_server(&mut self, now_ms: i64) {
        if self
            .app_server
            .as_ref()
            .is_some_and(|r| now_ms - self.app_server_received_ms > lease_ms(r))
        {
            // The client stopped reporting (Deck quit): the terminal's own reports remain.
            self.app_server = None;
        }
    }

    /// The app-server report, when it says `phase` (and its done/error was not acknowledged).
    pub(super) fn app_server_says(&self, phase: Phase) -> Option<Resolution> {
        let report = self.app_server.as_ref()?;
        if report.phase != phase
            || (matches!(phase, Phase::Done | Phase::Error) && self.app_server_acked)
        {
            return None;
        }
        let rule = match phase {
            Phase::Blocked => "2b app-server blocked",
            Phase::Error => "3 app-server error",
            Phase::Working => "4c app-server working",
            Phase::Done => "5 app-server done",
            Phase::Idle => return None,
        };
        let mut r = resolution(phase, Source::AppServer, Confidence::Native, rule);
        r.since_hint = Some(self.app_server_since_ms);
        r.report = Some(ReportId {
            id: format!(
                "app:{}:{}",
                report.thread_id,
                report.turn_id.as_deref().unwrap_or("")
            ),
            since_ms: self.app_server_since_ms,
        });
        match phase {
            Phase::Blocked => {
                r.blocked = Some(BlockedDetail {
                    kind: report.blocked_kind.unwrap_or(BlockedKind::Approval),
                    detail: None,
                    message: report.message.clone().unwrap_or_default(),
                })
            }
            Phase::Error => r.error = report.error.clone().filter(|e| !e.is_empty()),
            Phase::Working => {
                r.working = Some(WorkingDetail {
                    sub: WorkingSub::Turn,
                    retry: None,
                    message: String::new(),
                })
            }
            _ => {}
        }
        Some(r)
    }

    // MARK: Hints (H)

    /// The user typed or clicked: the log's error or done and the app-server's done or error of
    /// this turn are over.
    pub(super) fn acknowledge_hints(&mut self) {
        if let Some(prompts) = self.log.as_ref().map(|l| l.prompts) {
            for what in ["error", "done"] {
                if !self.log_acked.contains(&(what, prompts)) {
                    self.log_acked.push((what, prompts));
                }
            }
        }
        if self
            .app_server
            .as_ref()
            .is_some_and(|r| matches!(r.phase, Phase::Done | Phase::Error))
        {
            self.app_server_acked = true;
        }
    }

    pub(super) fn hints_debug(&self) -> Value {
        json!({
            "prompt_log_mark": self.prompt_log_mark,
            "prompt_sha256": self.prompt_sha256,
            "log": self.log,
            "log_acked": self.log_acked,
            "app_server": self.app_server.as_ref().map(|r| json!({
                "report": r,
                "received_ms": self.app_server_received_ms,
                "since_ms": self.app_server_since_ms,
                "lease_ms": lease_ms(r),
                "acknowledged": self.app_server_acked,
            })),
        })
    }
}
