//! Stopping the agent in a terminal from Fugue: the Stop of Fugue Agents (`block.write` with
//! `interrupt`) and of the web page, Feishu's `/esc`, `/stop` and stop button.
//!
//! Claude Code, interrupted before its answer, puts the prompt back into its input box. What Fugue
//! types next would land after it, and the old task would run again along with the new one. So the
//! box is watched for [`WATCH`] after such an interrupt, and the prompt that came back is deleted,
//! once. Only when the box was empty before, and then holds what Fugue submitted last before the
//! interrupt (one prompt, or some that ran as one turn) and nothing else: a draft of the user's,
//! any other text and a box that cannot be read stay as they are.
//!
//! A queue that Claude Code shows it sends by itself after the interrupt (2.1.358): nothing is
//! watched then. Cursor puts the prompt back into its bar and keeps its queue in the `follow-ups`
//! box, held up by the text in the bar: the prompt is deleted, and `typed_queue` sends the
//! follow-ups.
//!
//! Antigravity and Cursor may get to the key late, on a busy machine half a second and more. What
//! is typed before that ends up glued to the queue Antigravity then puts into its box, and Cursor
//! reads key and prompt as one text: it does not stop at all, and the prompt has the key in it
//! (seen with agy 1.6.4 and cursor-agent 2026.12.23 made to stand still, 2026-12-28). So the next
//! prompt waits until the screen shows that the turn has stopped (`typed_queue::wait_for_stop`).
//!
//! Nothing is deleted once the terminal gets other input, or something other than the box has the
//! keys. A prompt sent meanwhile waits for it. When it does not work out, that is logged and
//! nothing else.

use crate::agent_input::{flat, typed_text};
use crate::web_terminal::{claude_box, queue_shown, ClaudeBox};
use crate::ServerBridge;
use fugue_protocol::Phase;
use parking_lot::{Mutex, ReentrantMutex, RwLock};
use regex::Regex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, OnceLock};
use std::time::{Duration, Instant};
use tracing::{info, warn};

/// How long after the interrupt the prompt may come back and be deleted: also the longest that a
/// prompt sent right after it waits.
const WATCH: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(50);
/// How many of the prompts Fugue submitted may come back together.
const RECENT: usize = 12;

/// The last prompt Fugue submitted in a terminal (`ServerBridge::last_prompt`).
#[derive(Default)]
pub struct LastPrompt {
    /// Shared by whoever types a prompt, held alone while one that came back is deleted.
    pub(crate) typing: RwLock<()>,
    /// `agent_input::typing`.
    pub(crate) turn: Arc<ReentrantMutex<()>>,
    /// The last ones, the newest at the end.
    texts: Mutex<Vec<String>>,
    /// How often the terminal got input: keys, text, a paste, whoever wrote it.
    inputs: AtomicU64,
}

impl LastPrompt {
    pub fn set(&self, text: &str) {
        let mut texts = self.texts.lock();
        if texts.len() >= RECENT {
            texts.remove(0);
        }
        texts.push(text.trim().to_string());
    }

    pub fn recent(&self) -> Vec<String> {
        self.texts.lock().clone()
    }

    pub fn note_input(&self) {
        self.inputs.fetch_add(1, Ordering::SeqCst);
    }
}

/// What is watched after the interrupt.
enum Watch {
    /// Claude Code's input box.
    Claude,
    /// Antigravity or Cursor: that it stops; and its prompt bar, for Cursor with follow-ups of
    /// Fugue's.
    Stop { bar: bool },
}

fn watch_for(bridge: &dyn ServerBridge, id: &str, recent: &[String]) -> Option<Watch> {
    let block = bridge.get_block(id)?;
    if matches!(block.agent.as_deref(), Some("agy" | "cursor")) {
        let bar = block.agent.as_deref() == Some("cursor") && crate::typed_queue::cursor_holds(bridge, id, recent);
        return (bar || crate::typed_queue::turn_runs(bridge, &block)).then_some(Watch::Stop { bar });
    }
    if recent.is_empty() {
        return None;
    }
    // Claude Code sends a queue it shows by itself after an interrupt.
    let queued = bridge.capture_viewport(id, false).is_ok_and(|screen| queue_shown(&screen));
    (!queued && input_box(bridge, id)?.blank).then_some(Watch::Claude)
}

/// A side chat that has the keys (`side_chats`) would take the interrupt for its own answer: they go
/// back to the conversation first.
fn leave_side_chat(bridge: &dyn ServerBridge, id: &str) {
    let Some(block) = bridge.get_block(id).filter(|b| crate::side_question::agent_of(b).is_some_and(crate::side_chats::has_chats)) else { return };
    let turn = crate::agent_input::typing(bridge, id);
    let _turn = turn.try_lock_for(Duration::from_secs(3));
    if let Err(err) = crate::side_question::leave(bridge, &block) {
        warn!(block = %id, error = %err, "the interrupt goes to the side chat");
    }
}

/// Writes `key` (Ctrl+C or Esc) into the terminal, then deletes the prompt the agent puts back
/// (see the module's notes) on a thread of its own: returns once the key is written.
pub fn interrupt(bridge: Arc<dyn ServerBridge>, block_id: &str, key: &[u8]) -> anyhow::Result<()> {
    leave_side_chat(bridge.as_ref(), block_id);
    let Some((last, watch)) = bridge.last_prompt(block_id).and_then(|last| {
        let watch = watch_for(bridge.as_ref(), block_id, &last.recent())?;
        Some((last, watch))
    }) else {
        return bridge.write_block(block_id, key);
    };
    let (id, key) = (block_id.to_string(), key.to_vec());
    let (written, answer) = mpsc::channel();
    // The cleanup thread can outlive both the stop receipt and the caller.
    let internal = crate::agent_input::is_trigger_input(block_id);
    std::thread::spawn(move || {
        let send = || {
            let until = Instant::now() + WATCH;
            // Before the key, so that no prompt sent after it comes first, and `recent` ends with the
            // one it stops. While another is being typed, the key is written and nothing else.
            let turn = last.turn.try_lock();
            let alone = last.typing.try_write();
            let recent = last.recent();
            let inputs = last.inputs.load(Ordering::SeqCst) + 1;
            let wrote = bridge.write_block(&id, &key);
            let watching = turn.is_some() && alone.is_some() && wrote.is_ok();
            let _ = written.send(wrote);
            if !watching {
                return;
            }
            let only = |own: u64| last.inputs.load(Ordering::SeqCst) == inputs + own;
            match watch {
                Watch::Stop { bar } => {
                    crate::typed_queue::wait_for_stop(bridge.as_ref(), &id);
                    // The prompt may come back into the bar later still: that holds no other one up.
                    drop(alone);
                    drop(turn);
                    if bar {
                        crate::typed_queue::delete_returned_from_bar(bridge.as_ref(), &id, &recent, &only);
                    }
                }
                Watch::Claude => delete_returned(bridge.as_ref(), &id, &recent, until, &only),
            }
        };
        if internal {
            crate::agent_input::with_trigger_input(&id, send);
        } else {
            send();
        }
    });
    answer.recv()?
}

/// Deletes what came back: the last of `recent`, or the last few, one under another, when they ran
/// as one turn. `only(n)`: the terminal got no input since the interrupt's key but `n` writes of
/// this function.
fn delete_returned(bridge: &dyn ServerBridge, id: &str, recent: &[String], until: Instant, only: &dyn Fn(u64) -> bool) {
    let runs: Vec<String> = (0..recent.len()).rev().map(|from| recent[from..].join("\n")).collect();
    let (returned, sent) = loop {
        std::thread::sleep(POLL);
        let found = input_box(bridge, id).and_then(|shown| {
            let run = runs.iter().find(|run| is_prompt(&shown.text, shown.scrolled, run))?;
            Some((shown, run))
        });
        if !only(0) || (found.is_none() && Instant::now() >= until) {
            return;
        }
        if let Some(found) = found {
            break found;
        }
    };
    // The cursor is at its end. A Backspace too many does nothing in an empty box, but a paste is
    // one token there, however long.
    let mut count = returned.text.chars().count();
    if returned.scrolled || !returned.text.contains("[Pasted text") {
        count = count.max(sent.chars().count());
    }
    if let Err(err) = bridge.write_block(id, &vec![0x7f; count + 8]) {
        warn!(block = %id, error = %err, "the interrupted prompt was not deleted from Claude Code's input box");
        return;
    }
    while !input_box(bridge, id).is_some_and(|shown| shown.text.is_empty()) {
        if !only(1) || Instant::now() >= until {
            warn!(block = %id, "the interrupted prompt may still stand in Claude Code's input box");
            return;
        }
        std::thread::sleep(POLL);
    }
    info!(block = %id, "deleted the interrupted prompt from Claude Code's input box");
}

/// Claude Code's input box, when what is typed goes there: Claude Code runs and asks nothing, and
/// the cursor is in the box. An old one can still show above a dialog, or above the shell.
fn input_box(bridge: &dyn ServerBridge, id: &str) -> Option<ClaudeBox> {
    let block = bridge.get_block(id)?;
    let asks = block.activity.as_ref().is_some_and(|a| a.phase == Phase::Blocked);
    if block.agent.as_deref() != Some("claude") || block.exited.is_some() || asks {
        return None;
    }
    let vt = bridge.capture_vt(id).ok()?;
    let vt = String::from_utf8_lossy(&vt);
    let (row, _) = crate::claude_side_chat::cells(&vt).1?;
    claude_box(&vt).filter(|shown| shown.rows.contains(&row))
}

/// The box shows the prompt `sent` and nothing else: compared without spaces and line breaks, as
/// the box wraps the text. A long text is scrolled to its end. "[Pasted text #1 +11 lines]" stands
/// for a part of the text; "[Image #1]" before it for an image that was pasted ahead of the text.
pub(crate) fn is_prompt(shown: &str, scrolled: bool, sent: &str) -> bool {
    static TOKEN: OnceLock<Regex> = OnceLock::new();
    static IMAGES: OnceLock<Regex> = OnceLock::new();
    let token = TOKEN.get_or_init(|| Regex::new(r"\[(?:Image#\d+|Pastedtext#\d+(?:\+(\d+)lines)?)\]").unwrap());
    let images = IMAGES.get_or_init(|| Regex::new(r"^(?:\[Image#\d+\])+").unwrap());
    let sent = typed_text(sent.trim());
    let whole = flat(shown);
    let shown = images.replace(&whole, "");
    if shown.is_empty() || sent.is_empty() {
        return false;
    }
    let parts: Vec<String> = token.split(&shown).map(regex::escape).collect();
    if parts.iter().all(String::is_empty) {
        // Only a paste shows: as many lines, or one long enough to be shown so.
        let breaks: usize = token.captures_iter(&shown).filter_map(|c| c.get(1)?.as_str().parse::<usize>().ok()).sum();
        return !shown.contains("[Image") && breaks == sent.matches('\n').count() && (breaks > 0 || sent.chars().count() > 500);
    }
    let start = if scrolled { "" } else { "^" };
    Regex::new(&format!("{start}{}$", parts.join(".+"))).is_ok_and(|prompt| prompt.is_match(&flat(&sent)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent_input::{submit_prompt_text, SubmitTiming};
    use crate::claude_terminal_stand_in::{ClaudeTerminal, ID};

    fn lines(n: usize) -> String {
        (1..=n).map(|i| format!("第 {i} 行：旧任务 item {i}")).collect::<Vec<_>>().join("\n")
    }

    fn stop(term: &Arc<ClaudeTerminal>, key: &[u8]) {
        interrupt(Arc::clone(term) as Arc<dyn ServerBridge>, ID, key).unwrap();
    }

    /// Waits for the watch to end: a prompt could be typed again.
    fn watched(term: &ClaudeTerminal) {
        std::thread::sleep(Duration::from_millis(20));
        drop(term.last.typing.read());
    }

    #[test]
    fn trigger_stop_keeps_the_internal_origin_on_the_delayed_delete() {
        let term = Arc::new(ClaudeTerminal { returns_after: Duration::from_millis(60), ..Default::default() });
        term.sent("check the build", None);
        term.trigger_writes.lock().clear();
        crate::agent_input::with_trigger_input(ID, || stop(&term, b"\x03"));
        watched(&term);
        assert_eq!(*term.trigger_writes.lock(), [true, true]);
        assert!(term.input().is_empty());
        term.write_block(ID, b"hello").unwrap();
        assert_eq!(term.trigger_writes.lock().last(), Some(&false));
    }

    #[test]
    fn the_prompt_that_comes_back_is_deleted() {
        let shapes = [("fix it".to_string(), None), (lines(3), None), (lines(41), None), (lines(12), Some(true))];
        for (text, bracketed) in shapes {
            for key in [b"\x03", b"\x1b"] {
                let term = Arc::new(ClaudeTerminal { returns_after: Duration::from_millis(200), ..Default::default() });
                term.sent(&text, bracketed);
                stop(&term, key);
                assert_eq!(term.writes(), [String::from_utf8_lossy(key)], "the key is written at once, alone");
                watched(&term);
                assert_eq!(term.input(), "", "{text}");
                let writes = term.writes();
                assert!(writes.len() == 2 && writes[1].chars().all(|c| c == '\x7f'), "deleted once: {writes:?}");
            }
        }
        // An image pasted ahead of the text is not part of what was submitted.
        let term = Arc::new(ClaudeTerminal::default());
        term.write_block(ID, b"\x1b[200~/tmp/a.png\x1b[201~").unwrap();
        term.sent(" what colour is it", None);
        stop(&term, b"\x03");
        watched(&term);
        assert_eq!(term.input(), "");
    }

    /// Sent right after the interrupt, before the old prompt is back: it waits, then goes alone.
    #[test]
    fn a_message_sent_right_after_waits_and_goes_alone() {
        let term = Arc::new(ClaudeTerminal { returns_after: Duration::from_millis(300), ..Default::default() });
        term.sent(&lines(41), None);
        stop(&term, b"\x03");
        let started = Instant::now();
        term.sent("something else", None);
        assert_eq!(term.prompts().last().unwrap(), "something else");
        assert!(started.elapsed() >= Duration::from_millis(300) && started.elapsed() < WATCH, "{:?}", started.elapsed());
        // The next one waits for nothing.
        let started = Instant::now();
        term.sent("and more", None);
        assert!(started.elapsed() < Duration::from_millis(250), "{:?}", started.elapsed());
    }

    #[test]
    fn everything_else_stays_and_nothing_is_typed() {
        // An answer began: nothing comes back. The next message waits no longer than the watch.
        let answered = Arc::new(ClaudeTerminal::default());
        answered.sent("fix it", None);
        answered.inside.lock().running = None;
        // The user's own text, typed while Claude Code worked: it stays, even the same words.
        let draft = Arc::new(ClaudeTerminal::default());
        draft.sent("fix it", None);
        draft.typed("fix it");
        // Typed after the interrupt, before the prompt is back.
        let late = Arc::new(ClaudeTerminal { returns_after: Duration::from_millis(400), ..Default::default() });
        late.sent("fix it", None);
        // A prompt typed in the terminal, not by Fugue.
        let own = Arc::new(ClaudeTerminal::default());
        own.sent("fix it", None);
        own.typed("fix it all\r");
        // A message in Claude Code's queue, the last one sent, comes back without having run.
        // Its hint is cut in a narrow window (2.1.354); wrapped, it is one too.
        let [queued, wrapped, cut] = ["Press up to edit queued messages", "Press up to edit queued\n  messages", "Press up to edit que…"].map(|hint| {
            let term = Arc::new(ClaudeTerminal { hint, ..Default::default() });
            term.sent("fix it", None);
            term
        });
        // A dialog in the box's place, another agent, a terminal Fugue sent nothing to.
        let dialog = Arc::new(ClaudeTerminal { instead: Some("Do you want to proceed?\n❯ 1. Yes\n  2. No"), ..Default::default() });
        dialog.last.set("fix it");
        let other = Arc::new(ClaudeTerminal { agent: "codex", ..Default::default() });
        other.sent("fix it", None);
        let nothing_sent = Arc::new(ClaudeTerminal::default());
        nothing_sent.typed("fix it\r");
        let cases = [(&answered, ""), (&draft, "fix it"), (&late, "fix"), (&own, "fix it all"), (&queued, "fix it"), (&wrapped, "fix it"), (&cut, "fix it"), (&dialog, ""), (&other, "fix it"), (&nothing_sent, "fix it")];
        let started = Instant::now();
        for (term, _) in &cases {
            stop(term, b"\x03");
        }
        late.typed("fix");
        for (i, (term, stays)) in cases.iter().enumerate() {
            watched(term);
            assert_eq!(term.input(), *stays, "case {i}");
            assert_eq!(term.writes(), ["\x03"], "case {i}");
        }
        // One watch for all of them, not one after another; with room for a slow machine.
        assert!(started.elapsed() < WATCH * 2, "{:?}", started.elapsed());
    }

    /// What cannot be deleted is tried once, and the next message goes all the same.
    #[test]
    fn a_box_that_keeps_its_text_does_not_hold_the_next_message() {
        let term = Arc::new(ClaudeTerminal { stuck: true, ..Default::default() });
        term.sent("fix it", None);
        stop(&term, b"\x03");
        let started = Instant::now();
        watched(&term);
        assert!(started.elapsed() < WATCH + Duration::from_millis(500), "{:?}", started.elapsed());
        assert_eq!(term.writes().len(), 2, "{:?}", term.writes());
        submit_prompt_text(term.as_ref(), ID, "next", None, &SubmitTiming::immediate()).unwrap();
        assert_eq!(term.prompts().last().unwrap(), "fix itnext");
    }

    /// The box is no longer where the keys go: a dialog has them, or the shell Claude Code left. An
    /// old box, or the prompt in the conversation under a rule, still shows above.
    #[test]
    fn nothing_is_typed_where_the_box_has_not_the_keys() {
        let dialog = "────────────────\n❯ fix it\n────────────────\n Bash command\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n Esc to cancel";
        let shell = "────────────────\n❯ fix it\n────────────────\n  ⏵⏵ auto mode on\nwork %";
        let terms = [
            ClaudeTerminal { instead_then: Some(dialog), ..Default::default() },
            ClaudeTerminal { instead_then: Some(shell), ..Default::default() },
            ClaudeTerminal { agent_then: "zsh", ..Default::default() },
            ClaudeTerminal { asks_then: true, ..Default::default() },
        ]
        .map(Arc::new);
        for term in &terms {
            term.sent("fix it", None);
            stop(term, b"\x03");
        }
        let typed_into: Vec<usize> = (0..terms.len()).filter(|&i| { watched(&terms[i]); terms[i].writes() != ["\x03"] }).collect();
        assert_eq!(typed_into, Vec::<usize>::new());
    }

    /// Input after the interrupt is the user's, or another message's: it stays, whatever it looks
    /// like, and what is sent next waits no longer.
    #[test]
    fn input_after_the_interrupt_ends_the_watch() {
        let four = "a\nb\nc\nd";
        for (sent, typed, stays) in [
            ("继续", "继续", "继续"),
            (four, "\x1b[200~other\nwords\nof\nmine\x1b[201~", "[Pasted text #1 +3 lines]"),
            ("the old task", "\x1b[200~/tmp/new.png\x1b[201~the old task", "[Image #1]the old task"),
        ] {
            let term = Arc::new(ClaudeTerminal::default());
            term.sent(sent, None);
            // Its answer began: nothing comes back.
            term.inside.lock().running = None;
            stop(&term, b"\x03");
            for part in typed.split_inclusive("\x1b[201~") {
                term.typed(part);
            }
            let started = Instant::now();
            watched(&term);
            assert_eq!((term.input().as_str(), term.writes()), (stays, vec!["\x03".to_string()]));
            assert!(started.elapsed() < Duration::from_millis(500), "{:?}", started.elapsed());
        }
    }

    /// A message on its way while the interrupt is written is not taken for the interrupted one, and
    /// does not hold the interrupt up.
    #[test]
    fn a_message_being_sent_is_left_alone() {
        let term = Arc::new(ClaudeTerminal::default());
        term.sent("the old task", None);
        let typing = term.last.typing.read();
        stop(&term, b"\x03");
        assert_eq!(term.writes(), ["\x03"]);
        // Its text shows, and it is noted as sent.
        term.inside.lock().returning = None;
        term.inside.lock().input = "the new one".chars().map(String::from).collect();
        term.last.set("the new one");
        drop(typing);
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!((term.input().as_str(), term.writes()), ("the new one", vec!["\x03".to_string()]));
    }

    /// A long paste is one token in the box: as many Backspaces as the token has characters.
    #[test]
    fn a_long_paste_takes_few_backspaces() {
        let term = Arc::new(ClaudeTerminal::default());
        term.sent(&["a long line of a log"; 1000].join("\n"), Some(true));
        stop(&term, b"\x03");
        watched(&term);
        assert_eq!(term.input(), "");
        assert!(term.writes()[1].len() < 50, "{}", term.writes()[1].len());
    }

    #[test]
    fn only_the_prompt_itself_is_taken_for_it() {
        let forty_one = lines(41);
        let end = lines(41).lines().skip(34).collect::<Vec<_>>().join("\n");
        for (shown, scrolled, sent, is) in [
            ("fix the build", false, "fix the build", true),
            ("fix the\nbuild", false, "fix the build\n", true),
            ("fix the build now", false, "fix the build", false),
            ("fix", false, "fix the build", false),
            ("build", false, "fix the build", false),
            ("a.b", false, "axb", false),
            ("", false, "fix", false),
            ("fix", false, "", false),
            (end.as_str(), true, forty_one.as_str(), true),
            (end.as_str(), false, forty_one.as_str(), false),
            ("第 1 行：旧任务 item 1\n第 2 行：旧任务 item 2", true, forty_one.as_str(), false),
            ("[Pasted text #2 +40 lines]", false, forty_one.as_str(), true),
            ("[Pasted text #2 +11 lines]", false, forty_one.as_str(), false),
            ("[Pasted text #2]", false, "fix the build", false),
            ("look: [Pasted text #1 +3 lines] thanks", false, "look: a\nb\nc\nd thanks", true),
            ("look: [Pasted text #1 +3 lines]", false, "look:", false),
            ("[Image #1] what is this", false, "what is this", true),
            ("[Image #1][Image #2] what is this", false, "what is this", true),
            ("what is this[Image #1]", false, "what is this", false),
            ("[Image #1]", false, "what is this", false),
        ] {
            assert_eq!(is_prompt(shown, scrolled, sent), is, "{shown:?} for {sent:?}");
        }
    }

    /// Screens of the real one (2.1.354): a scrolled text, a paste's token, an image, a session's
    /// name on the rule.
    #[test]
    fn the_real_box_is_read() {
        let real = |vt: &str| {
            let shown = claude_box(vt).unwrap();
            let (row, _) = crate::claude_side_chat::cells(vt).1.unwrap();
            assert!(shown.rows.contains(&row) && !shown.blank, "the cursor is in the box");
            (shown.text, shown.scrolled)
        };
        let (text, scrolled) = real(include_str!("../tests/data/claude-input-box/scrolled.vt"));
        let sent = (1..=41).map(|i| format!("第 {i} 行：残留内容 item {i}")).collect::<Vec<_>>().join("\n");
        assert!(scrolled && is_prompt(&text, scrolled, &sent), "{text}");
        let (text, scrolled) = real(include_str!("../tests/data/claude-input-box/named-scrolled.vt"));
        assert!(scrolled && is_prompt(&text, scrolled, &(0..20).map(|i| format!("行 {i}")).collect::<Vec<_>>().join("\n")), "{text}");
        let (text, scrolled) = real(include_str!("../tests/data/claude-input-box/paste-token.vt"));
        assert_eq!((text.as_str(), scrolled), ("[Pasted text #1 +11 lines] 后面的字", false));
        let (text, scrolled) = real(include_str!("../tests/data/claude-input-box/named-image.vt"));
        assert!(is_prompt(&text, scrolled, "图里是什么颜色"), "{text}");
    }
}
