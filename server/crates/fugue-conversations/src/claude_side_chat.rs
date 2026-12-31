//! Claude Code's side chat (`/btw`) as its terminal screen shows it since 2.1.354: a pane with an
//! input of its own. In a terminal of some 105 columns or more it stands at the right, from the
//! screen's top down to the rule above the conversation's input box; in a narrower one it is a box
//! over that input box. It takes the keys when it opens: a prompt typed then is asked in the side
//! chat instead of the conversation, so the keys are given back first ([`leave`]).
//!
//! What its keys and buttons do (2.1.358, looked at 2026-12-28):
//! - each `/btw <question>` in the conversation's input box opens another chat; with several, the
//!   pane's head has a tab for each. Going on in one takes the pane's own input ([`focus`]);
//! - a click on ✕ closes the chat that shows, whoever has the keys, also while it answers and over a
//!   permission dialog; the chat before it shows then. So does ⌃X x with the keys in the pane;
//! - `/btw` alone hides the pane and shows it again;
//! - Esc in the pane at the right gives the keys back; in the box it hides the box;
//! - while the conversation asks for a permission, the pane does not get the keys at all.
//!
//! Its answers are in the session's log (`deck_log`, `claude_side_chats`), not read from here. Fugue
//! Agents' desktop reads the pane at the right by the same rules (`DeckClaudeSideChatPane`), for a
//! server that does not tell of side chats (`side_chats`).

use crate::ServerBridge;
use parking_lot::Mutex;
use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct SideChatPane {
    /// The latest question, when it shows: while the pane answers, not the one of an earlier exchange
    /// it was scrolled up to.
    pub question: Option<String>,
    /// Every question that shows whole, from the top.
    pub questions: Vec<String>,
    /// Nothing of the chat is scrolled out of the pane.
    pub whole: bool,
    pub answering: bool,
    /// The pane says that the question got no answer.
    pub unanswered: bool,
    /// The keys go to the pane.
    pub focused: bool,
    /// Esc gives the keys back to the conversation. Not while the pane answers: it stops the
    /// answer then.
    pub esc_leaves: bool,
    /// The chats it holds.
    pub chats: usize,
    /// Its ✕: row and column, from 0.
    pub close: (usize, usize),
    /// Its input's ❯; None where the terminal is too low to show it.
    pub input: Option<(usize, usize)>,
    /// What stands in its input, its hint left out.
    pub typed: String,
    /// The end of the last row of the conversation's own input.
    pub main: Option<(usize, usize)>,
}

/// The pane on a screen as `capture_vt` gives it.
pub fn parse(vt: &str) -> Option<SideChatPane> {
    let (rows, cursor) = cells(vt);
    let area = beside(&rows).or_else(|| boxed(&rows))?;
    read(&rows, cursor, &area)
}

/// Where the pane is: its rows and columns inside its lines, and its ✕.
struct Area {
    rows: std::ops::Range<usize>,
    columns: std::ops::Range<usize>,
    close: (usize, usize),
    /// The row that may hold the chats' tabs.
    head: usize,
}

fn at(rows: &Cells, row: usize, column: usize) -> Option<char> {
    rows.get(row).and_then(|r| r.get(column)).copied().flatten()
}

fn last_shown(row: &[Option<char>]) -> Option<usize> {
    row.iter().rposition(|c| c.is_some_and(|c| !c.is_whitespace()))
}

/// At the right: a column of │ from the first row on, whose row ends with the ✕.
fn beside(rows: &Cells) -> Option<Area> {
    let first = rows.first()?;
    let close = last_shown(first).filter(|c| first[*c] == Some('✕'))?;
    let divider = first.iter().rposition(|c| *c == Some('│'))?;
    let height = (0..rows.len()).take_while(|&r| at(rows, r, divider) == Some('│')).count();
    Some(Area { rows: 0..height, columns: divider + 1..usize::MAX, close: (0, close), head: 0 })
}

/// A box over the conversation's input box, its ✕ in the upper line: `╭──…──✕─╮`.
fn boxed(rows: &Cells) -> Option<Area> {
    let (top, right) = rows.iter().enumerate().rev().find_map(|(r, row)| {
        let right = last_shown(row).filter(|c| *c > 4 && row[*c] == Some('╮') && at(rows, r, c - 2) == Some('✕'))?;
        (at(rows, r, 0) == Some('╭')).then_some((r, right))
    })?;
    let height = rows[top + 1..].iter().take_while(|row| row.first() == Some(&Some('│'))).count();
    Some(Area { rows: top + 1..top + 1 + height, columns: 1..right, close: (top, right - 2), head: top + 1 })
}

fn read(rows: &Cells, cursor: Option<(usize, usize)>, area: &Area) -> Option<SideChatPane> {
    let beside = area.close.0 == area.head;
    let text = |r: usize, end: usize| {
        let row = &rows[r];
        let from = area.columns.start.min(row.len());
        let cells = row[from..end.clamp(from, row.len())].iter().flatten();
        cells.map(|c| if *c == '\u{a0}' { ' ' } else { *c }).collect::<String>().trim_end().to_string()
    };
    let pane: Vec<String> = area.rows.clone().map(|r| text(r, area.columns.end)).collect();
    let first = area.rows.start;
    let is_rule = |t: &String| {
        let t = t.trim();
        t.chars().count() >= 10 && t.chars().all(|c| c == '─')
    };
    let opens = |t: &String| t.trim_start().starts_with('❯');
    let is_footer = |t: &String| ["esc to ", "ctrl+x ", "/btw to hide"].iter().any(|k| t.trim_start().starts_with(k));

    // Its input, the last ❯: after a rule, before a rule or the keys it takes. A low terminal shows
    // it without the rules, or not at all; the last ❯ is a question's then, its answer after it.
    let last = pane.iter().rposition(opens);
    let end = last.map_or(pane.len(), |i| pane[i..].iter().position(|t| is_rule(t) || is_footer(t)).map_or(pane.len(), |n| i + n));
    let input = last.filter(|&i| beside || i + 1 == end || i > 0 && is_rule(&pane[i - 1]));
    if beside && input.is_none() {
        return None;
    }
    let typed = input.map_or(String::new(), |i| {
        let rows = pane[i..end].iter().map(|t| t.trim().trim_start_matches('❯').trim_end_matches('⏎').trim());
        let typed = rows.collect::<Vec<_>>().join("\n").trim().to_string();
        if typed == HINT { String::new() } else { typed }
    });
    let mut bottom = input.unwrap_or(pane.len());
    if bottom > 0 && is_rule(&pane[bottom - 1]) {
        bottom -= 1;
    }

    // The chats' tabs, two columns in, when there are several.
    let head = area.head - first;
    let tabs = pane.get(head).map(|t| if beside { text(area.head, area.close.1) } else { t.clone() }).unwrap_or_default();
    let is_head = if beside { !tabs.trim().is_empty() } else { tabs.starts_with("  ") && !tabs.starts_with("   ") && head < bottom };
    let chats = if is_head { tabs.split("  ").filter(|t| !t.trim().is_empty()).count() } else { 1 };
    let top = if beside || is_head { head + 1 } else { head };

    // The exchanges, up to the ✕'s column where the pane is at the right: one with more than it can
    // show has its scroll bar there (↑ │ ↓), on blank rows too.
    let edge = if beside { area.close.1 } else { area.columns.end };
    let mut shown: Vec<String> = (top.min(bottom)..bottom).map(|r| text(first + r, edge)).collect();
    while shown.last().is_some_and(String::is_empty) {
        shown.pop();
    }
    // " ↑ 83 more · ↓ 30 more"
    let more = shown.last().filter(|t| t.ends_with(" more") && ["↑ ", "↓ "].iter().any(|k| t.trim_start().starts_with(k))).cloned();
    if more.is_some() {
        shown.pop();
    }
    let more_below = more.as_ref().is_some_and(|t| t.contains("↓ "));
    let mut questions = Vec::new();
    let mut after = 0;
    let mut row = 0;
    while row < shown.len() {
        if !opens(&shown[row]) {
            row += 1;
            continue;
        }
        let end = shown[row..].iter().position(String::is_empty).map_or(shown.len(), |n| row + n);
        let asked = shown[row..end].iter().map(|t| t.trim()).collect::<Vec<_>>().join(" ");
        let asked = asked.trim_start_matches('❯').trim().to_string();
        // One cut where the pane ends is not known whole.
        if !asked.is_empty() && !(more_below && end == shown.len()) {
            questions.push(asked);
        }
        (row, after) = (end, end);
    }
    let after = &shown[after..];

    let keys = pane[if input.is_some() { end } else { pane.len() }..].join(" ");
    let stops = keys.contains("esc to stop");
    let esc_leaves = keys.contains("esc to go back");
    let inside = cursor.is_some_and(|(row, column)| area.rows.contains(&row) && area.columns.contains(&column));
    let answering = stops || after.iter().any(|t| t.ends_with("Answering…") || t.ends_with("Waiting…"));
    Some(SideChatPane {
        question: questions.last().filter(|_| !(answering && more_below)).cloned(),
        whole: more.is_none() && input.is_some() && !questions.is_empty(),
        questions,
        answering,
        unanswered: after.iter().any(|t| t.contains("No answer yet") || t.contains("No answer. Ask again")),
        focused: !keys.contains("to type here") && (inside || stops || esc_leaves),
        esc_leaves,
        chats,
        close: area.close,
        main: main_input(rows, area.rows.end),
        input: input.map(|i| (first + i, area.columns.start + pane[i].chars().position(|c| c == '❯').unwrap_or(0))),
        typed,
    })
}

/// The conversation's input stands between two rules under the pane.
fn main_input(rows: &Cells, from: usize) -> Option<(usize, usize)> {
    let is_rule = |r: &usize| (0..5).all(|c| at(rows, *r, c) == Some('─'));
    let top = (from..rows.len()).find(is_rule)?;
    let bottom = (top + 2..rows.len()).find(is_rule)?;
    Some((bottom - 1, last_shown(&rows[top])?))
}

/// What its empty input shows.
const HINT: &str = "Ask a side question";

pub(crate) fn shown(bridge: &dyn ServerBridge, block_id: &str) -> Option<SideChatPane> {
    bridge.capture_vt(block_id).ok().and_then(|vt| parse(&String::from_utf8_lossy(&vt)))
}

/// Before text is typed for the conversation of the Claude Code in `block_id`: gives the keys back
/// to it when its side chat has them. With a click on its input, at the end, where the cursor of a
/// draft stays. Without a mouse with ⌃X Tab, which goes on to the next chat first when there are
/// several, or Esc, where the pane says that it goes back (once: a second one, should the screen lag,
/// would interrupt the turn); that hides the pane in a narrow terminal. An error when the side chat
/// still has them; nothing is to be typed then. Blocking.
pub fn leave(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<()> {
    let inside = || shown(bridge, block_id).filter(|p| p.focused);
    for way in 0..3 {
        let Some(pane) = inside() else { return Ok(()) };
        match way {
            0 => {
                let Some((row, column)) = pane.main else { continue };
                if !click(bridge, block_id, row, column)? {
                    continue;
                }
            }
            1 if pane.chats == 1 || !pane.esc_leaves => type_keys(bridge, block_id, NEXT_PANEL)?,
            2 if pane.esc_leaves => type_keys(bridge, block_id, &[b"\x1b"])?,
            _ => continue,
        }
        if wait(Duration::from_millis(1200), || inside().is_none()) {
            return Ok(());
        }
    }
    anyhow::bail!("Claude Code's /btw side chat has the keyboard and did not give it back; nothing was sent")
}

const NEXT_PANEL: &[&[u8]] = &[b"\x18", b"\t"];

/// Gives the keys to the pane's input, with a click on it, or ⌃X Tab in a terminal without a mouse.
/// False when it did not get them: nothing is to be typed then. Blocking.
pub(crate) fn focus(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<bool> {
    for _ in 0..2 {
        let Some(pane) = shown(bridge, block_id) else { return Ok(false) };
        if pane.focused {
            return Ok(true);
        }
        let Some((row, column)) = pane.input else { return Ok(false) };
        if !click(bridge, block_id, row, column + 2)? {
            type_keys(bridge, block_id, NEXT_PANEL)?;
        }
        if wait(Duration::from_millis(1200), || shown(bridge, block_id).is_some_and(|p| p.focused)) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Closes the chat that the pane shows, as its ✕ does. False when it still shows. Blocking.
pub(crate) fn close(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<bool> {
    let Some(pane) = shown(bridge, block_id) else { return Ok(true) };
    if !click(bridge, block_id, pane.close.0, pane.close.1)? {
        if !focus(bridge, block_id)? {
            return Ok(false);
        }
        type_keys(bridge, block_id, &[b"\x18", b"x"])?;
    }
    // Not told by its text: an answer goes on moving it.
    Ok(wait(Duration::from_millis(2000), || shown(bridge, block_id).is_none_or(|now| now.chats < pane.chats)))
}

fn type_keys(bridge: &dyn ServerBridge, block_id: &str, keys: &[&[u8]]) -> anyhow::Result<()> {
    for key in keys {
        bridge.write_block(block_id, key)?;
        std::thread::sleep(Duration::from_millis(40));
    }
    Ok(())
}

/// A click at `row`, `column` (from 0), when the program takes the mouse. False without a click: to
/// one that does not, it would be text.
pub(crate) fn click(bridge: &dyn ServerBridge, block_id: &str, row: usize, column: usize) -> anyhow::Result<bool> {
    let vt = bridge.capture_vt(block_id).unwrap_or_default();
    let on = |mode: &str| {
        let set = format!("\x1b[?{mode}h");
        vt.windows(set.len()).any(|w| w == set.as_bytes())
    };
    if !on("1006") || !["1000", "1002", "1003"].iter().any(|m| on(m)) {
        return Ok(false);
    }
    // Two at one place in quick succession are a double click, which Claude Code's ✕ does not take.
    const APART: Duration = Duration::from_millis(700);
    static LAST: OnceLock<Mutex<HashMap<String, (usize, usize, Instant)>>> = OnceLock::new();
    let last = || {
        let mut last = LAST.get_or_init(Default::default).lock();
        last.retain(|_, (.., at)| at.elapsed() < APART);
        last
    };
    let before = last().get(block_id).filter(|(r, c, _)| (*r, *c) == (row, column)).map(|(.., at)| *at);
    if let Some(left) = before.and_then(|at| APART.checked_sub(at.elapsed())) {
        std::thread::sleep(left);
    }
    last().insert(block_id.to_string(), (row, column, Instant::now()));
    let (row, column) = (row + 1, column + 1);
    bridge.write_block(block_id, format!("\x1b[<0;{column};{row}M\x1b[<0;{column};{row}m").as_bytes())?;
    Ok(true)
}

/// Whether `ok` came true within `limit`; asked every 60 ms.
pub(crate) fn wait(limit: Duration, mut ok: impl FnMut() -> bool) -> bool {
    let started = Instant::now();
    loop {
        if ok() {
            return true;
        }
        if started.elapsed() >= limit {
            return false;
        }
        std::thread::sleep(Duration::from_millis(60));
    }
}

pub(crate) type Cells = Vec<Vec<Option<char>>>;

/// The screen's cells, None for the second half of a wide character, and the closing cursor
/// position: what `format_vt` uses is read (cursor forward, row breaks, the cursor's place).
pub(crate) fn cells(vt: &str) -> (Cells, Option<(usize, usize)>) {
    let mut rows: Cells = vec![Vec::new()];
    let mut cursor = None;
    let mut chars = vt.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\u{1b}' => match chars.next() {
                Some('[') => {
                    let mut params = String::new();
                    let mut last = None;
                    for c in chars.by_ref() {
                        if ('\u{40}'..='\u{7e}').contains(&c) {
                            last = Some(c);
                            break;
                        }
                        params.push(c);
                    }
                    match last {
                        Some('C') => {
                            let n = params.parse::<usize>().unwrap_or(1).clamp(1, 1000);
                            rows.last_mut().expect("a row").extend(std::iter::repeat(Some(' ')).take(n));
                        }
                        Some('H') => {
                            let mut at = params.split(';').map(|n| n.parse::<usize>().unwrap_or(1).max(1) - 1);
                            cursor = Some((at.next().unwrap_or(0), at.next().unwrap_or(0)));
                        }
                        _ => {}
                    }
                }
                Some(']') => {
                    // OSC: up to BEL or ST.
                    while let Some(c) = chars.next() {
                        if c == '\u{7}' || (c == '\u{1b}' && chars.next_if_eq(&'\\').is_some()) {
                            break;
                        }
                    }
                }
                Some('(' | ')' | '*' | '+') => {
                    chars.next();
                }
                _ => {}
            },
            '\n' => rows.push(Vec::new()),
            c if c.is_control() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{fe00}'..='\u{fe0f}' | '\u{300}'..='\u{36f}') => {}
            c => {
                let row = rows.last_mut().expect("a row");
                row.push(Some(c));
                if is_wide(c) {
                    row.push(None);
                }
            }
        }
    }
    (rows, cursor)
}

/// Two columns: East Asian wide characters and emoji (`DeckVTScreen.width`).
pub(crate) fn is_wide(c: char) -> bool {
    matches!(c as u32,
        0x1100..=0x115F | 0x2E80..=0x303E | 0x3041..=0x33FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xA000..=0xA4CF
        | 0xAC00..=0xD7A3 | 0xF900..=0xFAFF | 0xFE30..=0xFE4F | 0xFF00..=0xFF60 | 0xFFE0..=0xFFE6
        | 0x1F300..=0x1F64F | 0x1F680..=0x1F6FF | 0x1F900..=0x1F9FF | 0x20000..=0x3FFFD
        | 0x231A..=0x231B | 0x23E9..=0x23EC | 0x25FD..=0x25FE | 0x2614..=0x2615 | 0x26A1 | 0x2705 | 0x2728 | 0x274C | 0x2753..=0x2755 | 0x2757 | 0x2B50)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A screen 90 wide, the side chat's pane at column 50, as Claude Code 2.1.354 draws it.
    pub(crate) fn screen(pane: &[&str], footer: &str, cursor: &str) -> String {
        let left = ["Hello there", "⏺ 你好，这是回答", "", "  a longer reply of the conversation"];
        let widths = [11, 16, 0, 36];
        let rule = "─".repeat(39);
        let close = format!("{}✕", " ".repeat(37));
        let mut side = vec![close.as_str()];
        side.extend(pane);
        side.extend(["", &rule, " ❯ Ask a side question ⏎", &rule, footer, ""]);
        let mut rows: Vec<String> = side
            .iter()
            .enumerate()
            .map(|(i, text)| format!("{}\x1b[{}C\x1b[48;2;245;245;245m│{text}\x1b[0m", left.get(i).unwrap_or(&""), 50 - widths.get(i).unwrap_or(&0)))
            .collect();
        let main = "─".repeat(90);
        rows.extend([main.clone(), "❯ ".into(), main, "  status".into()]);
        format!("{}\x1b[{cursor}H", rows.join("\r\n"))
    }

    pub(crate) fn answered(focused: bool) -> String {
        if focused {
            screen(&["", " ❯ why?", "", " ⏺ Because."], "   esc to go back · ctrl+x c to copy", "8;55")
        } else {
            screen(&["", " ❯ why?", "", " ⏺ Because."], "   ctrl+x tab to type here · /btw to hide", "12;3")
        }
    }

    #[test]
    fn the_pane_is_read_with_who_has_the_keys() {
        let vt = screen(
            &["", " ❯ an older question", "", " ⏺ older", "", " ❯ what does this", "   project do?", "", " ⏺ It draws │ and ✕."],
            "   esc to go back · ctrl+x c/f/s to copy/fork/send",
            "13;55",
        );
        assert_eq!(
            parse(&vt),
            Some(SideChatPane {
                question: Some("what does this project do?".into()),
                questions: vec!["an older question".into(), "what does this project do?".into()],
                whole: true,
                focused: true,
                esc_leaves: true,
                chats: 1,
                close: (0, 88),
                input: Some((12, 52)),
                main: Some((17, 89)),
                ..SideChatPane::default()
            })
        );
        let answering = parse(&screen(&["", " ❯ why?", "", " ✻ Answering…"], "   esc to stop", "9;55")).unwrap();
        assert!(answering.answering && answering.focused && !answering.esc_leaves);
        let away = parse(&answered(false)).unwrap();
        assert!(!away.focused && !away.answering && !away.esc_leaves);
        assert!(parse(&screen(&["", " ❯ why?", "", " No answer. Ask again to retry."], "   esc to go back", "9;55")).unwrap().unanswered);
        assert_eq!(parse("a │ b ✕\r\nplain\r\n❯ \x1b[3;3H"), None);
        assert_eq!(parse(""), None);
    }

    /// `rows` with the scroll bar of a pane that holds more than it shows, in the ✕'s column.
    fn barred(rows: &[&str]) -> Vec<String> {
        let bar = |i: usize| if i == 0 { '↑' } else if i + 1 == rows.len() { '↓' } else { '│' };
        let columns = |t: &str| t.chars().map(|c| 1 + usize::from(is_wide(c))).sum::<usize>();
        rows.iter().enumerate().map(|(i, t)| format!("{t}{}{} ", " ".repeat(37 - columns(t)), bar(i))).collect()
    }

    /// A screen 60 wide, the side chat in a box over the conversation's input, as 2.1.358 draws it.
    fn boxed(rows: &[&str], cursor: &str) -> String {
        let mut out = vec!["⏺ an answer".to_string(), String::new(), format!("╭{}✕─╮", "─".repeat(56))];
        out.extend(rows.iter().map(|r| format!("│{r:<58}│")));
        let rule = "─".repeat(60);
        out.extend([format!("╰{}╯", "─".repeat(58)), String::new(), rule.clone(), "❯ a draft".into(), "  of two rows".into(), rule, "  status".into()]);
        format!("{}\x1b[{cursor}H", out.join("\r\n"))
    }

    #[test]
    fn the_box_of_a_narrow_terminal_is_read() {
        let rule = format!(" {} ", "─".repeat(56));
        let away = "   ctrl+x tab to type here · /btw to hide";
        let whole = parse(&boxed(&["  A tab   • Another tab", " ❯ why?", "", " ⏺ So.", &rule, " ❯ Ask a side question", away], "13;10")).unwrap();
        assert_eq!((whole.questions.as_slice(), whole.whole, whole.chats, whole.focused), (&["why?".to_string()][..], true, 2, false));
        assert_eq!((whole.close, whole.input, whole.main), ((2, 57), Some((8, 2)), Some((14, 59))));
        let typed = parse(&boxed(&[" ❯ why?", "", " ⏺ So.", &rule, " ❯ one", "   two ⏎", "   esc to go back · ctrl+x c to copy"], "9;7")).unwrap();
        assert_eq!((typed.typed.as_str(), typed.focused, typed.chats, typed.esc_leaves), ("one\ntwo", true, 1, true));
        // Of a low terminal's: without the rule and the keys, then without its input.
        let low = parse(&boxed(&[" ❯ why?", "", " ⏺ So.", " ↑ 7 more", &rule, " ❯ Ask a side question"], "12;10")).unwrap();
        assert_eq!((low.whole, low.input.is_some()), (false, true));
        let lower = parse(&boxed(&[" ❯ why?", "", " ⏺ So."], "9;10")).unwrap();
        assert_eq!((lower.questions.len(), lower.input), (1, None), "the question is not its input");
        let lowest = parse(&boxed(&["  A tab   Another tab"], "7;10")).unwrap();
        assert_eq!((lowest.questions.len(), lowest.input, lowest.chats), (0, None, 2));
        assert_eq!(parse("╭──────────────╮\r\n│ a table      │\r\n╰──────────────╯\x1b[1;1H"), None);
    }

    #[test]
    fn a_scroll_bar_is_not_read_as_text() {
        let read = |rows: &[&str], more: &str, footer: &str| {
            let mut pane = barred(rows);
            pane.push(more.into());
            parse(&screen(&pane.iter().map(String::as_str).collect::<Vec<_>>(), footer, "13;55")).unwrap()
        };
        let asked = ["   an older answer", "", " ❯ 这个 key 是", "   what for?", "", " ✻ Answering…"];
        let pane = read(&asked, " ↑ 48 more", "   ctrl+x tab to type here · /btw to hide");
        assert_eq!(pane.question.as_deref(), Some("这个 key 是 what for?"));
        assert!(pane.answering);

        // Scrolled up while it answers: what shows is an earlier exchange.
        let earlier = [" ❯ an older question", "", " ⏺ older"];
        assert_eq!(read(&earlier, " ↑ 8 more · ↓ 30 more", "   esc to stop").question, None);
        assert_eq!(read(&earlier, " ↑ 8 more · ↓ 30 more", "   esc to go back").question.as_deref(), Some("an older question"));
    }
}
