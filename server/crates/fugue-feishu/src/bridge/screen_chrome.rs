//! What each coding agent's TUI draws around the conversation, as data, and their union that the
//! screen cleaner reads. A port of `AgentScreenChrome` and `CompiledScreenChrome`
//! (apps/macos/Sources/FugueCodingAgents/CodingAgentAdapters.swift): the per-agent values are copied from
//! there, so keep them in step with the Swift.

use regex::{Regex, RegexBuilder};
use std::collections::HashSet;
use std::sync::OnceLock;

/// One agent's screen chrome (`AgentScreenChrome`).
#[derive(Debug, Clone, Default)]
pub struct AgentScreenChrome {
    /// Composer prompt glyphs beyond the generic `>`, `❯` and `›`.
    pub composer_glyphs: &'static [char],
    /// Regexes for an idle composer's placeholder text (lowercased, after the glyph).
    pub composer_placeholders: &'static [&'static str],
    /// Regexes (case-insensitive) for hints right-aligned on the composer row while a turn runs.
    pub composer_trailing_hints: &'static [&'static str],
    /// Regex alternatives for the startup banner's headline.
    pub startup_banners: &'static [&'static str],
    /// Lowercased substrings that mark a footer hint line under the composer.
    pub footer_hints: &'static [&'static str],
    /// Regexes for status rows under the composer (model, context, approval mode).
    pub status_lines: &'static [&'static str],
    /// Regexes for rows docked under the composer (background tasks).
    pub docked_rows: &'static [&'static str],
    /// Regexes (case-insensitive) for the key-hint row closing a list opened under the composer.
    pub composer_picker_hints: &'static [&'static str],
    /// Lowercased substrings that mean a turn is running.
    pub working_markers: &'static [&'static str],
}

const CODEX_PLACEHOLDERS: &[&str] = &[
    r"^ask\s+[a-z0-9_.-]+(?:\s+[a-z0-9_.-]+)?\s+to\s+do\s+anything[.…]*$",
    r"^(tab\s+to\s+queue|queue\s+a\s+message)\b.*$",
];

pub const CLAUDE: AgentScreenChrome = AgentScreenChrome {
    composer_glyphs: &[],
    composer_placeholders: &[r#"^try\s+["“'].+["”']$"#],
    composer_trailing_hints: &[],
    startup_banners: &[r"Claude\s+Code"],
    footer_hints: &["? for shortcuts"],
    status_lines: &[],
    docked_rows: &[],
    composer_picker_hints: &[],
    working_markers: &["esc to interrupt"],
};

pub const CODEX: AgentScreenChrome = AgentScreenChrome {
    composer_glyphs: &[],
    composer_placeholders: CODEX_PLACEHOLDERS,
    composer_trailing_hints: &[],
    startup_banners: &[r"[>›]_?\s*OpenAI\s+Codex", r"OpenAI\s+Codex"],
    footer_hints: &["? for shortcuts"],
    status_lines: &[],
    docked_rows: &[],
    composer_picker_hints: &[],
    working_markers: &["esc to interrupt"],
};

pub const TRAEX: AgentScreenChrome = AgentScreenChrome {
    composer_glyphs: &[],
    composer_placeholders: CODEX_PLACEHOLDERS,
    composer_trailing_hints: &[],
    startup_banners: &[r"[>›]_?\s*TRAE\s+CLI", r"TRAE\s+CLI"],
    footer_hints: &["? for shortcuts"],
    status_lines: &[],
    docked_rows: &[],
    composer_picker_hints: &[],
    working_markers: &["esc to interrupt"],
};

pub const AGY: AgentScreenChrome = AgentScreenChrome {
    composer_glyphs: &[],
    composer_placeholders: &[],
    composer_trailing_hints: &[],
    startup_banners: &[r"Antigravity\s+CLI"],
    footer_hints: &[],
    // `auto · Orchestrator (Carbon)`: approval mode and model, right-aligned under the composer.
    status_lines: &[r"^[a-z][a-z-]*\s·\s\S.*$"],
    // `● [00:22:28] sh build.sh running`
    docked_rows: &[r"^[●○◌◉◯]\s*\[\d{1,2}:\d{2}(?::\d{2})?\]\s+\S"],
    composer_picker_hints: &[r"^keyboard:\s", r"(?:↑/↓|←/→)\s+[a-z]", r"^esc\s+(?:go\s+back|close|cancel|dismiss|exit)\b"],
    working_markers: &[],
};

pub const CURSOR: AgentScreenChrome = AgentScreenChrome {
    composer_glyphs: &['→'],
    composer_placeholders: &[
        r"^plan,\s+search,\s+build\s+anything[.…]*$",
        r"^add\s+a\s+follow-?up(?:\s+[—-]\s+/plan\b.*|[.…]*)$",
        r"^run\s+a\s+command(?:\s+[—-]\s+.*)?$",
    ],
    composer_trailing_hints: &[r"\s{2,}ctrl\+c to stop$"],
    startup_banners: &[r"Cursor\s+(?:Cloud\s+)?Agent"],
    footer_hints: &["press ctrl+c again to exit", "press ctrl+d again to exit"],
    status_lines: &[
        r"^\S.*?(?:\s·\s\d+(?:\.\d+)?%)?\s{3,}(?:Run Everything|Run in Sandbox|Auto-review)$",
        r"^\S.*\s·\s\d+(?:\.\d+)?%$",
        r"^\S.*\s·\sMAX$",
    ],
    docked_rows: &[r"^\d+\s+tasks?$"],
    composer_picker_hints: &[],
    working_markers: &["ctrl+c to stop"],
};

/// Every agent's chrome in `CodingAgent.allCases` order (claude, codex, traex, agy, cursor).
pub const ALL_AGENTS: [AgentScreenChrome; 5] = [CLAUDE, CODEX, TRAEX, AGY, CURSOR];

/// The union of all agents' chrome, compiled once (`CompiledScreenChrome`).
#[derive(Debug)]
pub struct CompiledScreenChrome {
    pub composer_glyphs: HashSet<char>,
    pub composer_placeholders: Vec<Regex>,
    pub composer_trailing_hints: Vec<Regex>,
    pub startup_banner: Option<Regex>,
    pub footer_hints: Vec<String>,
    pub status_lines: Vec<Regex>,
    pub docked_rows: Vec<Regex>,
    pub composer_picker_hints: Vec<Regex>,
    pub working_markers: Vec<String>,
}

fn unique<'a>(values: impl Iterator<Item = &'a str>) -> Vec<&'a str> {
    let mut seen = HashSet::new();
    values.filter(|v| seen.insert(*v)).collect()
}

fn compile(pattern: &str, case_insensitive: bool) -> Regex {
    RegexBuilder::new(pattern)
        .case_insensitive(case_insensitive)
        .build()
        .unwrap_or_else(|e| panic!("invalid static regex {pattern}: {e}"))
}

impl CompiledScreenChrome {
    pub fn new(chromes: &[AgentScreenChrome]) -> Self {
        let compile_all = |field: fn(&AgentScreenChrome) -> &'static [&'static str], ci: bool| -> Vec<Regex> {
            unique(chromes.iter().flat_map(|c| field(c).iter().copied())).into_iter().map(|p| compile(p, ci)).collect()
        };
        let banners = unique(chromes.iter().flat_map(|c| c.startup_banners.iter().copied()));
        let startup_banner = (!banners.is_empty()).then(|| compile(&format!("^(?:{})\\b", banners.join("|")), true));
        Self {
            composer_glyphs: chromes.iter().flat_map(|c| c.composer_glyphs.iter().copied()).collect(),
            composer_placeholders: compile_all(|c| c.composer_placeholders, false),
            composer_trailing_hints: compile_all(|c| c.composer_trailing_hints, true),
            startup_banner,
            footer_hints: unique(chromes.iter().flat_map(|c| c.footer_hints.iter().copied()))
                .into_iter()
                .map(String::from)
                .collect(),
            status_lines: compile_all(|c| c.status_lines, false),
            docked_rows: compile_all(|c| c.docked_rows, false),
            composer_picker_hints: compile_all(|c| c.composer_picker_hints, true),
            working_markers: unique(chromes.iter().flat_map(|c| c.working_markers.iter().copied()))
                .into_iter()
                .map(String::from)
                .collect(),
        }
    }

    pub fn is_status_line(&self, trimmed: &str) -> bool {
        self.status_lines.iter().any(|r| r.is_match(trimmed))
    }

    pub fn is_docked_row(&self, trimmed: &str) -> bool {
        self.docked_rows.iter().any(|r| r.is_match(trimmed))
    }

    pub fn is_composer_picker_hint(&self, trimmed: &str) -> bool {
        self.composer_picker_hints.iter().any(|r| r.is_match(trimmed))
    }

    pub fn is_composer_placeholder(&self, lowered: &str) -> bool {
        self.composer_placeholders.iter().any(|r| r.is_match(lowered))
    }

    /// `inner` without a right-aligned composer hint.
    pub fn stripping_trailing_hint(&self, inner: &str) -> String {
        for regex in &self.composer_trailing_hints {
            if let Some(m) = regex.find(inner) {
                return fugue_conversations::text::trim_hws(&inner[..m.start()]).to_string();
            }
        }
        inner.to_string()
    }
}

/// Every agent's chrome, compiled once (`CompiledScreenChrome.shared`).
pub fn shared() -> &'static CompiledScreenChrome {
    static SHARED: OnceLock<CompiledScreenChrome> = OnceLock::new();
    SHARED.get_or_init(|| CompiledScreenChrome::new(&ALL_AGENTS))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_agents_chrome_compiles_into_one_union() {
        let chrome = shared();
        assert!(chrome.composer_glyphs.contains(&'→'));
        assert_eq!(chrome.footer_hints, vec!["? for shortcuts", "press ctrl+c again to exit", "press ctrl+d again to exit"]);
        assert_eq!(chrome.working_markers, vec!["esc to interrupt", "ctrl+c to stop"]);
        let banner = chrome.startup_banner.as_ref().unwrap();
        assert!(banner.is_match("Claude Code v2.1"));
        assert!(banner.is_match(">_ OpenAI Codex (v0.50)"));
        assert!(banner.is_match("antigravity cli"));
        assert!(!banner.is_match("OpenCodex"));
    }

    #[test]
    fn status_lines_docked_rows_and_picker_hints_match_the_agents_rows() {
        let chrome = shared();
        assert!(chrome.is_status_line("auto · Orchestrator (Carbon)"));
        assert!(chrome.is_status_line("Composer 2.5 · 12%          Auto-review"));
        assert!(!chrome.is_status_line("All tests passed"));
        assert!(chrome.is_docked_row("● [00:22:28] sh build.sh running"));
        assert!(chrome.is_docked_row("3 tasks"));
        assert!(chrome.is_composer_picker_hint("Keyboard: ↑/↓ Navigate · esc Go Back"));
        assert!(chrome.is_composer_picker_hint("ESC close"));
        assert!(chrome.is_composer_placeholder("add a follow-up"));
        assert!(chrome.is_composer_placeholder("ask codex to do anything"));
    }

    #[test]
    fn a_trailing_stop_hint_is_cut_from_the_composer_row() {
        assert_eq!(shared().stripping_trailing_hint("fix the bug    ctrl+c to stop"), "fix the bug");
        assert_eq!(shared().stripping_trailing_hint("fix the bug"), "fix the bug");
    }
}
