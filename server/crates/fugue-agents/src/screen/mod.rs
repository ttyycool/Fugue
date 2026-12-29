//! Screen facts (S): pure functions over a block's own screen (its bottom ≤44 rows, as plain
//! text), ported from Fugue Agents and Fugue with their captured screens as fixtures
//! (`tests/fixtures/screens`).
//!
//! Each detector looks only for the structured bottom-of-screen UI its agent draws (a dialog
//! under a rule with numbered options, a spinner line, a composer row), never for words anywhere
//! in the conversation. Which detectors run depends on the agent ([`detectors_for`]), and each can
//! be switched off in the server's configuration ([`ScreenConfig`]) without a client release.
//!
//! - [`claude`]: Claude Code's session dialogs ("Session paused", limit/model choices), "Waiting
//!   for N background agents", compacting, API retry.
//! - [`interstitial`]: folder trust, hooks review, update available (every agent).
//! - [`permission`]: a question with its choices, whichever agent asks it (run this command?).
//! - [`approval`]: that question as a fact, and the confirmations known only by their words.
//! - [`agy`]: Antigravity tool permissions and prompt errors.
//! - [`generic`]: busy words, for agents that report nothing natively.
//! - [`cursor`]: Cursor CLI's composer/spinner/decision probe.

pub mod agy;
pub mod approval;
pub mod claude;
pub mod cursor;
pub mod generic;
pub mod interstitial;
pub mod permission;

use crate::facts::{CursorObservation, ScreenFacts};
use fugue_protocol::AgentId;
use serde::{Deserialize, Serialize};

/// How many rows from the bottom of the screen the detectors read.
pub const SCREEN_ROWS: usize = 44;

/// A detector's name, as the kill switch and `block.activity {debug}` name it.
pub const SESSION_DIALOG: &str = "session_dialog";
pub const INTERSTITIAL: &str = "interstitial";
pub const APPROVAL: &str = "approval";
pub const WAITING_FOR_AGENTS: &str = "waiting_for_agents";
pub const COMPACTING: &str = "compacting";
pub const API_RETRY: &str = "api_retry";
pub const AGY_PROMPT_ERROR: &str = "agy_prompt_error";
pub const GENERIC_BUSY: &str = "generic_busy";
pub const CURSOR: &str = "cursor";

/// Every detector, in the order they run.
pub const DETECTORS: &[&str] = &[
    SESSION_DIALOG,
    INTERSTITIAL,
    APPROVAL,
    WAITING_FOR_AGENTS,
    COMPACTING,
    API_RETRY,
    AGY_PROMPT_ERROR,
    GENERIC_BUSY,
    CURSOR,
];

/// The screen readers' switches (`server-config.json` `activity`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct ScreenConfig {
    /// Off: no block's screen is read at all.
    #[serde(default = "default_true")]
    pub enabled: bool,
    /// Detectors switched off by name ([`DETECTORS`]); a misfiring one can be turned off without
    /// a client release.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub disabled_detectors: Vec<String>,
}

fn default_true() -> bool {
    true
}

impl Default for ScreenConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            disabled_detectors: Vec::new(),
        }
    }
}

impl ScreenConfig {
    pub fn is_on(&self, detector: &str) -> bool {
        self.enabled && !self.disabled_detectors.iter().any(|d| d == detector)
    }
}

/// The detectors that make sense for an agent's screen. None: the block's screen is not read
/// (no agent, or a program that only reports status).
///
/// Claude Code reports natively, so its loose "approve?"/"[y/n]" phrases are not read: only its
/// structured numbered permission dialog is (inside [`APPROVAL`]).
pub fn detectors_for(agent: &AgentId) -> Option<&'static [&'static str]> {
    Some(match agent {
        AgentId::Claude => &[
            SESSION_DIALOG,
            INTERSTITIAL,
            APPROVAL,
            WAITING_FOR_AGENTS,
            COMPACTING,
            API_RETRY,
        ],
        AgentId::Codex | AgentId::Traex => &[INTERSTITIAL, APPROVAL],
        AgentId::Agy => &[SESSION_DIALOG, INTERSTITIAL, APPROVAL, AGY_PROMPT_ERROR],
        AgentId::Cursor => &[CURSOR, INTERSTITIAL],
        AgentId::Grok => &[INTERSTITIAL, APPROVAL, GENERIC_BUSY],
        AgentId::Other(_) => return None,
    })
}

/// Whether a block running `agent` has its screen read.
pub fn watches(agent: Option<&AgentId>) -> bool {
    agent.is_some_and(|a| detectors_for(a).is_some())
}

/// One reading of a block's screen.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ScreenReading {
    pub facts: ScreenFacts,
    /// Cursor's probe, for a Cursor block.
    pub cursor: Option<CursorObservation>,
}

/// The screen's last [`SCREEN_ROWS`] rows, trailing blank rows dropped (a screen not yet filled).
pub fn screen_lines(text: &str) -> Vec<&str> {
    let mut all: Vec<&str> = text
        .split('\n')
        .map(|l| l.strip_suffix('\r').unwrap_or(l))
        .collect();
    while all.last().is_some_and(|l| l.trim().is_empty()) {
        all.pop();
    }
    let start = all.len().saturating_sub(SCREEN_ROWS);
    all.split_off(start)
}

/// Runs `agent`'s detectors over `screen` (plain text, rows separated by `\n`). `title` is the
/// terminal title (Cursor's status-indicator fallback). None when the agent's screen is not read.
pub fn read_screen(
    agent: &AgentId,
    screen: &str,
    title: &str,
    config: &ScreenConfig,
) -> Option<ScreenReading> {
    let detectors = detectors_for(agent)?;
    let lines = screen_lines(screen);
    let mut out = ScreenReading::default();
    let facts = &mut out.facts;
    for &name in detectors {
        if !config.is_on(name) {
            if name == CURSOR {
                // Switched off: Cursor settles to idle (not done) rather than keep a stale state.
                out.cursor = Some(CursorObservation::Idle { cancelled: true });
            }
            continue;
        }
        let fired = match name {
            SESSION_DIALOG => match agent {
                AgentId::Agy => agy::permission_dialog(&lines),
                _ => claude::session_dialog(&lines),
            }.map(|d| {
                facts.session_dialog = Some(d.detail.to_string());
                facts.session_dialog_heading = Some(d.heading);
            }),
            INTERSTITIAL => interstitial::detect(&lines).map(|i| {
                facts.interstitial = Some(i.detail.to_string());
                facts.interstitial_message = Some(i.message);
            }),
            // A dialog or interstitial up is what the agent waits on; its words are not a
            // generic confirmation too (Deck drops the approval banner under one).
            APPROVAL if facts.session_dialog.is_some() || facts.interstitial.is_some() => None,
            APPROVAL => {
                let found = if *agent == AgentId::Claude {
                    approval::with_choices(&lines)
                } else {
                    approval::detect(&lines)
                };
                found.map(|a| facts.approval_prompt = Some(a.message))
            }
            WAITING_FOR_AGENTS => claude::waiting_for_background_agents(&lines)
                .map(|n| facts.waiting_for_background_agents = Some(n)),
            COMPACTING => claude::compacting(&lines).then(|| facts.compacting = true),
            API_RETRY => claude::api_retry(&lines).map(|r| facts.api_retry = Some(r)),
            AGY_PROMPT_ERROR => {
                agy::prompt_error(&lines).map(|e| facts.agy_prompt_error = Some(e.message))
            }
            GENERIC_BUSY => generic::busy(&lines).then(|| facts.generic_busy = true),
            CURSOR => {
                out.cursor = Some(cursor::observe(&lines, title));
                matches!(out.cursor, Some(ref o) if *o != CursorObservation::Unknown).then_some(())
            }
            _ => None,
        };
        if fired.is_some() {
            facts.fired.push(name.to_string());
        }
    }
    Some(out)
}

// Shared line helpers.

/// Swift's `trimmingCharacters(in: .whitespaces)`.
pub(crate) fn trim(line: &str) -> &str {
    line.trim_matches(|c: char| c.is_whitespace())
}

/// A horizontal rule: a dialog's or the input box's border.
pub(crate) fn is_rule(line: &str) -> bool {
    let t = trim(line);
    !t.is_empty() && t.chars().all(|c| "─━═-_▔▁".contains(c))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screen_lines_drop_trailing_blank_rows_and_keep_the_bottom() {
        let text = format!("{}tail\n\n  \n", "row\n".repeat(60));
        let lines = screen_lines(&text);
        assert_eq!(lines.len(), SCREEN_ROWS);
        assert_eq!(*lines.last().unwrap(), "tail");
    }

    #[test]
    fn every_agent_with_detectors_names_known_ones() {
        for agent in [
            AgentId::Claude,
            AgentId::Codex,
            AgentId::Traex,
            AgentId::Agy,
            AgentId::Cursor,
            AgentId::Grok,
        ] {
            for d in detectors_for(&agent).unwrap() {
                assert!(DETECTORS.contains(d), "{d}");
            }
        }
        assert!(!watches(Some(&AgentId::Other("make".into()))));
        assert!(!watches(None));
    }

    #[test]
    fn a_switched_off_detector_finds_nothing() {
        let screen =
            "────────────────────\n  Session paused\n\n  Flagged.\n\n  ❯ 1. Switch\n    2. Retry\n";
        let on = read_screen(&AgentId::Claude, screen, "", &ScreenConfig::default()).unwrap();
        assert_eq!(on.facts.session_dialog.as_deref(), Some("session_paused"));
        assert_eq!(on.facts.fired, vec![SESSION_DIALOG.to_string()]);
        let config = ScreenConfig {
            enabled: true,
            disabled_detectors: vec![SESSION_DIALOG.into()],
        };
        let off = read_screen(&AgentId::Claude, screen, "", &config).unwrap();
        assert_eq!(off.facts.session_dialog, None);
        let all_off = ScreenConfig {
            enabled: false,
            ..Default::default()
        };
        assert_eq!(
            read_screen(&AgentId::Claude, screen, "", &all_off)
                .unwrap()
                .facts,
            ScreenFacts::default()
        );
    }
}
