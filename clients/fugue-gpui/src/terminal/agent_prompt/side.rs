//! Select the terminal owner's side-question API when available. Older
//! Claude panels require a full grid match before sending any navigation key.
pub(crate) mod server;
use super::{commands, Agent, Failure, TerminalPane};
use crate::terminal::transcript::Screen;
use std::time::Duration;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

pub(crate) fn question<'a>(program: &str, prompt: &'a str) -> Option<&'a str> {
    if commands::cli(program) != "claude" {
        return None;
    }
    asked(prompt)
}

pub(crate) fn asked(prompt: &str) -> Option<&str> {
    let rest = prompt.trim().strip_prefix("/btw")?;
    (rest.starts_with(char::is_whitespace) && !rest.trim().is_empty()).then(|| rest.trim())
}

#[derive(Debug, Clone, Eq, PartialEq)]
pub(crate) struct Panel {
    pub selected: String,
    pub rows: Vec<String>,
    pub width: usize,
    pub above: bool,
    pub below: bool,
}

impl Panel {
    pub(crate) fn parse(frame: &Screen) -> Option<Self> {
        let text = &frame.text;
        if !text.contains("Esc to close") || !text.contains("  /btw") {
            return None;
        }
        let lines: Vec<_> = text.lines().collect();
        let top = lines.iter().rposition(|line| {
            let s = line.trim();
            s.starts_with("▔▔▔▔▔▔▔▔▔▔") && s.chars().all(|c| c == '▔')
        })?;
        let columns = lines[top].trim().width();
        let footer = lines.iter().rposition(|s| !s.trim().is_empty())?;
        if footer <= top + 1 || !lines[footer].contains("Esc to close") {
            return None;
        }
        let mut row = top + 1;
        let mut selected = None;
        let mut last = None;
        while row < footer {
            let line = lines[row];
            let Some(rest) = line.strip_prefix("  /btw") else {
                break;
            };
            if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
                return None;
            }
            let value = rest.trim();
            last = Some(value);
            let pos = line.as_ptr() as usize - text.as_ptr() as usize + 2;
            if frame
                .spans
                .iter()
                .any(|(r, s)| r.contains(&pos) && s.font_weight == Some(gpui::FontWeight::BOLD))
            {
                selected = last;
            }
            row += 1;
        }
        let selected = selected.or(last)?.to_owned();
        let mut end = footer;
        while end > row + 1 && !lines[end - 1].trim().is_empty() {
            end -= 1
        }
        let (mut above, mut below) = (false, false);
        let mut rows = Vec::new();
        for line in &lines[row..end] {
            let mut s = line.trim_end_matches(' ');
            if s.ends_with(['↑', '↓']) && s.width() >= columns - 1 {
                above |= s.ends_with('↑');
                below |= s.ends_with('↓');
                s = s[..s.len() - '↑'.len_utf8()].trim_end_matches(' ');
            }
            let indent = s.bytes().take(4).take_while(|b| *b == b' ').count();
            if !s.is_empty() || !rows.is_empty() {
                rows.push(s[indent..].to_owned())
            }
        }
        while rows.last().is_some_and(String::is_empty) {
            rows.pop();
        }
        if rows.len() == 1 && rows[0].ends_with("Answering…") {
            rows.clear()
        }
        Some(Self {
            selected,
            rows,
            width: columns.saturating_sub(6).max(10),
            above,
            below,
        })
    }
    pub(crate) fn matches(&self, question: &str) -> bool {
        let squeeze = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
        let shown = squeeze(&self.selected);
        let full = squeeze(question);
        if let Some(prefix) = shown.strip_suffix('…') {
            !prefix.is_empty() && full.starts_with(prefix)
        } else {
            shown == full
        }
    }
}

// Terminal wraps break a CJK run without a separator, or move a whole
// English word. Short lines and explicit blank paragraphs stay intact.
pub(crate) fn unwrap(rows: &[String], width: usize) -> String {
    let mut out = String::new();
    let mut previous = None;
    let wide = |c: char| c.width() == Some(2);
    for row in rows {
        let content = row.trim();
        if let Some(n) = previous.filter(|_| !content.is_empty()) {
            let edge = content.chars().next().is_some_and(wide)
                || out.chars().next_back().is_some_and(wide);
            if n >= width || (edge && n + 3 >= width) {
                out.push_str(content);
            } else if n + 1 + content.split(' ').next().unwrap_or("").width().min(width) > width {
                out.push(' ');
                out.push_str(content);
            } else {
                out.push('\n');
                out.push_str(row)
            }
        } else {
            if !out.is_empty() {
                out.push('\n')
            }
            out.push_str(row);
        }
        previous = (!content.is_empty()).then(|| row.width());
    }
    out
}

impl TerminalPane {
    pub(crate) fn side_key(
        &self,
        agent: &Agent,
        epoch: u64,
        expected: &Panel,
        close: bool,
    ) -> bool {
        if commands::cli(&agent.program) != "claude" || (!close && !expected.below) {
            return false;
        }
        if self.input_epoch() != epoch
            || Panel::parse(&self.agents_frame(false)).as_ref() != Some(expected)
            || self.agent().as_ref() != Some(agent)
        {
            return false;
        }
        self.agents_input(epoch, if close { b" " } else { b"\x1b[B" })
    }

    // A panel consumes c/f/x as shortcuts. Return a new input epoch only
    // after the same CLI shows an empty input box again.
    pub(super) fn close_before_prompt(&self, agent: &Agent, epoch: u64) -> Result<u64, Failure> {
        if let Some(route) = self.side_route(agent) {
            if self.input_epoch() != epoch || self.agent().as_ref() != Some(agent) {
                return Err(Failure::Changed);
            }
            route.leave()?;
            return Ok(epoch);
        }
        if commands::cli(&agent.program) != "claude" {
            return Ok(epoch);
        }
        let Some(panel) = Panel::parse(&self.agents_frame(false)) else {
            return Ok(epoch);
        };
        if !self.side_key(agent, epoch, &panel, true) {
            return Err(Failure::Changed);
        }
        let next = epoch.wrapping_add(1);
        for _ in 0..12 {
            std::thread::sleep(Duration::from_millis(80));
            if self.input_epoch() != next || self.agent().as_ref() != Some(agent) {
                return Err(Failure::Changed);
            }
            if self.empty_agent_box(agent) && Panel::parse(&self.agents_frame(false)).is_none() {
                return Ok(next);
            }
        }
        Err(Failure::Gate)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_claude_command_with_a_question_is_a_side_question() {
        assert_eq!(
            question("claude-code", " /btw\n两行\n问题 "),
            Some("两行\n问题")
        );
        for text in ["/btw", "/btw  ", "/btwx text", "why /btw ask"] {
            assert!(question("claude", text).is_none())
        }
        assert!(question("codex", "/btw ask").is_none());
    }

    fn replay(name: &str, cols: u16, rows: u16) -> Panel {
        // The Swift screen dumps store line starts as LF. Feed CRLF to
        // the Windows PTY parser, as a terminal transcript would.
        let fixture =
            include_str!("../../../../../Tests/FugueDeckTests/DeckSideQuestionScreens.swift");
        let prefix = format!("static let {name} = \"");
        let raw = fixture
            .lines()
            .find_map(|l| l.trim().strip_prefix(&prefix))
            .unwrap()
            .strip_suffix('"')
            .unwrap();
        let vt = raw
            .replace(r"\u{1B}", "\x1b")
            .replace(r"\u{A}", "\r\n")
            .replace("\\\"", "\"")
            .replace("\\\\", "\\");
        let (pane, _) = TerminalPane::fixture_focus();
        pane.fixture_peer_size(cols, rows);
        pane.fixture_output(vt.as_bytes());
        let frame = pane.agents_frame(false);
        Panel::parse(&frame).unwrap_or_else(|| panic!("could not read {name}: {}", frame.text))
    }
    #[test]
    fn swift_panel_fixtures_keep_scroll_marks_and_wrapped_footer_out_of_answer() {
        let p = replay("panelAnsweringBusy", 80, 24);
        assert_eq!(p.selected, "what is 17 times 23?");
        assert_eq!(p.width, 74);
        assert!(p.below && !p.above);
        assert_eq!(p.rows[0], "17 × 23 = 391.");
        let top = replay("panelNumbersTop", 80, 24);
        assert!(top.selected.starts_with("list the numbers"));
        assert_eq!(top.rows, (1..=9).map(|n| n.to_string()).collect::<Vec<_>>());
        assert!(top.below && !top.above);
        let end = replay("panelNumbersScrolled", 141, 52);
        assert!(end.above && !end.below);
        assert_eq!(
            end.rows,
            (4..=40).map(|n| n.to_string()).collect::<Vec<_>>()
        );
    }
    #[test]
    fn swift_chinese_question_and_answer_replay_on_the_windows_grid() {
        let pending = replay("panelLongQuestionAnswering", 141, 52);
        assert!(pending.rows.is_empty());
        assert!(pending.selected.ends_with('…'));
        assert!(pending.matches(&format!("{}more", pending.selected.trim_end_matches('…'))));
        assert!(!pending.matches("另一个问题"));
        let p = replay("panelLongQuestion", 141, 52);
        let result = unwrap(&p.rows, p.width);
        assert!(!result.contains('\n'), "{result}");
        let tests = include_str!("../../../../../Tests/FugueDeckTests/DeckSideQuestionTests.swift");
        assert!(
            tests.contains(&format!("XCTAssertEqual(item.answer, \"{result}\")")),
            "{result}"
        );
    }
    #[test]
    fn stale_panel_and_ordinary_prompts_receive_no_navigation() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        *pane.program_name.lock().unwrap() = "claude".into();
        pane.fixture_output("▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\r\n  \x1b[1m/btw one\x1b[0m\r\n  /btw two\r\n\r\n    done ↑\r\n\r\n  Esc to close".as_bytes());
        let panel = Panel::parse(&pane.agents_frame(false)).unwrap();
        assert_eq!(panel.selected, "one");
        assert_eq!(panel.rows, ["done ↑"]);
        let epoch = pane.input_epoch();
        let agent = pane.agent().unwrap();
        assert!(!pane.side_key(&agent, epoch, &panel, false));
        pane.fixture_output(b"\r\n---\r\n> input");
        assert!(!pane.side_key(&agent, epoch, &panel, true));
        assert!(Panel::parse(&pane.agents_frame(false)).is_none());
        pane.expect_input(&mut wire, &[]);
    }
    #[test]
    fn closes_with_space_waits_for_input_and_aborts_on_intervening_keys() {
        for interrupted in [false, true] {
            let (pane, mut wire) = TerminalPane::fixture_focus();
            *pane.program_name.lock().unwrap() = "claude".into();
            pane.fixture_output(
                "▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔▔\r\n  /btw one\r\n\r\n    done\r\n\r\n  Esc to close"
                    .as_bytes(),
            );
            let epoch = pane.input_epoch();
            let agent = pane.agent().unwrap();
            let target = pane.clone();
            let job = std::thread::spawn(move || {
                target.agent_action(&agent, epoch, Some("follow-up"), None)
            });
            for _ in 0..100 {
                if pane.input_epoch() != epoch {
                    break;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
            pane.expect_input(&mut wire, &[b" "]);
            if interrupted {
                pane.note_prompt_submission()
            }
            pane.fixture_output(
                "\x1b[2J\x1b[H────────────────────\r\n❯ \r\n────────────────────\x1b[2;3H"
                    .as_bytes(),
            );
            if interrupted {
                assert_eq!(job.join().unwrap(), Err(Failure::Changed));
                pane.expect_input(&mut wire, &[]);
            } else {
                assert_eq!(job.join().unwrap(), Ok(()));
                pane.expect_input(&mut wire, &[b"follow-up", b"\r"]);
            }
        }
    }
    #[test]
    fn explicit_lines_english_words_and_wide_edges() {
        assert_eq!(
            unwrap(
                &[
                    "one two three four".into(),
                    "five".into(),
                    "".into(),
                    "- item".into()
                ],
                20
            ),
            "one two three four five\n\n- item"
        );
        assert_eq!(unwrap(&["short".into(), "next".into()], 20), "short\nnext");
        assert_eq!(
            unwrap(&["一二三四五六七八九".into(), "十".into()], 20),
            "一二三四五六七八九十"
        );
    }
}
