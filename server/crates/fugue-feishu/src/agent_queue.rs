//! What Fugue's clients do with the queue of the agent in a terminal: `block.agent_queue`
//! (Fugue Agents' desktop) and the web page's `deckQueue`.
//!
//! - `add`: hands a prompt to the agent's own queue when it has one that can take it now
//!   (`agent_input::try_queue`): `{queued}`; the client types it otherwise.
//! - `sendNow`: the prompts that wait go now, as the user would send them in the terminal:
//!   - Claude Code: Ctrl+Enter on its empty box sends its whole queue ("ctrl+enter to send now",
//!     2.1.358; Enter did it before, "Enter to send them now", and does nothing there since);
//!   - Antigravity: Alt+M, its whole queue; Cursor: Enter on its empty bar, the first follow-up
//!     (`typed_queue`);
//!   - Codex and TRAE: a prompt an interrupted turn left in their queue (`queue_after_interrupt`).
//! - `edit`: Claude Code's or Antigravity's whole queue taken back with ↑: `{text}`.
//! - `clear`: empties the agent's input box before a prompt is typed: `{cleared}`, false when none
//!   shows.
//!
//! Refused with a code: `queue` (nothing waits there), `input` (text in the input box, or none
//! shows), `unsent` (the agent did not take it), `unread` (too long to be read off the box: left in
//! the queue), `busy`, `first` (another prompt goes before it), `unsupported`, `gone`.

use crate::web_terminal::{agent_id, claude_box, queue_shown, read_input_box};
use crate::{typed_queue, ServerBridge};
use serde_json::{json, Value};
use std::time::{Duration, Instant};
use tracing::warn;

pub const FEATURE: &str = "block.agent_queue";

const WAIT: Duration = Duration::from_secs(2);

const REFUSALS: [&str; 9] = ["queue", "input", "unsent", "unread", "busy", "first", "unsupported", "gone", "request"];

pub fn request(bridge: &dyn ServerBridge, block_id: &str, op: &str, text: &str) -> Result<Value, &'static str> {
    if let Some(answer) = bridge.agent_queue_elsewhere(block_id, op, text) {
        let answer = answer.map_err(|_| "gone")?;
        return match answer.get("refused").and_then(Value::as_str) {
            Some(why) => Err(REFUSALS.into_iter().find(|known| *known == why).unwrap_or("unsent")),
            None => Ok(answer),
        };
    }
    let block = bridge.get_block(block_id).filter(|b| b.exited.is_none()).ok_or("gone")?;
    let sent = |done: Result<(), &'static str>| done.map(|()| json!({ "sent": true }));
    match (op, agent_id(&block).as_str()) {
        ("add", _) => Ok(json!({ "queued": crate::agent_input::try_queue(bridge, &block, text, false) })),
        ("sendNow", "codex" | "traex") => sent(crate::queue_after_interrupt::send_now(bridge, &block, text, false)),
        ("sendNow", "claude") => sent(claude_send_now(bridge, block_id)),
        ("sendNow", "agy") => sent(typed_queue::agy_send_now(bridge, block_id)),
        ("sendNow", "cursor") => sent(typed_queue::cursor_send_now(bridge, block_id, text)),
        ("edit", "claude") => claude_edit(bridge, block_id).map(|text| json!({ "text": text })),
        ("edit", "agy") => typed_queue::agy_edit(bridge, block_id).map(|text| json!({ "text": text })),
        ("sendNow" | "edit", _) => Err("unsupported"),
        ("clear", _) => clear(bridge, &block),
        _ => Err("request"),
    }
}

fn clear(bridge: &dyn ServerBridge, block: &fugue_protocol::BlockSnapshot) -> Result<Value, &'static str> {
    let turn = crate::agent_input::typing(bridge, &block.block_id);
    let _turn = turn.lock();
    match crate::web_terminal::empty_box(bridge, block) {
        Ok(cleared) => Ok(json!({ "cleared": cleared })),
        Err(err) if err.is::<crate::web_terminal::InputBoxHeld>() => Err("input"),
        Err(_) => Err("gone"),
    }
}

fn wait_until(mut ok: impl FnMut() -> bool) -> bool {
    let until = Instant::now() + WAIT;
    while !ok() {
        if Instant::now() >= until {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    true
}

fn viewport(bridge: &dyn ServerBridge, id: &str) -> String {
    bridge.capture_viewport(id, false).unwrap_or_default()
}

/// Claude Code's screen, when its queue shows over an empty input box.
fn claude_queue(bridge: &dyn ServerBridge, id: &str) -> Result<String, &'static str> {
    let screen = viewport(bridge, id);
    if !queue_shown(&screen) {
        return Err("queue");
    }
    if read_input_box(bridge, id).1.is_some_and(|typed| !typed.is_empty()) {
        return Err("input");
    }
    Ok(screen)
}

/// The key that has Claude Code send its queue, by what its screen says.
fn claude_send_key(screen: &str) -> &'static [u8] {
    if crate::agent_input::flat(screen).to_lowercase().contains("ctrl+entertosendnow") {
        b"\x1b[13;5u"
    } else {
        b"\r"
    }
}

fn claude_send_now(bridge: &dyn ServerBridge, id: &str) -> Result<(), &'static str> {
    let turn = crate::agent_input::typing(bridge, id);
    let _turn = turn.lock();
    let screen = claude_queue(bridge, id)?;
    bridge.write_block(id, claude_send_key(&screen)).map_err(|_| "gone")?;
    wait_until(|| !queue_shown(&viewport(bridge, id))).then_some(()).ok_or("unsent")
}

/// The text of Claude Code's input box without the two columns its rows after the first start with.
fn unindented(text: &str) -> String {
    text.lines().map(|row| row.strip_prefix("  ").unwrap_or(row).trim_end()).collect::<Vec<_>>().join("\n")
}

/// ↑ brings the queue into the input box; its text goes to the client and the box is emptied again
/// (`DeckStore+PromptEdit`). A queue the box does not show whole goes back.
fn claude_edit(bridge: &dyn ServerBridge, id: &str) -> Result<String, &'static str> {
    let turn = crate::agent_input::typing(bridge, id);
    let _turn = turn.lock();
    claude_queue(bridge, id)?;
    let input = || claude_box(&String::from_utf8_lossy(&bridge.capture_vt(id).ok()?));
    bridge.write_block(id, b"\x1b[A").map_err(|_| "gone")?;
    let mut text = String::new();
    let mut whole = false;
    // Drawn while an answer streams: taken once two looks show the same.
    let shown = wait_until(|| {
        let Some(now) = input() else { return false };
        whole = !now.scrolled && !now.text.contains("[Pasted text #");
        let now = unindented(&now.text);
        let same = !now.is_empty() && now == text;
        text = now;
        same
    });
    if !shown {
        return Err("queue");
    }
    if !whole {
        let _ = bridge.write_block(id, b"\r");
        return Err("unread");
    }
    let mut left = text.clone();
    for _ in 0..4 {
        bridge.write_block(id, &vec![0x7f; left.chars().count() + 8]).map_err(|_| "gone")?;
        let empty = wait_until(|| input().is_some_and(|now| {
            left = now.text;
            left.is_empty()
        }));
        if empty {
            return Ok(text);
        }
    }
    warn!(block = %id, "Claude Code's input box still holds text of the queue that was taken back");
    Ok(text)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::queue_terminal_stand_in::QueueTerminal;

    #[test]
    fn claude_codes_queue_is_sent_now_or_taken_back() {
        let ask = |term: &QueueTerminal, op: &str| request(term, &term.id, op, "");
        let term = QueueTerminal::new("claude", "aq-1").busy_with(&["fix the login page", "two\n\nparagraphs"]);
        assert_eq!(ask(&term, "edit"), Ok(json!({ "text": "fix the login page\ntwo\n\nparagraphs" })));
        assert_eq!((term.input().as_str(), term.turns().len()), ("", 1));
        assert_eq!(ask(&term, "sendNow"), Err("queue"));
        term.send("fix the header");
        assert_eq!(ask(&term, "sendNow"), Ok(json!({ "sent": true })));
        assert_eq!(term.turns(), ["build it", "fix the header"]);
        // Too long for the box: back into the queue as it was, nothing lost.
        let long = (1..=14).map(|n| format!("step {n}")).collect::<Vec<_>>().join("\n");
        let term = QueueTerminal::new("claude", "aq-2").busy_with(&[&long]);
        assert_eq!(ask(&term, "edit"), Err("unread"));
        assert_eq!((term.input().as_str(), term.inside.lock().queue.clone()), ("", vec![long]));
    }

    #[test]
    fn the_input_box_is_emptied_for_a_prompt() {
        let term = QueueTerminal::new("agy", "aq-3").busy_with(&["fix the login page"]);
        term.write_block(&term.id, b"a draft").unwrap();
        assert_eq!(request(&term, &term.id, "clear", ""), Ok(json!({ "cleared": true })));
        assert_eq!((term.input().as_str(), term.inside.lock().queue.len()), ("", 1));
        // What an interrupt left there, with words of the user's behind it, stays.
        term.write_block(&term.id, b"\x03").unwrap();
        term.write_block(&term.id, b" and the header").unwrap();
        assert_eq!(request(&term, &term.id, "clear", ""), Err("input"));
        assert_eq!(term.input(), "fix the login page and the header");
    }

    #[test]
    fn a_queue_taken_back_loses_the_boxs_indent_alone() {
        assert_eq!(unindented("first\n  second\n\n      code\n  last  "), "first\nsecond\n\n    code\nlast");
    }

    #[test]
    fn claude_code_says_which_key_sends_its_queue() {
        assert_eq!(claude_send_key("  ⎿  Queued · ctrl+enter to send now\n❯ Press up to edit queued messages"), b"\x1b[13;5u");
        assert_eq!(claude_send_key("  ⎿  Queued · ctrl+enter to\n     send now\n❯ "), b"\x1b[13;5u", "wrapped");
        assert_eq!(claude_send_key("Press up to edit queued messages, Enter to send them now"), b"\r");
    }
}
