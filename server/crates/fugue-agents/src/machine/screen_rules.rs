//! The screen rules (S) of the machine, rollout step 3 (design 1.3):
//!
//! - 2c a Claude session dialog is blocked, even while native reports say working (Claude keeps
//!   reporting working while "Session paused" is up);
//! - 2f an interstitial or an approval prompt is blocked when native reports do not say working,
//!   or the agent does not report natively (an on-screen "approve?" while the agent works is
//!   text it printed);
//! - 3 an agy prompt error is an error while not working;
//! - 4a compacting / API retry refine a native working turn's `sub`; "Waiting for N background
//!   agents" says the own turn is over (background only);
//! - 4f busy words make working (heuristic) only for an agent that does not report natively.
//!
//! Settle: a blocking or busy fact that leaves the screen is kept for [`SCREEN_SETTLE_MS`], so a
//! redraw that blanks the dialog for a frame does not end the wait (CAM's idle settle). Facts that
//! appear apply at once. Native transitions never wait.

use super::{ActivityMachine, Resolution};
use crate::facts::ScreenFacts;
use crate::records::{NativeFold, ReportId};
use fugue_protocol::{
    ApiRetry, Background, BgPhase, BlockedDetail, BlockedKind, Confidence, Phase, Source,
    WorkingSub,
};
use std::collections::BTreeMap;

/// How long a blocking or busy screen fact outlives its last reading.
pub const SCREEN_SETTLE_MS: i64 = 600;

/// The block's screen facts: the last reading, what the rules see (with settling facts kept), and
/// since when each deciding fact has been up.
#[derive(Debug, Clone, Default)]
pub(super) struct ScreenState {
    raw: Option<ScreenFacts>,
    effective: Option<ScreenFacts>,
    /// When a kept fact first went missing from the readings.
    hold_since: Option<i64>,
    /// Deciding facts (name → its value and since when it has been on screen).
    since: BTreeMap<&'static str, (String, i64)>,
}

/// The facts that decide a phase; each keeps its own "since" and settles when it goes.
fn deciding(f: &ScreenFacts) -> [(&'static str, Option<String>); 5] {
    [
        // A dialog or interstitial is told from the next by its heading or question too.
        (
            "session_dialog",
            f.session_dialog
                .as_ref()
                .map(|d| format!("{d}:{}", f.session_dialog_heading.as_deref().unwrap_or(""))),
        ),
        (
            "interstitial",
            f.interstitial
                .as_ref()
                .map(|d| format!("{d}:{}", f.interstitial_message.as_deref().unwrap_or(""))),
        ),
        ("approval", f.approval_prompt.clone()),
        ("agy_prompt_error", f.agy_prompt_error.clone()),
        ("generic_busy", f.generic_busy.then(String::new)),
    ]
}

impl ScreenState {
    pub(super) fn facts(&self) -> Option<&ScreenFacts> {
        self.effective.as_ref()
    }

    pub(super) fn raw(&self) -> Option<&ScreenFacts> {
        self.raw.as_ref()
    }

    pub(super) fn clear(&mut self) {
        *self = Self::default();
    }

    pub(super) fn deadline(&self) -> Option<i64> {
        self.hold_since.map(|t| t + SCREEN_SETTLE_MS)
    }

    pub(super) fn take(&mut self, facts: ScreenFacts, now: i64) {
        let prev = self.effective.take().unwrap_or_default();
        let mut next = facts.clone();
        // What was up and is gone in this reading.
        let mut kept = false;
        macro_rules! keep {
            ($field:ident) => {
                if prev.$field.is_some() && next.$field.is_none() {
                    next.$field = prev.$field.clone();
                    kept = true;
                }
            };
        }
        keep!(session_dialog);
        if next.session_dialog_heading.is_none() && next.session_dialog.is_some() {
            next.session_dialog_heading = prev.session_dialog_heading.clone();
        }
        keep!(interstitial);
        if next.interstitial_message.is_none() && next.interstitial.is_some() {
            next.interstitial_message = prev.interstitial_message.clone();
        }
        keep!(approval_prompt);
        if prev.generic_busy && !next.generic_busy {
            next.generic_busy = true;
            kept = true;
        }
        let since = if kept {
            *self.hold_since.get_or_insert(now)
        } else {
            self.hold_since = None;
            now
        };
        self.raw = Some(facts);
        if kept && now - since >= SCREEN_SETTLE_MS {
            self.hold_since = None;
            next = self.raw.clone().unwrap_or_default();
        }
        self.set_effective(next, now);
    }

    /// Drops kept facts whose settle time is over.
    pub(super) fn expire(&mut self, now: i64) {
        if self.deadline().is_some_and(|d| now >= d) {
            self.hold_since = None;
            let raw = self.raw.clone().unwrap_or_default();
            self.set_effective(raw, now);
        }
    }

    fn set_effective(&mut self, facts: ScreenFacts, now: i64) {
        for (name, value) in deciding(&facts) {
            match value {
                Some(v) => {
                    if self.since.get(name).is_none_or(|(old, _)| *old != v) {
                        self.since.insert(name, (v, now));
                    }
                }
                None => {
                    self.since.remove(name);
                }
            }
        }
        self.effective = Some(facts);
    }

    /// A resolution decided by the screen fact `name`.
    fn resolution(&self, name: &'static str, phase: Phase, rule: &'static str) -> Resolution {
        let since = self.since.get(name);
        Resolution {
            phase,
            source: Source::Screen,
            confidence: if name == "generic_busy" {
                Confidence::Heuristic
            } else {
                Confidence::Derived
            },
            working: None,
            blocked: None,
            error: None,
            since_hint: since.map(|(_, t)| *t),
            report: since.map(|(value, t)| ReportId {
                id: format!("screen:{name}:{value}"),
                since_ms: *t,
            }),
            rule,
        }
    }
}

impl ActivityMachine {
    /// 2c: a Claude session dialog, whatever native reports say.
    pub(super) fn session_dialog_rule(&self) -> Option<Resolution> {
        let s = self.screen.facts()?;
        let detail = s.session_dialog.clone()?;
        let mut r = self
            .screen
            .resolution("session_dialog", Phase::Blocked, "2c session dialog");
        r.blocked = Some(BlockedDetail {
            kind: BlockedKind::SessionDialog,
            message: s.session_dialog_heading.clone().unwrap_or_default(),
            detail: Some(detail),
        });
        Some(r)
    }

    /// What the agent asks for on its screen.
    pub(super) fn screen_asks(&self) -> Option<String> {
        let s = self.screen.facts()?;
        [&s.approval_prompt, &s.interstitial_message, &s.session_dialog_heading].into_iter().find_map(Clone::clone)
    }

    /// 2f: an interstitial or approval prompt, unless the agent reports native work.
    pub(super) fn screen_prompt_rule(&self, f: &NativeFold) -> Option<Resolution> {
        let s = self.screen.facts()?;
        if f.phase == Phase::Working && self.native_owned {
            return None;
        }
        if let Some(detail) = &s.interstitial {
            let mut r = self
                .screen
                .resolution("interstitial", Phase::Blocked, "2f interstitial");
            r.blocked = Some(BlockedDetail {
                kind: BlockedKind::Interstitial,
                detail: Some(detail.clone()),
                message: s.interstitial_message.clone().unwrap_or_default(),
            });
            return Some(r);
        }
        let message = s.approval_prompt.clone()?;
        let mut r = self
            .screen
            .resolution("approval", Phase::Blocked, "2f approval prompt");
        r.blocked = Some(BlockedDetail {
            kind: BlockedKind::Approval,
            detail: None,
            message,
        });
        Some(r)
    }

    /// 3: an error agy printed under the prompt, while nothing says working.
    pub(super) fn screen_error_rule(&self, f: &NativeFold) -> Option<Resolution> {
        let message = self.screen.facts()?.agy_prompt_error.clone()?;
        if f.phase == Phase::Working {
            return None;
        }
        let mut r = self
            .screen
            .resolution("agy_prompt_error", Phase::Error, "3 agy prompt error");
        r.error = message.lines().next().map(str::to_string);
        Some(r)
    }

    /// 4a: a native working turn's `sub`, refined by the screen: compacting, an API retry, or
    /// (Claude waiting on background agents) background only.
    pub(super) fn screen_refined_sub(&self, sub: WorkingSub) -> (WorkingSub, Option<ApiRetry>) {
        let Some(s) = self.screen.facts() else {
            return (sub, None);
        };
        if sub != WorkingSub::Turn {
            return (sub, None);
        }
        if s.waiting_for_background_agents.is_some()
            && self.fold.background.as_ref().is_some_and(|b| b.agents > 0)
        {
            return (WorkingSub::BackgroundOnly, None);
        }
        if s.compacting {
            return (WorkingSub::Compacting, None);
        }
        if let Some(retry) = s.api_retry {
            return (WorkingSub::ApiRetry, Some(retry));
        }
        (sub, None)
    }

    /// The background work, its phase refined by the screen's "Waiting for N background agents"
    /// (the own turn is over).
    pub(super) fn screen_refined_background(&self) -> Option<Background> {
        let mut background = self.fold.background.clone()?;
        let waiting = self
            .screen
            .facts()
            .and_then(|s| s.waiting_for_background_agents);
        if let Some(n) = waiting {
            if background.agents > 0 && background.phase == BgPhase::Alongside {
                background.phase = BgPhase::WaitingForAgents;
                background.own_turn_over = true;
                background.agents = background.agents.max(n);
            }
        }
        Some(background)
    }

    /// 4f: busy words, for an agent that does not report natively and has nothing else going.
    pub(super) fn generic_busy_rule(&self, f: &NativeFold) -> Option<Resolution> {
        let s = self.screen.facts()?;
        if !s.generic_busy || self.native_owned || f.phase != Phase::Idle {
            return None;
        }
        let mut r = self
            .screen
            .resolution("generic_busy", Phase::Working, "4f generic busy");
        r.working = Some(fugue_protocol::WorkingDetail {
            sub: WorkingSub::Turn,
            retry: None,
            message: String::new(),
        });
        // A heuristic turn is not an attention of its own.
        r.report = None;
        Some(r)
    }
}
