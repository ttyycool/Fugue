//! Agent identity, conversation titles and window mute (contract C1, `agent_meta.v1`). A child
//! module of `state`, beside `activity_hints`.
//!
//! - `agent`: the canonical id of the agent a block runs, from the activity machine's detection
//!   (program name, argv, hook statuses, title) plus Gemini's CLI
//!   (`fugue_agents::detect::canonical_agent`). Computed whenever a snapshot or `BlockMeta` is
//!   built, so it follows the process at once. An agent's program counts only once it has
//!   entered its terminal UI (`BlockMetadata::entered_tui`): `codex update` or
//!   `claude --version` is no session, so clients list no conversation and Feishu opens no
//!   topic for it.
//! - `agent_title`: the conversation's title (`fugue_agents::titles`). The poll task calls
//!   [`BlockActor::refresh_agent_meta`] every 500 ms; it resolves again only when the agent, its
//!   process, the title it set or its folder changed, or every [`REFRESH_MS`] ([`MISS_REFRESH_MS`]
//!   while unknown) to catch a name the agent stores later. The resolver caches what it located
//!   (open files) and every store read by the store's stamp. A title is shown only while the agent
//!   it was resolved for still runs.
//! - `muted`: a window's mute, kept in the server's session state, set with `window.set_muted` and
//!   announced as `window.muted_changed`, so every client (the Terminal app, Deck) shows the same.

use super::{normalize_id, BlockActor, BlockMetadata, ServerState};
use anyhow::{anyhow, Result};
use chrono::Utc;
use fugue_agents::titles::{normalize, TitleDirs, TitleInput, TitleResolver};
use fugue_conversations::codex_lookup::PtyProbe;
use serde_json::json;
use std::sync::OnceLock;

/// How often a known title is looked up again with unchanged inputs.
pub const REFRESH_MS: i64 = 4_000;
/// How often an unknown title is looked up again with unchanged inputs.
pub const MISS_REFRESH_MS: i64 = 2_000;

/// One block's title lookups.
#[derive(Debug, Default)]
pub struct AgentMetaTracker {
    resolver: TitleResolver,
    last_input: Option<TitleInput>,
    last_at_ms: i64,
    last_found: bool,
}

impl AgentMetaTracker {
    /// Whether `input` needs a lookup now.
    fn due(&self, input: &TitleInput, now_ms: i64) -> bool {
        if self.last_input.as_ref() != Some(input) {
            return true;
        }
        let interval = if self.last_found {
            REFRESH_MS
        } else {
            MISS_REFRESH_MS
        };
        now_ms - self.last_at_ms >= interval
    }
}

/// The agents' directories, from the server's environment (read once).
fn title_dirs() -> &'static TitleDirs {
    static DIRS: OnceLock<TitleDirs> = OnceLock::new();
    DIRS.get_or_init(|| TitleDirs::from_env(|name| std::env::var_os(name)))
}

impl BlockMetadata {
    /// The canonical agent id (`agent`), or None.
    pub(super) fn canonical_agent(&self) -> Option<&'static str> {
        if self.exited.is_some() {
            return None;
        }
        fugue_agents::detect::canonical_agent(
            self.activity.activity().agent.as_ref(),
            &self.process_facts(),
        )
    }

    /// The resolved title while the agent it was resolved for still runs.
    pub(super) fn current_agent_title(&self) -> Option<String> {
        let (agent, title) = self.agent_title.as_ref()?;
        (self.canonical_agent() == Some(agent.as_str())).then(|| title.clone())
    }

    /// On a new terminal title: the conversation titles that need no lookup (Claude Code's and
    /// Antigravity's own) take effect at once, in the same `BlockMeta` as the title, instead of
    /// on the next poll. The poll still checks them (and the stores) as usual.
    pub(super) fn apply_quick_agent_title(&mut self) {
        let Some(agent) = self.canonical_agent() else {
            return;
        };
        let own = self.own_title();
        let quick = match agent {
            "claude" if !own.trim().is_empty() => Some(normalize::sanitized_claude_title(&own))
                .filter(|t| !normalize::is_generic_agent_title(t, "claude")),
            "agy" if !normalize::is_generic_antigravity_title(&own) => Some(own.trim().to_string()),
            _ => None,
        };
        if let Some(title) = quick {
            self.agent_title = Some((agent.to_string(), title));
        }
    }

    /// Compare against both the running binary and its display alias. ConPTY
    /// can supply the absolute path while the first foreground poll is pending.
    pub(super) fn has_program_title(&self) -> bool {
        self.title == self.program_name || self.title == self.shown_program()
            || normalize::is_executable_title(&self.title, &self.program_name)
            || normalize::is_executable_title(&self.title, self.shown_program())
    }

    /// The title the foreground program set: none when the title is still the one the process
    /// poll put there (the program's name) or was set by an earlier foreground group.
    fn own_title(&self) -> String {
        if self.osc_title_group != self.foreground_group
            || self.title.trim().is_empty()
            || self.has_program_title()
        {
            return String::new();
        }
        self.title.clone()
    }
}

impl BlockActor {
    /// Resolves the block's conversation title when due and tells clients when it changed
    /// (`block.meta_changed` and the `BlockMeta` frame). Runs on the poll task's blocking thread.
    pub(super) fn refresh_agent_meta(&self, state: &ServerState) {
        if self.is_closed() {
            return;
        }
        // The hosted app-server names the thread of an attached CLI (`app_server_link`).
        if self.app_server_attached(state) {
            return;
        }
        let claude_log = self
            .log_tail
            .lock()
            .as_ref()
            .and_then(|t| t.path().map(|p| p.to_path_buf()));
        let input = {
            let meta = self.meta.read();
            meta.canonical_agent().map(|agent| TitleInput {
                agent: agent.to_string(),
                osc_title: meta.own_title(),
                cwd: meta.cwd.clone(),
                pid: if meta.foreground_pid > 0 {
                    meta.foreground_pid
                } else {
                    meta.foreground_group
                },
                group: meta.foreground_group,
                claude_log: claude_log.filter(|_| agent == "claude"),
            })
        };
        let now = Utc::now().timestamp_millis();
        let resolved = {
            let mut tracker = self.agent_meta.lock();
            let Some(input) = input else {
                tracker.last_input = None;
                drop(tracker);
                // Announced like any other change of the title clients see: Deck keeps the
                // listing from these events and no longer takes the whole state on a timer.
                let changed = {
                    let mut meta = self.meta.write();
                    let previous = meta.current_agent_title();
                    meta.agent_title = None;
                    meta.agent_resume.take().is_some() || previous.is_some()
                };
                if changed {
                    self.broadcast_meta(state);
                }
                return;
            };
            if !tracker.due(&input, now) {
                return;
            }
            let title = tracker
                .resolver
                .resolve(&input, title_dirs(), &PtyProbe, now);
            tracker.last_found = title.is_some();
            tracker.last_at_ms = now;
            let agent = input.agent.clone();
            let id = tracker.resolver.resume_id().map(|id| (agent.clone(), id.to_owned()));
            tracker.last_input = Some(input.clone());
            (input, title.map(|t| (agent, t)), id)
        };
        let changed = {
            let mut meta = self.meta.write();
            let (input, title, id) = resolved;
            // Ignore a store read that finished after switching conversations.
            if meta.foreground_group != input.group || meta.canonical_agent() != Some(input.agent.as_str())
                || meta.own_title() != input.osc_title {
                return;
            }
            let changed = meta.agent_title != title || meta.agent_resume != id;
            meta.agent_title = title;
            meta.agent_resume = id;
            changed
        };
        if changed {
            self.broadcast_meta(state);
        }
    }
}

impl ServerState {
    /// `window.set_muted`: mutes or unmutes a window (a tab) for every client. Announces
    /// `window.muted_changed {window_id, muted}` when it changed. Returns the window's mute.
    pub fn set_window_muted(&self, window_id: &str, muted: bool) -> Result<bool> {
        let target = normalize_id(window_id, "window");
        let (session_id, changed) = {
            let mut reg = self.registry.write();
            let mut found = None;
            for session in &mut reg.sessions {
                if let Some(win) = session.windows.iter_mut().find(|w| w.id == target) {
                    let changed = win.muted != muted;
                    win.muted = muted;
                    if changed {
                        session.revision += 1;
                    }
                    found = Some((session.id.clone(), changed));
                    break;
                }
            }
            found.ok_or_else(|| anyhow!("window not found: {target}"))?
        };
        if changed {
            self.emit_event(
                "window.muted_changed",
                Some(session_id),
                Some(target.clone()),
                None,
                json!({ "window_id": target, "muted": muted }),
            );
        }
        Ok(muted)
    }

    /// Whether a window is muted; None for an unknown window.
    pub fn window_muted(&self, window_id: &str) -> Option<bool> {
        let target = normalize_id(window_id, "window");
        let reg = self.registry.read();
        reg.sessions
            .iter()
            .flat_map(|s| s.windows.iter())
            .find(|w| w.id == target)
            .map(|w| w.muted)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(agent: &str, title: &str) -> TitleInput {
        TitleInput {
            agent: agent.into(),
            osc_title: title.into(),
            cwd: "/w".into(),
            pid: 10,
            group: 10,
            claude_log: None,
        }
    }

    #[test]
    fn a_lookup_is_due_on_a_change_or_after_the_refresh_interval() {
        let mut t = AgentMetaTracker::default();
        let a = input("codex", "x");
        assert!(t.due(&a, 0));
        t.last_input = Some(a.clone());
        t.last_at_ms = 0;
        t.last_found = true;
        assert!(!t.due(&a, REFRESH_MS - 1));
        assert!(t.due(&a, REFRESH_MS));
        assert!(t.due(&input("codex", "y"), 1), "a new title");
        t.last_found = false;
        assert!(!t.due(&a, MISS_REFRESH_MS - 1));
        assert!(t.due(&a, MISS_REFRESH_MS));
    }
}
