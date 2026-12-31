//! What an agent's terminal shows besides its conversation, and what is typed there: the text in
//! the agent's input box ([`read_input_box`], emptied by [`empty_box`]), and what the agent waits on
//! with choices of its own ([`gate`]: folder trust, an update, a permission, a dialog).
//!
//! Read from the screen as the server formats it (`capture_vt`), which tells typed text from the
//! agents' faint placeholders and suggestions ([`vt_rows`]).

use fugue_agents::screen::{agy as agy_screen, claude as claude_screen, interstitial, permission, screen_lines};
use fugue_protocol::BlockSnapshot;
use serde_json::{json, Value};
use std::time::Duration;

/// The agent that runs in the block, by its `agent.launch` id.
pub fn agent_id(block: &BlockSnapshot) -> String {
    let agent = block.agent.as_deref().unwrap_or("").to_ascii_lowercase();
    let program = block.program_name.to_ascii_lowercase();
    let known = ["claude", "codex", "traex", "agy", "cursor", "grok", "gemini"];
    for id in known {
        if agent.contains(id) || program.contains(id) {
            return id.to_string();
        }
    }
    if agent.contains("trae") || program.contains("trae") {
        return "traex".into();
    }
    if agent.contains("antigravity") {
        return "agy".into();
    }
    agent
}

// MARK: - The input box

/// The text in the agent's input box: Claude Code's `>` / `❯` row between its rules, Codex's `›`.
pub fn input_text(screen: &str) -> Option<String> {
    let lines: Vec<&str> = screen.lines().collect();
    let tail = &lines[lines.len().saturating_sub(20)..];
    let start = tail.iter().rposition(|l| opens_box(l))?;
    let ends = |line: &str| line.trim_start().starts_with(['─', '╰']);
    // A blank row inside a closed box is a blank line of the text.
    let closed = tail[start + 1..].iter().any(|l| ends(l));
    let mut text = Vec::new();
    for (i, line) in tail[start..].iter().enumerate() {
        let t = line.trim().trim_matches('│').trim();
        if i > 0 && ((t.is_empty() && !closed) || ends(line)) {
            break;
        }
        let t = if i == 0 { t.trim_start_matches(['>', '❯', '›']).trim() } else { t };
        text.push(t.to_string());
    }
    Some(text.join("\n").trim().to_string())
}

/// A row that opens the agent's input box: `>` / `❯` (Claude Code) or `›` (Codex) at its start.
fn opens_box(line: &str) -> bool {
    let t = line.trim_start().trim_start_matches('│').trim_start();
    t.starts_with('>') || t.starts_with('❯') || t.starts_with('›')
}

/// The text in Claude Code's input box on a screen as `capture_vt` gives it: the rows between the
/// last two rules, without its suggestion. A long text scrolls in the box: `❯` is off it then and
/// the upper rule says how much ("─── ↑ 45 more ───"). None when no box shows (a dialog).
pub fn claude_box_text(vt: &str) -> Option<String> {
    claude_box(vt).map(|shown| shown.text)
}

pub struct ClaudeBox {
    pub text: String,
    /// Rows of the text are scrolled out above it.
    pub scrolled: bool,
    /// Nothing shows in it, not even a hint of Claude Code's own.
    pub blank: bool,
    /// The screen's rows between its rules.
    pub rows: std::ops::Range<usize>,
}

pub fn claude_box(vt: &str) -> Option<ClaudeBox> {
    let (full, typed) = vt_rows(vt);
    let rows: Vec<&str> = full.lines().collect();
    let rule = |row: &str, least: usize| row.chars().take_while(|c| *c == '─').count() >= least;
    let bottom = rows.iter().rposition(|r| rule(r, 10))?;
    let top = rows[..bottom].iter().rposition(|r| rule(r, 3))?;
    if !(rows.get(top + 1)?.trim_start().starts_with('❯') || rows[top].contains('↑')) {
        return None;
    }
    let inside: Vec<&str> = typed.lines().skip(top + 1).take(bottom - top - 1).collect();
    let text = |rows: &[&str]| rows.join("\n").trim_start().trim_start_matches('❯').trim().to_string();
    let (blank, scrolled) = (text(&rows[top + 1..bottom]).is_empty(), rows[top].contains('↑'));
    Some(ClaudeBox { text: text(&inside), scrolled, blank, rows: top + 1..bottom })
}

/// Whether a terminal draws `c` two columns wide (`DeckVTScreen.width`).
fn wide(c: char) -> bool {
    matches!(c as u32, 0x1100..=0x115F | 0x2E80..=0x303E | 0x3041..=0x33FF | 0x3400..=0x4DBF | 0x4E00..=0x9FFF | 0xA000..=0xA4CF
        | 0xAC00..=0xD7A3 | 0xF900..=0xFAFF | 0xFE30..=0xFE4F | 0xFF00..=0xFF60 | 0xFFE0..=0xFFE6 | 0x1F300..=0x1F64F
        | 0x1F900..=0x1F9FF | 0x20000..=0x3FFFD)
}

/// `typed` with the rows of the agent's input box cut to the box's own width: the length of the
/// rule above it. Codex beside its side view draws the box in the left part of the screen (the
/// rule and the box end at a `│`), and the box's rows hold the view's text after it.
pub fn within_box(full: &str, typed: &str) -> String {
    let rows: Vec<&str> = full.lines().collect();
    let from = rows.len().saturating_sub(20);
    let Some(at) = rows[from..].iter().rposition(|l| opens_box(l)).map(|i| i + from).filter(|at| *at > 0) else {
        return typed.to_string();
    };
    let width = rows[at - 1].chars().take_while(|c| *c == '─').count();
    if width < 10 {
        return typed.to_string();
    }
    let cut = |line: &str| {
        let mut columns = 0;
        line.chars().take_while(|c| { columns += if wide(*c) { 2 } else { 1 }; columns <= width }).collect::<String>()
    };
    typed.lines().enumerate().map(|(i, l)| if i >= at { cut(l) } else { l.to_string() }).collect::<Vec<_>>().join("\n")
}

/// The screen's rows as `full` (everything on it) and `typed` (what the agents draw faint left
/// blank), from the VT text the server formats a screen as (`capture_vt`, `block.format` `vt`).
///
/// The agents draw their placeholder ("Ask Codex to do anything", "Try …", "Plan, search, build
/// anything") and their suggestions faint and what was typed plain; plain text cannot tell the
/// two apart, and a placeholder read as input is never emptied (Deck: `DeckTerminalInputBox`).
/// A faint run that holds a paste or image token ("[Pasted text #1 +30 lines]", "[Image #1]",
/// faint in Cursor CLI) is input and stays.
///
/// Newer Claude Code draws its suggestion in a plain grey instead (2.1.354 in its light theme);
/// as in Deck, grey text after the cursor in a `❯` / `›` box is not typed either, nor in
/// Antigravity's `>` box: read as input, it could not be emptied, and every message from the page
/// was refused (2026-12-23).
///
/// Only what that format uses is read: SGR, cursor forward, its row breaks and the closing cursor
/// position (counted from the first row: `capture_vt` gives the screen without its scrollback).
pub fn vt_rows(vt: &str) -> (String, String) {
    let mut rows: Vec<Vec<(char, bool, bool)>> = vec![Vec::new()];
    let (mut faint, mut grey) = (false, false);
    let mut cursor: Option<(usize, usize)> = None;
    let chars: Vec<char> = vt.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        match c {
            '\u{1b}' => {
                match chars.get(i + 1) {
                    Some('[') => {
                        let mut j = i + 2;
                        while j < chars.len() && !('\u{40}'..='\u{7e}').contains(&chars[j]) {
                            j += 1;
                        }
                        let Some(&last) = chars.get(j) else { break };
                        let params: String = chars[i + 2..j].iter().collect();
                        let private = params.starts_with(['?', '<', '=', '>']);
                        if !private && last == 'm' {
                            // A colour's own numbers (38;5;n, 38;2;r;g;b) are not attributes.
                            let numbers: Vec<Option<u32>> = params.split(';').map(|n| n.parse().ok()).collect();
                            let mut k = 0;
                            while k < numbers.len().max(1) {
                                match numbers.get(k).copied().flatten().unwrap_or(if params.is_empty() { 0 } else { u32::MAX }) {
                                    0 => (faint, grey) = (false, false),
                                    22 => faint = false,
                                    2 => faint = true,
                                    90 => grey = true,
                                    30..=37 | 39 | 91..=97 => grey = false,
                                    p @ (38 | 48 | 58) => {
                                        let at = |n: usize| numbers.get(k + n).copied().flatten();
                                        let (mode, color) = (at(1), (at(2), at(3), at(4)));
                                        if p == 38 {
                                            grey = match (mode, color) {
                                                (Some(5), (Some(n), ..)) => matches!(n, 8 | 59 | 102 | 145 | 240..=249),
                                                (Some(2), (Some(r), Some(g), Some(b))) => mid_grey(r, g, b),
                                                _ => grey,
                                            };
                                        }
                                        k += match mode {
                                            Some(5) => 2,
                                            Some(2) => 4,
                                            _ => 0,
                                        };
                                    }
                                    _ => {}
                                }
                                k += 1;
                            }
                        } else if !private && last == 'C' {
                            let n = params.parse::<usize>().unwrap_or(1).clamp(1, 1000);
                            let row = rows.last_mut().expect("a row");
                            row.extend(std::iter::repeat((' ', false, false)).take(n));
                        } else if !private && last == 'H' {
                            let mut at = params.split(';').map(|n| n.parse::<usize>().unwrap_or(1).max(1) - 1);
                            cursor = Some((at.next().unwrap_or(0), at.next().unwrap_or(0)));
                        }
                        i = j + 1;
                    }
                    Some(']') => {
                        // OSC: up to BEL or ST.
                        let mut j = i + 2;
                        while j < chars.len() && chars[j] != '\u{7}' && !(chars[j] == '\u{1b}' && chars.get(j + 1) == Some(&'\\')) {
                            j += 1;
                        }
                        i = if chars.get(j) == Some(&'\u{7}') { j + 1 } else { j + 2 };
                    }
                    Some('(' | ')' | '*' | '+') => i += 3,
                    _ => i += 2,
                }
            }
            '\n' => {
                rows.push(Vec::new());
                i += 1;
            }
            c if c.is_control() => i += 1,
            c => {
                rows.last_mut().expect("a row").push((c, faint, grey));
                i += 1;
            }
        }
    }
    let token = |run: &str| ["[Pasted text ", "[Pasted Content ", "[Image "].iter().any(|t| run.contains(t));
    let opened_by = |marks: &[char]| rows.iter().rposition(|row| row.iter().map(|c| c.0).find(|c| !c.is_whitespace()).is_some_and(|c| marks.contains(&c)));
    let box_row = opened_by(&['❯', '›']).or_else(|| opened_by(&['>']));
    let after = cursor.filter(|(row, _)| box_row.is_some_and(|at| *row >= at));
    let (mut full, mut typed) = (Vec::new(), Vec::new());
    for (index, row) in rows.iter().enumerate() {
        full.push(row.iter().map(|c| c.0).collect::<String>());
        // What the agent draws beside the input: faint, or grey after the cursor.
        let mut column = 0;
        let row: Vec<(char, bool)> = row
            .iter()
            .map(|&(c, faint, grey)| {
                let hint = grey && c != '─' && after.is_some_and(|at| (index, column) >= at);
                column += if wide(c) { 2 } else { 1 };
                (c, faint || hint)
            })
            .collect();
        let mut line = String::new();
        let mut at = 0;
        while at < row.len() {
            let end = (at..row.len()).find(|&n| row[n].1 != row[at].1).unwrap_or(row.len());
            let run: String = row[at..end].iter().map(|(c, _)| *c).collect();
            if row[at].1 && !token(&run) {
                line.extend(std::iter::repeat(' ').take(run.chars().count()));
            } else {
                line.push_str(&run);
            }
            at = end;
        }
        typed.push(line);
    }
    (full.join("\n"), typed.join("\n"))
}

/// A grey between text colour and near black or white: the agents' hints (`DeckVTScreen.isGrey`).
fn mid_grey(r: u32, g: u32, b: u32) -> bool {
    r.max(g).max(b) - r.min(g).min(b) <= 12 && (80..=185).contains(&((r + g + b) / 3))
}

/// `vt_rows` of what the server shows of a block; both the plain screen when it gives no VT text
/// (a remote terminal). Without the empty rows under what the agent draws: a new conversation
/// does not fill the window, and an input box is looked for in the last rows.
pub fn shown_rows(vt: anyhow::Result<Vec<u8>>, plain: impl FnOnce() -> String) -> (String, String) {
    let (full, typed) = match vt {
        Ok(bytes) if !bytes.is_empty() => vt_rows(&String::from_utf8_lossy(&bytes)),
        _ => {
            let plain = plain();
            (plain.clone(), plain)
        }
    };
    let used = full.trim_end().lines().count();
    let cut = |rows: &str| rows.lines().take(used).collect::<Vec<_>>().join("\n");
    (cut(&full), cut(&typed))
}

/// A block's screen as the server shows it (`vt_rows`' `full`), and the text typed in the agent's
/// input box there (`input_text` of `typed_screen`; None when no input box shows).
pub fn read_input_box(bridge: &dyn crate::ServerBridge, block_id: &str) -> (String, Option<String>) {
    let (full, typed) = shown_rows(bridge.capture_vt(block_id), || bridge.capture_viewport(block_id, false).unwrap_or_default());
    let typed = input_text(&within_box(&full, &typed));
    (full, typed)
}

/// Claude Code holds prompts typed while it works: "Press up to edit queued messages".
pub fn queue_shown(screen: &str) -> bool {
    // Without its spaces: a narrow window wraps it.
    let flat = crate::agent_input::flat(screen).to_lowercase();
    flat.contains("pressuptoeditqueuedmessages") || flat.contains("entertosendthemnow")
}

/// Placeholders Cursor shows in an empty input box (faint on screen, plain here).
const CURSOR_PLACEHOLDERS: &[&str] = &["plan, search, build anything", "add a follow-up"];

/// What is typed in the agent's input box, from the screen's rows as `vt_rows` gives them:
/// `full` to find the box, `typed` (nothing faint: no placeholder, no suggestion) for its text.
fn box_text(full: &str, typed: &str, agent: &str) -> Option<String> {
    if agent == "cursor" {
        // Cursor draws its "→" faint too while the box is empty: found on the whole screen.
        let rows: Vec<&str> = full.lines().collect();
        let at = rows.iter().rposition(|l| l.trim_start().trim_start_matches('│').trim_start().starts_with('→')).filter(|at| rows.len() - at <= 20)?;
        let line = typed.lines().nth(at).unwrap_or("").trim().trim_matches('│').trim();
        if full != typed && !line.starts_with('→') {
            // A faint marker: the box is empty (its own cursor is drawn on the placeholder's
            // first letter, not faint). A placeholder that asks for an answer ("Waiting for
            // decision (y/n/p)...", "Answer questions (Enter to select/next, Esc to skip)") is a
            // question, not the input: a key typed there answers it.
            let asks = ["(y/n", "Enter to", "Esc to"].iter().any(|q| rows[at].contains(q));
            return if asks { None } else { Some(String::new()) };
        }
        let t = cursor_bar_text(typed, at);
        return Some(if CURSOR_PLACEHOLDERS.iter().any(|p| t.to_lowercase().starts_with(p)) { String::new() } else { t });
    }
    input_text(&within_box(full, typed))
}

/// The text in Cursor's prompt bar, opened by the "→" in row `at`: a long one goes on in rows four
/// columns in, over the status rows at two.
pub fn cursor_bar_text(typed: &str, at: usize) -> String {
    let mut rows = typed.lines().skip(at);
    let first = rows.next().unwrap_or("").trim().trim_matches('│').trim().trim_start_matches('→').trim();
    let first = first.strip_suffix("ctrl+c to stop").unwrap_or(first).trim_end();
    let more = rows.take_while(|row| row.trim().is_empty() || row.starts_with("    ")).map(str::trim);
    std::iter::once(first).chain(more).collect::<Vec<_>>().join("\n").trim().to_string()
}

/// What is typed in the agent's input box now; None when no box shows. As [`read_input_box`], and
/// Cursor's bar and placeholders too.
pub fn shown_box(bridge: &dyn crate::ServerBridge, id: &str, agent: &str) -> Option<String> {
    let (full, typed) = shown_rows(bridge.capture_vt(id), || bridge.capture_viewport(id, false).unwrap_or_default());
    box_text(&full, &typed, agent)
}

/// The writes that empty an input box showing `text`: Backspaces, for the cursor at its end; when
/// those left something, also from a cursor further back (`DeckStore.clearingKeys`): to the
/// line's end (⌃E), Backspaces, then Delete for what follows on later lines.
fn clearing_keys(text: &str, at_end: bool) -> Vec<Vec<u8>> {
    let count = text.chars().count() + 8;
    let back = vec![0x7fu8; count];
    if at_end {
        return vec![back];
    }
    vec![b"\x05".to_vec(), back, b"\x1b[3~".repeat(count)]
}

/// The agent's input box holds text that could not be taken out of it.
#[derive(Debug)]
pub struct InputBoxHeld;

impl std::fmt::Display for InputBoxHeld {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the terminal's input box holds unsent text")
    }
}

impl std::error::Error for InputBoxHeld {}

/// Empties the agent's input box, so that a prompt typed next stands there alone. False: there is
/// none to read (another agent, a dialog in its place). Err: [`InputBoxHeld`], or the terminal
/// took no keys.
pub fn empty_box(bridge: &dyn crate::ServerBridge, block: &BlockSnapshot) -> anyhow::Result<bool> {
    let agent = agent_id(block);
    if !matches!(agent.as_str(), "claude" | "codex" | "traex" | "cursor" | "agy") {
        return Ok(false);
    }
    let id = block.block_id.as_str();
    let screen = || bridge.capture_viewport(id, false).unwrap_or_default();
    // Waits while an interrupted prompt is deleted (`interrupt`), and lets go at once: the prompt
    // sent next takes this lock itself.
    drop(bridge.last_prompt(id).as_ref().map(|last| last.typing.read()));
    let text = screen();
    if gate(&text, &agent).is_some() {
        return Ok(false);
    }
    // A side chat or side question has the keys: they go back to the conversation, whose box is
    // emptied.
    if let Err(err) = crate::agent_input::leave_side_chat(bridge, id) {
        tracing::warn!(block = %id, error = %err, "the input box was not emptied");
        return Err(InputBoxHeld.into());
    }
    if agent == "agy" {
        return crate::typed_queue::empty_agy_box(bridge, id).map_err(|_| InputBoxHeld.into());
    }
    let shown_box = || shown_box(bridge, id, &agent);
    // No input box on screen (a dialog, or the agent's own screen): nothing to clear here.
    let Some(mut current) = shown_box() else { return Ok(false) };
    // Whether the box shows empty within half a second, and what it shows else.
    let emptied = |current: &mut String| {
        for _ in 0..6 {
            std::thread::sleep(Duration::from_millis(80));
            *current = shown_box().unwrap_or_default();
            if current.is_empty() {
                return true;
            }
        }
        false
    };
    let mut probed = false;
    for round in 0..3 {
        if current.is_empty() {
            return Ok(true);
        }
        let before = current.clone();
        for keys in clearing_keys(&current, round == 0) {
            bridge.write_block(id, &keys)?;
            std::thread::sleep(Duration::from_millis(60));
        }
        if emptied(&mut current) {
            return Ok(true);
        }
        // Nothing went: perhaps the agent's own suggestion, drawn as typed text. It gives way to
        // a typed space; typed text stays. The space goes again either way.
        if !probed && current == before {
            probed = true;
            bridge.write_block(id, b" ")?;
            let suggestion = emptied(&mut current);
            bridge.write_block(id, b"\x7f")?;
            if suggestion {
                return Ok(true);
            }
        }
    }
    Err(InputBoxHeld.into())
}

// MARK: - What it waits on

/// An interstitial, a Claude Code session dialog or an agent's question with its choices on `text`,
/// in Deck's terms: `kind` (`folder_trust`, `hooks_review`, `update_available`, `session_paused`,
/// `choice`, `permission`), what it says, its options with their role (`accept`, `decline`, `skip`,
/// `other`) and hotkey, the highlighted one.
pub fn gate(text: &str, agent: &str) -> Option<Value> {
    let lines = screen_lines(text);
    if agent == "agy" {
        if let Some(d) = agy_screen::permission_dialog(&lines) {
            let options: Vec<Value> = d.options.iter().map(|label| json!({"label": label, "role": "other"})).collect();
            return Some(json!({
                "kind": "choice", "heading": d.heading, "message": d.prompt,
                "options": options, "highlighted": d.highlighted,
            }));
        }
    }
    if let Some(i) = interstitial::detect(&lines) {
        let options: Vec<Value> = i
            .options
            .iter()
            .map(|o| json!({ "label": o.label, "hotkey": o.hotkey.map(|c| c.to_string()), "role": role(&o.label) }))
            .collect();
        return Some(json!({ "kind": i.detail, "message": i.message, "options": options, "highlighted": i.highlighted }));
    }
    if agent == "claude" {
        if let Some(d) = claude_screen::session_dialog(&lines) {
            let options: Vec<Value> = d.options.iter().map(|o| json!({ "label": o, "role": "other" })).collect();
            return Some(json!({
                "kind": if d.detail == "session_paused" { "session_paused" } else { "choice" },
                "heading": d.heading, "message": d.prompt, "details": d.details,
                "options": options, "highlighted": d.highlighted,
            }));
        }
    }
    let d = permission::dialog(&lines)?;
    let role = |label: &str| match label {
        l if permission::declines(l) => "decline",
        l if permission::accepts(l) => "accept",
        _ => "other",
    };
    let options: Vec<Value> = d.options.iter().map(|o| json!({ "label": o, "role": role(o) })).collect();
    Some(json!({
        "kind": if d.asks_permission { "permission" } else { "choice" },
        "heading": d.question, "message": d.about.join("\n"),
        "options": options, "highlighted": d.highlighted,
    }))
}

/// `DeckAgentInterstitial.Option.role`.
fn role(label: &str) -> &'static str {
    let l = label.to_lowercase();
    if l.starts_with("skip") {
        "skip"
    } else if l.starts_with("yes") || l == "trust and continue" || l.starts_with("trust all") || l.starts_with("trust this workspace") {
        "accept"
    } else if l.starts_with("no,") || l == "quit" || l == "open restricted" || l.starts_with("continue without trusting") {
        "decline"
    } else {
        "other"
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::codex_speed;

    #[test]
    fn claudes_box_is_read_between_its_rules() {
        let rule = "─".repeat(40);
        let on = |body: &str| claude_box_text(&format!("⏺ done\n{body}\n  ⏵⏵ auto mode on"));
        assert_eq!(on(&format!("{rule}\n❯ fix it\n  and test\n{rule}")).as_deref(), Some("fix it\n  and test"));
        assert_eq!(on(&format!("{rule}\n❯ \u{1b}[2mTry \"fix lint errors\"\u{1b}[22m\n{rule}")).as_deref(), Some(""), "a suggestion");
        assert_eq!(on(&format!("─── ↑ 45 more ──────\n  line 46\n  line 47\n{rule}")).as_deref(), Some("line 46\n  line 47"));
        // A dialog: one rule over it, the conversation above.
        assert_eq!(on(&format!("❯ fix it\n{rule}\n Trust this folder?\n ❯ No, exit")), None);
    }

    #[test]
    fn input_text_reads_the_agents_input_box() {
        let screen = "answer\n╭────────╮\n│ > fix the build │\n│   and test      │\n╰────────╯\n  ? for shortcuts";
        assert_eq!(input_text(screen).as_deref(), Some("fix the build\nand test"));
        assert_eq!(input_text("──────\n❯ \n──────\n  bypass permissions on").as_deref(), Some(""));
        assert_eq!(input_text("──────\n❯ first\n\n  second\n\n──────\n  status").as_deref(), Some("first\n\nsecond"), "a blank line in a closed box");
        assert_eq!(input_text("› first\n\n  status").as_deref(), Some("first"));
        assert_eq!(input_text("plain shell output"), None);
        assert!(queue_shown("❯ \n  Press up to edit queued messages"));
        assert!(queue_shown("❯ Press up to edit queued\n  messages"), "wrapped in a narrow window");
    }

    #[test]
    fn agy_permissions_have_six_distinct_choices_and_require_a_live_cursor() {
        let text = include_str!("../../fugue-agents/tests/fixtures/screens/agy-tool-permission.txt");
        let g = gate(text, "agy").unwrap();
        assert_eq!(g["heading"], "tool:manage_task");
        assert_eq!(g["options"].as_array().unwrap().len(), 6);
        assert_eq!(g["highlighted"], 1);
        assert!(gate(&text.replace("> 2.", "  2."), "agy").is_none());
        assert!(gate(&format!("{text}\n> new prompt"), "agy").is_none());
        assert!(gate(&text.replace("in this conversation", "in this\nconversation"), "agy").is_some());
        assert!(gate(text, "codex").is_none());
    }

    #[test]
    fn interstitials_and_dialogs_with_roles_and_keys() {
        let codex = "\n> You are in /tmp/x\n\n  Trust this folder? Codex can read, edit, and run files here.\n\n› 1. Yes, continue\n  2. No, quit\n\n  Press enter to continue\n";
        let g = gate(codex, "codex").expect("folder trust");
        assert_eq!(g["kind"], "folder_trust");
        assert_eq!(g["highlighted"], 0);
        assert_eq!(g["options"][0]["role"], "accept");
        assert_eq!(g["options"][1]["role"], "decline");
        let cursor = "Workspace Trust Required\n\nDo you trust the contents of this directory?\n\n▶ [a] Trust this workspace\n  [q] Quit\n";
        let g = gate(cursor, "cursor").expect("cursor trust");
        assert_eq!(g["options"][0]["hotkey"], "a");
        assert_eq!(g["options"][1]["hotkey"], "q");
        let update = "  ✨ Update available! 0.173.0 -> 0.174.0\n\n› 1. Update now (runs `npm i -g`)\n  2. Skip\n  3. Skip until next version\n";
        let g = gate(update, "codex").expect("update");
        assert_eq!(g["kind"], "update_available");
        assert_eq!(g["options"][1]["role"], "skip");
        assert!(gate("just a reply mentioning trust this folder?\n❯ \n", "claude").is_none());
    }

    /// What an agent asks permission for is on the card, with its own choices, whichever agent.
    #[test]
    fn permission_dialogs_say_what_is_asked() {
        macro_rules! at {
            ($name:literal) => {
                include_str!(concat!("../../fugue-agents/tests/fixtures/screens/", $name))
            };
        }
        let g = gate(at!("codex-approve-command.txt"), "codex").expect("codex");
        assert_eq!(g["kind"], "permission");
        assert_eq!(g["heading"], "Would you like to run the following command?");
        assert!(g["message"].as_str().unwrap().contains("$ make fetch"), "{g}");
        assert_eq!(g["highlighted"], 0);
        assert_eq!((&g["options"][0]["role"], &g["options"][2]["role"]), (&json!("accept"), &json!("decline")));
        for (text, agent, what) in [
            (at!("trae-approve-command.txt"), "traex", "$ git push origin demo"),
            (at!("claude-permission-dialog.txt"), "claude", "echo deck-probe > probe.txt"),
            (at!("agy-approve-command.txt"), "agy", "Requesting permission for: make deploy"),
            (at!("cursor-run-command.txt"), "cursor", "git push origin demo"),
        ] {
            let g = gate(text, agent).unwrap_or_else(|| panic!("{agent}"));
            assert_eq!(g["kind"], "permission", "{g}");
            assert!(g["message"].as_str().unwrap().contains(what), "{g}");
        }
        // The model list the user opened asks nothing.
        assert!(gate(at!("trae-model-picker.txt"), "traex").is_none());
        assert!(gate(at!("codex-model-picker.txt"), "codex").is_none());
    }

    /// A screen as the server formats it (`format_vt`): rules, the box's row, a footer, the
    /// closing cursor position and keyboard mode.
    fn vt_screen(box_row: &str) -> String {
        let rule = format!("\x1b[0m\x1b[38;2;128;128;128m{}\x1b[0m", "─".repeat(40));
        format!("\x1b]104\x07\x1b[?1049h\x1b[3g\x1b[9G\x1bH\x1b[0m\x1b[1manswer\x1b[0m\r\n{rule}\r\n{box_row}\r\n{rule}\r\n\x1b[2C\x1b[0m\x1b[38;2;246;226;183mgpt-5.5 high\x1b[0m · 62% context left\x1b[3;3H\x1b[0m\x1b[=7;1u")
    }

    #[test]
    fn a_faint_placeholder_or_suggestion_is_not_typed_text() {
        // Codex's empty box: its placeholder is faint. Plain text reads it as input.
        let (full, typed) = vt_rows(&vt_screen("\x1b[0m\x1b[1m›\x1b[0m \x1b[0m\x1b[2mAsk Codex to do anything\x1b[0m"));
        assert_eq!(input_text(&full).as_deref(), Some("Ask Codex to do anything"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some(""));
        // The footer and the rules are still read from the whole screen.
        assert_eq!(codex_speed::footer(&full).map(|f| (f.model, f.effort)), Some(("gpt-5.5".into(), "high".into())));
        // Typed text is plain; a colour's own numbers (38;2;2;2;2) do not make it faint.
        let (full, typed) = vt_rows(&vt_screen("\x1b[0m\x1b[1m›\x1b[0m fix the \x1b[38;2;2;2;2mbuild\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some("fix the build"));
        // Claude Code: typed text, then a suggestion's faint ghost text after it.
        let (full, typed) = vt_rows(&vt_screen("❯ run the\x1b[2m tests again\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the"));
        let (full, typed) = vt_rows(&vt_screen("❯\x1b[1C\x1b[2mTry \"fix lint errors\"\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some(""));
        // Newer Claude Code draws its suggestion in grey, not faint: not typed after the cursor.
        // Before it (a dimmed part of what was typed), or in the text's colour, it is.
        let grey = "\x1b[38;2;95;95;95m";
        let (full, typed) = vt_rows(&vt_screen(&format!("❯\u{a0}\x1b[0m{grey}再跑一遍测试\x1b[0m")));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some(""));
        assert!(full.contains("再跑一遍测试"));
        let (full, typed) = vt_rows(&vt_screen(&format!("❯ {grey}run\x1b[0m the tests")).replace("\x1b[3;3H", "\x1b[3;16H"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the tests"));
        let (full, typed) = vt_rows(&vt_screen("❯ \x1b[38;2;20;20;20mrun the tests\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "claude").as_deref(), Some("run the tests"));
        // Cursor CLI: the marker and the placeholder are faint while the box is empty; a paste's
        // token is faint and is input.
        let bar = |text: &str| format!("\x1b[48;5;236m \x1b[0m\r\n\x1b[48;5;236m {text}\x1b[0m\r\n\x1b[48;5;236m \x1b[0m");
        let (full, typed) = vt_rows(&bar("\x1b[2m→ Summarize the open pull requests\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some(""));
        let (full, typed) = vt_rows(&bar("→ see \x1b[2m[Pasted text #1 +30 lines]\x1b[22m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some("see [Pasted text #1 +30 lines]"));
        // Its own cursor is drawn in reverse video on the placeholder's first letter.
        let (full, typed) = vt_rows(&bar("\x1b[2m→ \x1b[0m\x1b[7mP\x1b[0m\x1b[2mlan, search, build anything\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "cursor").as_deref(), Some(""));
        let (full, typed) = vt_rows(&bar("\x1b[2m→ Waiting for decision (y/n/p)...\x1b[0m"));
        assert_eq!(box_text(&full, &typed, "cursor"), None);
        // Codex beside its side view: the box ends at the rule's end, the view's text follows.
        let rule = format!("{}\x1b[2m│\x1b[0m side", "─".repeat(12));
        let split = |row: &str| format!("answer\n{rule}\n{row}\n{rule}\n  gpt-5.5 high");
        let (full, typed) = vt_rows(&split("\x1b[1m›\x1b[0m \x1b[2mAsk Codex\x1b[1C\x1b[0m│ notes.md ×"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some(""));
        let (full, typed) = vt_rows(&split("\x1b[1m›\x1b[0m 修复构建\x1b[2C\x1b[2m│\x1b[0m notes.md ×"));
        assert_eq!(box_text(&full, &typed, "codex").as_deref(), Some("修复构建"));
        // No box on screen.
        let (full, typed) = vt_rows("\x1b[0mplain shell output\r\n$ ");
        assert_eq!(box_text(&full, &typed, "codex"), None);
        assert_eq!(box_text(&full, &typed, "cursor"), None);
    }
}
