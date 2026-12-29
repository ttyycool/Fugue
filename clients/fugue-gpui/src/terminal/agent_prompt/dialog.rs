//! Live PTY choices. The screen is authoritative, including after every arrow.
//! Never carry an Enter across a changed prompt, process, or intervening input.
use super::{Agent, TerminalPane};
use fugue_agents::screen::{agy, approval, claude, interstitial, screen_lines};
use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::{Duration, Instant},
};

#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub(crate) enum Kind {
    Trust,
    Hooks,
    Update,
    Paused,
    Session,
    Tool,
    Numbered,
    Confirm,
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub(crate) struct Choice {
    pub label: String,
    key: Option<Vec<u8>>,
}
#[derive(Debug, Clone, Eq, PartialEq)]
pub(crate) struct Dialog {
    pub kind: Kind,
    pub heading: String,
    pub prompt: String,
    pub details: Option<String>,
    pub choices: Vec<Choice>,
    pub highlighted: Option<usize>,
}
fn rule(s: &str) -> bool {
    s.len() >= 8 && s.chars().all(|c| "─━═-_▔▁╰╯╭╮".contains(c))
}

fn live_lines(text: &str) -> Vec<&str> {
    let mut rows = screen_lines(text);
    for s in &mut rows {
        *s = s.trim().trim_matches('│').trim();
    }
    // An input box below an old dialog means the agent is taking prompts again.
    let mut bottom = None;
    for i in (0..rows.len()).rev() {
        if rule(rows[i]) {
            if let Some(j) = bottom {
                if (2..=6).contains(&(j - i))
                    && rows[i + 1].starts_with(['❯', '›', '>'])
                    && !rows[i + 1][rows[i + 1].chars().next().unwrap().len_utf8()..]
                        .trim_start()
                        .starts_with("1.")
                {
                    return rows.split_off(j + 1);
                }
            }
            bottom = Some(i);
        }
    }
    rows
}

pub(super) fn waiting(program: &str, text: &str) -> bool {
    crate::terminal::transcript::questions::Request::from_screen(program, text).is_some()
        || Dialog::detect(program, text).is_some()
        || (matches!(program, "agy" | "antigravity")
            && live_lines(text).contains(&"Grant requested permission?"))
}

impl Dialog {
    pub fn detect(program: &str, text: &str) -> Option<Self> {
        use Kind::*;
        let lines = live_lines(text);
        let tool = matches!(program, "agy" | "antigravity")
            && lines.contains(&"Grant requested permission?");
        if tool {
            let a = agy::permission_dialog(&lines)?;
            return Some(Self::session(Tool, a));
        }
        if let Some(menu) = interstitial::detect(&lines) {
            let kind = match menu.detail {
                "folder_trust" => Trust,
                "hooks_review" => Hooks,
                "update_available" => Update,
                _ => return None,
            };
            let start = lines.iter().rposition(|l| l.contains(&menu.message))?;
            let end = start
                + lines[start..]
                    .iter()
                    .position(|s| s.ends_with(&menu.options[0].label))?;
            let mut first = start;
            while first > start.saturating_sub(6) {
                if rule(lines[first - 1])
                    || (lines[first - 1].is_empty() && lines[first].is_empty())
                {
                    break;
                }
                first -= 1;
            }
            let prompt = lines[first..end]
                .iter()
                .copied()
                .filter(|l| !rule(l))
                .collect::<Vec<_>>()
                .join("\n")
                .trim()
                .to_owned();
            if prompt.is_empty() {
                return None;
            }
            let choices = menu
                .options
                .into_iter()
                .map(|o| Choice {
                    label: o.label,
                    key: o
                        .hotkey
                        .filter(char::is_ascii_alphabetic)
                        .map(|k| vec![k as u8]),
                })
                .collect();
            return Some(Self {
                kind,
                heading: String::new(),
                prompt,
                details: None,
                choices,
                highlighted: menu.highlighted,
            });
        }
        if matches!(program, "claude" | "claude-code") {
            if let Some(a) = claude::session_dialog(&lines) {
                return Some(Self::session(
                    if a.detail == "session_paused" {
                        Paused
                    } else {
                        Session
                    },
                    a,
                ));
            }
        }
        if lines
            .iter()
            .any(|s| s.ends_with("Type something.") || s.ends_with("Chat about this"))
        {
            return None;
        }
        let a = approval::detect(&lines)?;
        let (kind, choices) = if a.choices.is_empty() {
            let lower = a.message.to_lowercase();
            let yn = lower.contains("[y/n]");
            // Do not offer a guess while an arrow menu is still being painted.
            if !yn && !lower.contains("enter") && !lower.ends_with('?') {
                return None;
            }
            let mut items = vec![];
            let mut add = |name: &str, key: &[u8]| {
                items.push(Choice {
                    label: name.into(),
                    key: Some(key.to_vec()),
                })
            };
            if !yn || lower.contains("enter") {
                add("Enter", b"\r");
            }
            if yn {
                add("y", b"y\r");
            }
            add("Esc", b"\x1b");
            (Confirm, items)
        } else {
            (
                Numbered,
                a.choices
                    .into_iter()
                    .enumerate()
                    .map(|(n, label)| Choice {
                        label,
                        key: Some(vec![b'1' + n as u8]),
                    })
                    .collect(),
            )
        };
        Some(Self {
            kind,
            heading: String::new(),
            prompt: a.message,
            details: None,
            choices,
            highlighted: None,
        })
    }
    fn session(kind: Kind, a: claude::SessionDialog) -> Self {
        let (heading, prompt) = if kind == Kind::Tool {
            (a.prompt, a.heading)
        } else {
            (a.heading, a.prompt)
        };
        Self {
            kind,
            heading,
            prompt,
            details: a.details,
            highlighted: a.highlighted,
            choices: a
                .options
                .into_iter()
                .map(|label| Choice { label, key: None })
                .collect(),
        }
    }
    pub fn same(&self, other: &Self) -> bool {
        self.kind == other.kind
            && self.heading == other.heading
            && self.prompt == other.prompt
            && self.details == other.details
            && self.choices == other.choices
    }
    pub fn enabled(&self, i: usize) -> bool {
        self.choices
            .get(i)
            .is_some_and(|c| c.key.is_some() || self.highlighted.is_some())
    }
}

impl TerminalPane {
    pub(crate) fn choose_dialog(
        &self,
        agent: &Agent,
        mut epoch: u64,
        dialog: &Dialog,
        index: usize,
        active: &AtomicBool,
    ) -> bool {
        if !dialog.enabled(index) {
            return false;
        }
        let read = |epoch| {
            if !active.load(Ordering::Acquire)
                || self.agent().as_ref() != Some(agent)
                || self.input_epoch() != epoch
            {
                return None;
            }
            Dialog::detect(&agent.program, &self.agents_frame(false).text)
                .filter(|d| d.same(dialog))
        };
        let send = |epoch, bytes: &[u8]| {
            active.load(Ordering::Acquire)
                && self.agent().as_ref() == Some(agent)
                && self.agents_input(epoch, bytes)
        };
        let Some(mut current) = read(epoch) else {
            return false;
        };
        if let Some(bytes) = &dialog.choices[index].key {
            return send(epoch, bytes);
        }
        while let Some(at) = current.highlighted {
            if at == index {
                return send(epoch, b"\r");
            }
            let down = index > at;
            let next = if down { at + 1 } else { at - 1 };
            let app = self
                .inner
                .lock()
                .unwrap()
                .term
                .mode()
                .contains(alacritty_terminal::term::TermMode::APP_CURSOR);
            if !send(
                epoch,
                &[
                    27,
                    if app { b'O' } else { b'[' },
                    if down { b'B' } else { b'A' },
                ],
            ) {
                return false;
            }
            epoch = epoch.wrapping_add(1);
            let start = Instant::now();
            std::thread::sleep(Duration::from_millis(80));
            loop {
                let Some(fresh) = read(epoch) else {
                    return false;
                };
                if fresh.highlighted == Some(next) {
                    current = fresh;
                    break;
                }
                if fresh.highlighted != Some(at) || start.elapsed() >= Duration::from_millis(750) {
                    return false;
                }
                std::thread::sleep(Duration::from_millis(35));
            }
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    macro_rules! screen {
        ($f:literal) => {
            include_str!(concat!(
                env!("CARGO_MANIFEST_DIR"),
                "/../../server/crates/fugue-agents/tests/fixtures/screens/",
                $f,
                ".txt"
            ))
        };
    }
    #[test]
    fn startup_dialog_includes_target_and_requires_live_navigation() {
        let screen = screen!("codex-trust");
        let d = Dialog::detect("codex", screen).unwrap();
        assert_eq!(d.kind, Kind::Trust);
        assert!(d.prompt.contains("/Users/me/work/repo"));
        assert!(!d.prompt.contains("Open restricted"));
        assert!(
            !d.same(&Dialog::detect("codex", &screen.replace("/Users/me", "D:/other")).unwrap())
        );
        assert!(!Dialog::detect("codex", &screen.replace('›', " "))
            .unwrap()
            .enabled(0));
        assert_eq!(
            Dialog::detect("codex", screen!("codex-hooks"))
                .unwrap()
                .kind,
            Kind::Hooks
        );
        assert_eq!(
            Dialog::detect("codex", screen!("codex-update"))
                .unwrap()
                .kind,
            Kind::Update
        );
        let cursor = Dialog::detect("cursor", screen!("cursor-blocked-trust")).unwrap();
        assert_eq!(cursor.choices[1].key.as_deref(), Some(b"q".as_slice()));
    }
    #[test]
    fn claude_menus_distinguish_sessions_questions_and_number_keys() {
        let paused = Dialog::detect("claude", screen!("claude-session-paused")).unwrap();
        assert_eq!(paused.kind, Kind::Paused);
        assert_eq!(paused.details.as_deref(), Some("[frontier_llm]"));
        assert_eq!(
            Dialog::detect("claude", screen!("claude-usage-limit"))
                .unwrap()
                .kind,
            Kind::Session
        );
        assert!(Dialog::detect("claude", screen!("claude-question-picker")).is_none());
        let d = Dialog::detect("claude", screen!("claude-permission-dialog")).unwrap();
        assert_eq!(d.kind, Kind::Numbered);
        assert_eq!(d.choices[3].key.as_deref(), Some(b"4".as_slice()));
        assert!(Dialog::detect(
            "claude",
            &format!(
                "{}\n─────────\n❯ \n─────────",
                screen!("claude-permission-dialog")
            )
        )
        .is_none());
    }
    #[test]
    fn tool_permissions_require_all_six_scopes_for_the_same_tool() {
        let text = screen!("agy-tool-permission");
        let d = Dialog::detect("agy", text).unwrap();
        assert_eq!(
            (d.kind, d.prompt.as_str(), d.highlighted),
            (Kind::Tool, "tool:manage_task", Some(1))
        );
        for bad in [
            text.split("6. No").next().unwrap().to_owned(),
            text.replacen("tool:manage_task", "tool:other", 1),
        ] {
            assert!(Dialog::detect("agy", &bad).is_none());
            assert!(waiting("agy", &bad));
        }
    }
    #[test]
    fn changed_screen_cancelled_operation_and_intervening_input_do_not_submit() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let agent = pane.agent().unwrap();
        let epoch = pane.input_epoch();
        let active = AtomicBool::new(true);
        pane.fixture_output(b"Approve? [y/n]");
        let dialog = Dialog::detect("codex", &pane.agents_screen()).unwrap();
        assert_eq!(
            pane.agent_action(&agent, epoch, Some("draft"), None),
            Err(super::super::Failure::Gate)
        );
        assert!(!pane.choose_dialog(&agent, epoch, &dialog, 0, &AtomicBool::new(false)));
        assert!(pane.choose_dialog(&agent, epoch, &dialog, 1, &active));
        assert!(!pane.choose_dialog(&agent, epoch, &dialog, 0, &active));
        pane.fixture_output(b"\x1b[2J\x1b[HOther request? [y/n]");
        assert!(!pane.choose_dialog(&agent, pane.input_epoch(), &dialog, 0, &active));
        pane.expect_input(&mut wire, &[b"\x1b"]);
    }
    #[test]
    fn missing_highlight_acknowledgement_never_sends_enter() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(
            "Trust this folder?\r\n› 1. Trust and continue\r\n  2. Open restricted".as_bytes(),
        );
        let dialog = Dialog::detect("codex", &pane.agents_screen()).unwrap();
        assert!(!pane.choose_dialog(
            &pane.agent().unwrap(),
            pane.input_epoch(),
            &dialog,
            1,
            &AtomicBool::new(true)
        ));
        pane.expect_input(&mut wire, &[b"\x1b[B"]);
    }
}
