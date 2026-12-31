//! Local, temporary agent tab names. Only a recognized agent's submitted
//! slash command followed by a confirmed screen change starts a new label.
use crate::{agents::Agent, model::TabModel, terminal::TerminalPane};
use std::time::{Duration, Instant};
use uuid::Uuid;

pub(crate) const DEFAULT: &str = "new · {{group}} · {{agent}}";
const LIMIT: usize = 128;

fn clean(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .to_owned()
}

fn sep(c: char) -> bool {
    c.is_whitespace() || "·•/-–—|:,".contains(c)
}

fn render(template: &str, group: &str, agent: &str, dir: &str) -> String {
    // Keep substitutions opaque: a folder can contain literal template tokens.
    let mut out = String::new();
    let mut rest = template;
    let mut trim_next = false;
    while let Some((before, after)) = rest.split_once("{{") {
        let Some((var, tail)) = after.split_once("}}") else {
            break;
        };
        let literal = if trim_next {
            before.trim_start_matches(sep)
        } else {
            before
        };
        trim_next = false;
        let value = match var.trim().to_lowercase().as_str() {
            "group" | "workspace" | "session" => group,
            "agent" => agent,
            "dir" | "cwd" => dir,
            _ => {
                out.push_str(literal);
                out.push_str(&rest[before.len()..rest.len() - tail.len()]);
                rest = tail;
                continue;
            }
        };
        rest = tail;
        if !value.is_empty() {
            out.push_str(literal);
            out.push_str(value);
            continue;
        }
        let mut left = literal;
        if let (Some(open), Some(close)) = (
            literal.trim_end().chars().last(),
            rest.trim_start().chars().next(),
        ) {
            if "[（(【<「『"
                .chars()
                .zip("]）)】>」』".chars())
                .any(|pair| pair == (open, close))
            {
                left = literal.trim_end().strip_suffix(open).unwrap();
                rest = rest.trim_start().strip_prefix(close).unwrap();
            }
        }
        let next = rest.split("{{").next().unwrap_or_default();
        if !next.is_empty() && next.chars().all(sep) && rest.len() > next.len() {
            out.push_str(left);
            trim_next = true;
        } else if rest.trim_matches(sep).is_empty() {
            out.push_str(left);
            out.truncate(out.trim_end_matches(sep).len());
            rest = "";
        } else if !left.is_empty() && left.chars().all(sep) {
            // The next literal already separates the remaining text.
        } else {
            out.push_str(left);
            trim_next = out.trim().is_empty();
        }
    }
    out.push_str(if trim_next {
        rest.trim_start_matches(sep)
    } else {
        rest
    });
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

pub(crate) fn name(raw: &str, group: &str, agent: Option<Agent>, cwd: &str) -> String {
    let t = clean(if raw.trim().is_empty() { DEFAULT } else { raw });
    let group = clean(group);
    let cwd = clean(cwd);
    let leaf = cwd
        .trim_end_matches(['/', '\\'])
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or("");
    let dir = if leaf.ends_with(':') { "" } else { leaf.trim() };
    let short = match agent {
        Some(Agent::Claude) => "Claude",
        Some(a) => a.display_name(),
        None => "",
    };
    let format = |g: &str| render(&t, g, short, dir);
    let label = format(&group);
    if label.is_empty() {
        return "new".into();
    }
    let count = label.chars().count();
    if count <= LIMIT {
        return label;
    }
    let budget = group.chars().count().saturating_sub(count - LIMIT);
    let shorter = format(group.chars().take(budget).collect::<String>().trim());
    if !shorter.is_empty() && shorter.chars().count() <= LIMIT {
        return shorter;
    }
    label
        .chars()
        .take(LIMIT)
        .collect::<String>()
        .trim_end()
        .to_owned()
}

fn comparable(s: &str) -> String {
    s.trim_matches(|c: char| {
        c.is_whitespace()
            || c.is_control()
            || "✢✳✶✻✽◐◓◑◒·•".contains(c)
            || ('\u{2800}'..='\u{28ff}').contains(&c)
    })
    .split_whitespace()
    .collect::<Vec<_>>()
    .join(" ")
}

fn generic(title: &str, cwd: &str) -> bool {
    title.is_empty()
        || Agent::parse(title).is_some()
        || title.eq_ignore_ascii_case(cwd)
        || title.strip_prefix("~/").is_some_and(|rel| {
            !rel.is_empty()
                && cwd
                    .replace('\\', "/")
                    .to_lowercase()
                    .ends_with(&format!("/{}", rel.to_lowercase()))
        })
        || cwd
            .trim_end_matches(['/', '\\'])
            .rsplit(['/', '\\'])
            .next()
            .is_some_and(|s| title.eq_ignore_ascii_case(s))
        || matches!(
            title.to_lowercase().as_str(),
            "new"
                | "new session"
                | "new chat"
                | "new conversation"
                | "openai codex"
                | "powershell"
                | "pwsh"
                | "cmd"
                | "bash"
                | "zsh"
                | "fish"
                | "sh"
                | "nu"
        )
}

pub(crate) fn command(line: &str) -> bool {
    let text = line
        .trim()
        .trim_start_matches(['›', '❯', '>', '»', '❱', '→', '│', '┃', ' '])
        .trim();
    matches!(
        text.trim_end_matches(['│', '┃']).trim_end(),
        "/clear" | "/new" | "/reset"
    )
}

#[derive(Clone, PartialEq)]
pub(crate) struct Screen {
    pub command: bool,
    pub rejected: bool,
    pub rows: usize,
    pub first: u64,
    pub banners: usize,
}

// Save only the confirmed label's ownership, never screen text, OSC
// titles or an in-flight command. The saved tab already contains its label.
#[derive(Clone, Debug, PartialEq, serde::Deserialize, serde::Serialize)]
pub(crate) struct Saved {
    pane: Uuid,
    agent: String,
    previous: Option<String>,
}

impl Saved {
    pub(crate) fn pane(&self) -> Uuid {
        self.pane
    }

    pub(crate) fn restore(&self, pane: Uuid, label: Option<String>) -> Option<Clear> {
        Some(Clear {
            pane,
            agent: Agent::parse(&self.agent)?,
            previous: self.previous.clone(),
            baseline: String::new(),
            expected: Some(label?),
            reset: true,
            submitted: None,
            next_check: Instant::now(),
        })
    }
}

/// A server notification is tied to the connection as well as the pane.
/// Reconnects and mirrored windows can use the same server IDs.
pub(crate) struct SessionStart {
    source: std::sync::Weak<crate::remote::FugueClient>,
    session: String,
    window: String,
    block: String,
    agent: Agent,
    reason: StartReason,
    reply: Option<Uuid>,
}

#[derive(Clone, Copy, PartialEq)]
enum StartReason {
    Clear,
    Startup,
    Resume,
}

impl SessionStart {
    pub(crate) fn parse(
        source: std::sync::Weak<crate::remote::FugueClient>,
        event: fugue_protocol::ServerEvent,
    ) -> Option<Self> {
        let reason = match event.payload["source"].as_str()? {
            "clear" => StartReason::Clear,
            "startup" if event.payload["rotated"] == true => StartReason::Clear,
            "startup" => StartReason::Startup,
            "resume" | "compact" => StartReason::Resume,
            _ => return None,
        };
        Some(Self {
            source,
            session: event.session_id?,
            window: event.window_id?,
            block: event.block_id?,
            agent: Agent::parse(event.payload["agent"].as_str()?)?,
            reason,
            reply: event.payload["reply_id"]
                .as_str()
                .and_then(|s| Uuid::parse_str(s).ok()),
        })
    }

    pub(crate) fn apply(
        self,
        sessions: &mut [crate::model::SessionModel],
        prefs: &crate::config::FuguePreferences,
    ) {
        for session in sessions {
            if session.server_session_id.as_ref() != Some(&self.session)
                || !session
                    .client
                    .as_ref()
                    .is_some_and(|c| self.source.ptr_eq(&std::sync::Arc::downgrade(c)))
            {
                continue;
            }
            let Some(tab) = session
                .tabs
                .iter_mut()
                .find(|t| t.server_window_id.as_ref() == Some(&self.window))
            else {
                continue;
            };
            let Some(pane) = tab
                .pane_ids()
                .into_iter()
                .filter_map(|id| session.panes.get(&id))
                .find(|p| p.block_id.as_ref() == Some(&self.block))
            else {
                continue;
            };
            tab.started(pane, self.agent, self.reason, &session.name, prefs);
            if let (Some(id), Some(client)) = (self.reply, self.source.upgrade()) {
                let args = serde_json::json!({
                    "block_id": self.block, "reply_id": id, "window_label": tab.label,
                });
                crate::remote::runtime().spawn(async move {
                    let _ = client
                        .call_rpc_async("block.agent_session_label", args)
                        .await;
                });
            }
        }
    }
}

#[derive(Clone)]
pub(crate) struct Clear {
    pane: Uuid,
    agent: Agent,
    baseline: String,
    previous: Option<String>,
    expected: Option<String>,
    submitted: Option<(Instant, Screen)>,
    reset: bool,
    next_check: Instant,
}

// A polling deadline is not a model change. Comparing it would make a
// slow session.view response obsolete every 120 ms during a placeholder.
impl PartialEq for Clear {
    fn eq(&self, other: &Self) -> bool {
        self.pane == other.pane
            && self.agent == other.agent
            && self.baseline == other.baseline
            && self.previous == other.previous
            && self.expected == other.expected
            && self.submitted == other.submitted
            && self.reset == other.reset
    }
}

impl Clear {
    pub(crate) fn submitted(pane: &TerminalPane, previous: Option<String>) -> Option<Self> {
        let agent = {
            let program = pane.program_name.lock().unwrap();
            let exe = program.trim().rsplit(['/', '\\']).next()?.to_lowercase();
            Agent::parse(exe.trim_end_matches(".exe"))?
        };
        let screen = pane.clear_screen(true)?;
        if !screen.command {
            return None;
        }
        let baseline = comparable(&pane.program_title());
        let reset = generic(&baseline, &pane.cwd.lock().unwrap());
        Some(Self {
            pane: pane.id,
            agent,
            baseline,
            reset,
            previous: previous.clone(),
            expected: previous,
            submitted: Some((Instant::now(), screen)),
            next_check: Instant::now(),
        })
    }
}

impl TabModel {
    pub(crate) fn begin_clear(&mut self, mut pending: Clear) {
        if let Some(old) = self.clear.as_ref().filter(|c| c.expected == self.label) {
            // Repeated /clear while a placeholder is visible needs no new
            // guess. An explicit SessionStart still updates its ownership.
            if old.submitted.is_none() && self.label.is_some() && old.pane == pending.pane {
                return;
            }
            pending.previous.clone_from(&old.previous);
        }
        self.clear = Some(pending);
    }

    fn started(
        &mut self,
        pane: &TerminalPane,
        agent: Agent,
        reason: StartReason,
        group: &str,
        prefs: &crate::config::FuguePreferences,
    ) {
        let now = Instant::now();
        let active = self.clear.as_ref().filter(|c| c.expected == self.label);
        let pending =
            active.filter(|c| c.pane == pane.id && c.agent == agent && c.submitted.is_some());
        if !prefs.reset_tab_on_clear || reason == StartReason::Resume {
            if pending.is_some() {
                self.clear = None;
            }
            return;
        }
        if reason == StartReason::Startup
            && !pending.is_some_and(|c| {
                c.submitted.as_ref().is_some_and(|(start, _)| {
                    now.saturating_duration_since(*start) <= Duration::from_secs(4)
                })
            })
        {
            return;
        }
        let baseline = comparable(&pane.program_title());
        let reset = generic(&baseline, &pane.cwd.lock().unwrap());
        let previous = active.map_or_else(|| self.label.clone(), |old| old.previous.clone());
        self.clear = Some(Clear {
            pane: pane.id,
            agent,
            baseline,
            reset,
            previous,
            expected: self.label.clone(),
            submitted: None,
            next_check: now,
        });
        self.check_clear(pane, group, &prefs.clear_tab_template, now);
    }

    pub(crate) fn rebase_clear(&mut self) {
        if let Some(clear) = &mut self.clear {
            clear.previous = None;
        }
    }

    pub(crate) fn saved_clear(&self) -> Option<Saved> {
        let c = self.clear.as_ref()?;
        if c.submitted.is_some() || c.expected != self.label || self.label.is_none() {
            return None;
        }
        Some(Saved {
            pane: c.pane,
            agent: c.agent.id().into(),
            previous: c.previous.clone(),
        })
    }

    // The server continues to report the pre-clear name until a peer or
    // hook renames the window. A different remote label always wins.
    pub(crate) fn carry_clear(&mut self, old: &TabModel) {
        let Some(c) = &old.clear else { return };
        if old.label == c.expected && self.label == c.previous && self.pane_ids().contains(&c.pane)
        {
            self.label.clone_from(&old.label);
            self.clear.clone_from(&old.clear);
        }
    }

    pub(crate) fn check_clear(
        &mut self,
        pane: &TerminalPane,
        group: &str,
        template: &str,
        now: Instant,
    ) -> bool {
        let Some(clear) = self.clear.as_mut() else {
            return false;
        };
        if clear.expected != self.label || pane.id != clear.pane {
            self.clear = None;
            return false;
        }
        if now < clear.next_check {
            return false;
        }
        clear.next_check = now + Duration::from_millis(120);
        if let Some((start, before)) = &clear.submitted {
            let elapsed = now.saturating_duration_since(*start);
            if elapsed > Duration::from_secs(4) {
                self.clear = None;
                return false;
            }
            if elapsed < Duration::from_millis(180) {
                return false;
            }
            let Some(after) = pane.clear_screen(false) else {
                return false;
            };
            if after.command {
                return false;
            }
            if after.rejected {
                self.clear = None;
                return false;
            }
            if after.rows >= before.rows
                && (after.first == before.first || after.rows > before.rows)
                && after.banners <= before.banners
            {
                return false;
            }
            clear.submitted = None;
        }
        let cwd = pane.cwd.lock().unwrap().clone();
        let current = comparable(&pane.program_title());
        if generic(&current, &cwd) {
            clear.reset = true;
        } else if clear.expected.as_ref() != Some(&current)
            && (clear.reset || current != clear.baseline)
        {
            // Stop polling immediately. If there was a server label, keep
            // suppressing that one stale value on later snapshots.
            clear.expected = None;
            if clear.previous.is_none() {
                self.clear = None;
            }
            return self.label.take().is_some();
        }
        let next = name(template, group, Some(clear.agent), &cwd);
        if self.label.as_deref() == Some(&next) {
            return false;
        }
        clear.expected = Some(next.clone());
        self.label = Some(next);
        true
    }
    pub(crate) fn clearing_pane(&self) -> Option<Uuid> {
        self.clear
            .as_ref()
            .filter(|c| c.expected.is_some() || c.submitted.is_some())
            .map(|c| c.pane)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn template_empty_values_aliases_and_unicode_limit() {
        let preview = |t| name(t, "Agent", Some(Agent::Claude), r"C:\Projects\Fugue\");
        assert_eq!(preview("  "), "new · Agent · Claude");
        assert_eq!(
            preview("{{ CWD }} · {{session}} / {{Agent}}"),
            "Fugue · Agent / Claude"
        );
        assert_eq!(
            preview("{{dir}} / {{workspace}} · {{unknown}}"),
            "Fugue / Agent · {{unknown}}"
        );
        assert_eq!(name("{{group}} [{{agent}}]", "工具", None, "/"), "工具");
        assert_eq!(name("", "", None, ""), "new");
        assert_eq!(
            name("{{group}}", "{{agent}}", Some(Agent::Claude), ""),
            "{{agent}}"
        );
        let long = name("", &"窗".repeat(200), Some(Agent::Codex), "");
        assert!(long.chars().count() <= LIMIT && long.ends_with(" · Codex"));
    }

    #[test]
    fn hook_clear_confirmed_before_screen_change_and_preserves_server_label() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut tab = TabModel::single(pane.id);
        tab.label = Some("original".into());
        let mut prefs = crate::config::FuguePreferences::default();
        prefs.reset_tab_on_clear = true;
        tab.started(&pane, Agent::Codex, StartReason::Startup, "New", &prefs);
        assert_eq!(tab.label.as_deref(), Some("original"));
        pane.fixture_output("› /new".as_bytes());
        tab.begin_clear(Clear::submitted(&pane, tab.label.clone()).unwrap());
        tab.started(&pane, Agent::Codex, StartReason::Startup, "New", &prefs);
        assert_eq!(tab.label.as_deref(), Some("new · New · Codex"));
        let before = tab.clone();
        tab.check_clear(
            &pane,
            "New",
            "",
            Instant::now() + Duration::from_millis(200),
        );
        assert!(
            tab == before,
            "polling must not invalidate a server refresh"
        );
        tab.started(&pane, Agent::Codex, StartReason::Clear, "Later", &prefs);
        let mut stale = TabModel::single(pane.id);
        stale.label = Some("original".into());
        stale.carry_clear(&tab);
        assert_eq!(stale.label.as_deref(), Some("new · Later · Codex"));
    }

    #[test]
    fn resume_and_disabled_preference_cancel_pending_screen_fallback() {
        for enabled in [true, false] {
            let (pane, _wire) = TerminalPane::fixture_focus();
            let mut tab = TabModel::single(pane.id);
            pane.fixture_output("› /new".as_bytes());
            tab.begin_clear(Clear::submitted(&pane, None).unwrap());
            let mut prefs = crate::config::FuguePreferences::default();
            prefs.reset_tab_on_clear = enabled;
            let reason = if enabled {
                StartReason::Resume
            } else {
                StartReason::Clear
            };
            tab.started(&pane, Agent::Codex, reason, "New", &prefs);
            assert!(tab.clear.is_none() && tab.label.is_none());
        }
    }

    #[test]
    fn only_submitted_agent_commands_can_start_a_reset() {
        for input in ["❯ /clear", "› /new", "│ > /reset │"] {
            assert!(command(input));
        }
        for input in ["› /clear now", "$ /clear", "/newer", "help: /new"] {
            assert!(!command(input));
        }
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("› /clear".as_bytes());
        *pane.program_name.lock().unwrap() = "pwsh.exe".into();
        assert!(Clear::submitted(&pane, None).is_none());
    }

    #[test]
    fn waits_for_terminal_feedback_and_yields_to_new_titles() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = r"C:\bin\codex.EXE".into();
        pane.fixture_output("older\r\nhistory\r\n› /new".as_bytes());
        let mut tab = TabModel::single(pane.id);
        tab.label = Some("previous".into());
        tab.clear = Clear::submitted(&pane, tab.label.clone());
        assert!(tab.clear.is_some());
        let now = Instant::now();
        let at = |ms| now + Duration::from_millis(ms);
        assert!(!tab.check_clear(&pane, "Dev", "", at(250)));
        assert_eq!(tab.label.as_deref(), Some("previous"));
        pane.fixture_output(b"\x1b[2J\x1b[HNew session started");
        assert!(tab.check_clear(&pane, "Dev", "", at(500)));
        assert_eq!(tab.label.as_deref(), Some("new · Dev · Codex"));
        assert!(tab.check_clear(&pane, "Tools", "{{group}}", at(750)));
        assert_eq!(tab.label.as_deref(), Some("Tools"));
        pane.fixture_output(b"\x1b]2;Fix sidebar\x07");
        assert!(tab.check_clear(&pane, "Tools", "", at(1000)));
        assert!(tab.label.is_none() && tab.clearing_pane().is_none());
        let mut stale = TabModel::single(pane.id);
        stale.label = Some("previous".into());
        stale.carry_clear(&tab);
        assert!(stale.label.is_none());
        assert!(generic(
            &comparable("⠹ ~/Documents/projects/Fugue"),
            r"C:\Users\me\Documents\projects\Fugue"
        ));
    }

    #[test]
    fn failure_timeout_and_manual_rename_cancel_the_pending_reset() {
        for case in ["rejected", "timeout", "manual"] {
            let (pane, _wire) = TerminalPane::fixture_focus();
            pane.fixture_output("history\r\n› /clear".as_bytes());
            let mut tab = TabModel::single(pane.id);
            tab.clear = Clear::submitted(&pane, None);
            assert!(tab.clear.is_some());
            if case == "manual" {
                tab.label = Some("mine".into());
            }
            pane.fixture_output(b"\x1b[2J\x1b[H");
            if case == "rejected" {
                pane.fixture_output(b"Unknown slash command");
            }
            let now = Instant::now() + Duration::from_secs(if case == "timeout" { 5 } else { 1 });
            assert!(!tab.check_clear(&pane, "Dev", "", now));
            assert!(tab.clear.is_none());
            assert_eq!(tab.label.is_some(), case == "manual");
        }
    }
}
