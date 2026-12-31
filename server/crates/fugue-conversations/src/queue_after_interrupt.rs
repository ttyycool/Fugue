//! A prompt Fugue handed to Codex's or TRAE's own queue (`agent_input::try_queue`) that still
//! waits there when the user interrupts the agent's turn (Esc in its terminal).
//!
//! Codex starts its queue by itself when a turn ends normally. After an interrupted turn (the
//! rollout's `turn_aborted`, reason `interrupted`; the conversation's "已中断" notice) it left a
//! queued prompt alone: user report 2026-12-20, codex-cli 0.179, the prompt waited 90 s until it
//! was sent by hand. The user chose that Fugue then sends it, as 立即发送 does: one Enter on the
//! agent's empty input box, once the agent rests. TRAE (`traex`, 0.223) is Codex's fork with the
//! same queue (`queued_items`, `queue --thread`), so it gets the same.
//!
//! Codex 0.180 (2026-12-28) no longer shows its queue, and Enter on the empty box does nothing.
//! There the first waiting prompt of Fugue's is taken out of the queue
//! (`ServerBridge::take_queued_prompt`) and typed. Its turn started so, Codex goes on with the
//! rest of the queue by itself once that turn ends normally.
//!
//! Who acts: whoever handed the prompt to the queue. The server, for the prompts it queued (every
//! caller of `try_queue`: the web page's `deckSend`, Feishu replies, relays), here; Fugue Agents'
//! desktop for the ones it queued itself (`DeckStore+QueueAfterInterrupt`). The server never acts
//! for a prompt it did not queue, nor the desktop for one it did not, so no prompt has two owners.
//! Enter sends what the agent holds, so one press can take another owner's prompt along: each
//! actor reads the agent's state and screen again right before the key, and one that comes second
//! finds the agent at work (or its prompt no longer queued) and presses nothing. Here every press
//! (the watcher's and 立即发送 from the page) is made under the terminal's lock
//! (`agent_input::typing`).
//!
//! The conditions, all read right before the key:
//! - the turn ended by an interrupt: the conversation's last turn is the "已中断" notice;
//! - the agent rests: not working, not asking (phase `blocked`, a pending question);
//! - its input box shows and is empty: Enter would submit text typed there, so then nothing is
//!   pressed and the prompt waits (the page says "已中断，这条消息还没发出");
//! - for the watcher, the screen shows the prompt waiting above the input box, or Codex gave it
//!   back from its queue. 立即发送, clicked, does not need that: the user asked for it;
//! - or Codex put the queued prompt back into its input box on the interrupt (it may do that
//!   instead of keeping it queued): the box holds the prompt's text and nothing else (whitespace
//!   and line wrapping aside: a long prompt is drawn over several rows) and the queue no longer
//!   shows it. Then Enter submits exactly the prompt. The prompt with anything more (the user's
//!   own words), or anything else, is never sent.
//!
//! Once per interrupt: the watcher acts at most once per turn of the block's activity (`turn`, +1
//! on each new turn). A press that started the prompt starts a turn, so a second interrupt finds
//! the prompt delivered (in the agent's log) and forgotten; a press that did nothing leaves the
//! turn as it was, and nothing more is pressed for it.

use crate::ServerBridge;
use fugue_protocol::{BlockSnapshot, Phase};
use parking_lot::Mutex;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};
use tracing::{info, warn};

/// The conversation's notice for an interrupted turn (`deck_log`'s for `turn_aborted`).
pub const INTERRUPTED_NOTICE: &str = "已中断";
/// How long the agent rests after the interrupt before the watcher presses: its screen and log
/// settle (the watcher looks once a second, so in effect at its second look).
const SETTLE: Duration = Duration::from_millis(900);
/// How often a block whose prompts were acted on for this turn is looked at, for the prompt
/// reaching the agent's log.
const RECHECK: Duration = Duration::from_secs(15);
/// How often a resting block with nothing due is read (its turn ended normally: Codex starts the
/// queue itself; or it waits for the interrupt to reach its log).
const IDLE_READ: Duration = Duration::from_secs(2);
/// A prompt not seen delivered in this long is forgotten.
const KEEP: Duration = Duration::from_secs(12 * 3600);
/// How long the agent may take to show that the Enter took its queue.
const TAKEN_WAIT: Duration = Duration::from_secs(3);
/// The prompt's first characters, spaces left out, matched on screen.
const NEEDLE_CHARS: usize = 24;
/// Rows above the input box looked at for the queue.
const QUEUE_ROWS: usize = 24;

#[derive(Debug, Clone)]
struct Waiting {
    text: String,
    /// The conversation's user turns with this text when it was queued.
    before: usize,
    queued_at: Instant,
    /// The turn the agent was first seen resting after an interrupt in, and when.
    resting: Option<(u64, Instant)>,
    /// The turn whose interrupt was acted on.
    acted: Option<u64>,
}

#[derive(Debug, Default)]
struct BlockWaiting {
    prompts: Vec<Waiting>,
    next_read: Option<Instant>,
}

fn waiting() -> &'static Mutex<HashMap<String, BlockWaiting>> {
    static W: OnceLock<Mutex<HashMap<String, BlockWaiting>>> = OnceLock::new();
    W.get_or_init(Default::default)
}

/// The block's phase; with nothing but background work left the agent rests.
fn phase_of(block: &BlockSnapshot) -> Option<Phase> {
    if crate::agent_input::rests(block) {
        return Some(Phase::Done);
    }
    block.activity.as_ref().map(|a| a.phase)
}

/// `text` went to the agent's queue in `block_id` (`try_queue`): watched from now on.
pub fn note_queued(bridge: &dyn ServerBridge, block_id: &str, text: &str) {
    let transcript = bridge.deck_transcript(block_id, &json!({})).unwrap_or(Value::Null);
    let before = user_turns_with(&transcript, text);
    let mut all = waiting().lock();
    let entry = all.entry(block_id.to_string()).or_default();
    entry.prompts.push(Waiting { text: text.trim().to_string(), before, queued_at: Instant::now(), resting: None, acted: None });
    entry.next_read = None;
}

/// Whether the server watches prompts it queued in `block_id`.
pub fn has_waiting(block_id: &str) -> bool {
    waiting().lock().get(block_id).is_some_and(|w| !w.prompts.is_empty())
}

/// What to do with a waiting prompt, from the agent's state and conversation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    /// The agent took it (its log shows it): no longer watched.
    Forget,
    /// Nothing now: the agent works or asks, or its turn ended normally (Codex starts the queue).
    Wait,
    /// The turn was interrupted and the agent rests: send it (once the rest has settled).
    Send,
}

/// [`Step`] for one prompt. `phase`: the block's activity (none known: resting); `asking`: a
/// question is pending; `interrupted`: the conversation ends with the interrupt notice.
pub fn step(delivered: bool, phase: Option<Phase>, asking: bool, interrupted: bool) -> Step {
    if delivered {
        return Step::Forget;
    }
    if !interrupted || asking || matches!(phase, Some(Phase::Working | Phase::Blocked)) {
        return Step::Wait;
    }
    Step::Send
}

/// Right before the key.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Press {
    Enter,
    /// Not pressed, and why: `input` (no input box, or text in it), `queue` (the queue does not
    /// show the prompt).
    Leave(&'static str),
}

/// `typed`: the text of the agent's input box (None: no input box on screen, a dialog or a menu
/// in its place); `shown`: the screen shows the prompt queued; `auto`: the watcher, which needs
/// `shown`; `prompt`: the prompt Fugue queued. Never Enter with other text in the box: it would
/// go instead, or with the queue. The box holding the prompt alone, no longer queued, is the
/// prompt put back by the interrupt: Enter sends it.
pub fn press(typed: Option<&str>, shown: bool, auto: bool, prompt: &str) -> Press {
    let Some(typed) = typed else { return Press::Leave("input") };
    if !typed.trim().is_empty() {
        return if restored(typed, prompt) && !shown { Press::Enter } else { Press::Leave("input") };
    }
    if auto && !shown {
        return Press::Leave("queue");
    }
    Press::Enter
}

/// Whether the conversation's last turn is the interrupt notice.
pub fn interrupted(transcript: &Value) -> bool {
    transcript
        .get("turns")
        .and_then(Value::as_array)
        .and_then(|t| t.last())
        .is_some_and(|t| t.get("kind").and_then(Value::as_str) == Some("notice") && t.get("text").and_then(Value::as_str) == Some(INTERRUPTED_NOTICE))
}

/// Whether a question of the agent's waits for an answer.
fn asking(transcript: &Value) -> bool {
    transcript.get("pending_question").is_some_and(|q| !q.is_null())
}

/// The conversation's user turns that are `text`, or hold it as lines of their own: Claude Code and
/// Antigravity make one turn of the prompts that waited. Those still in the agent's queue
/// (`deck-queued-`) are no turns yet.
pub fn user_turns_with(transcript: &Value, text: &str) -> usize {
    transcript
        .get("turns")
        .and_then(Value::as_array)
        .map(|turns| {
            turns
                .iter()
                .filter(|t| t.get("kind").and_then(Value::as_str) == Some("user"))
                .filter(|t| !t.get("id").and_then(Value::as_str).is_some_and(|id| id.starts_with("deck-queued-")))
                .filter(|t| t.get("text").and_then(Value::as_str).is_some_and(|x| holds(x, text)))
                .count()
        })
        .unwrap_or(0)
}

/// Whether `turn` is `prompt`, or some of its lines, one after the other, are: spaces left out.
fn holds(turn: &str, prompt: &str) -> bool {
    let want = squash(prompt);
    let lines: Vec<String> = turn.lines().map(squash).collect();
    !want.is_empty()
        && (0..lines.len()).any(|from| {
            let mut rest = want.as_str();
            // Not from a blank line: the same lines without it are looked at next.
            !lines[from].is_empty()
                && lines[from..].iter().any(|line| match rest.strip_prefix(line.as_str()) {
                    Some(left) => {
                        rest = left;
                        rest.is_empty()
                    }
                    None => {
                        rest = "\u{0}";
                        false
                    }
                })
        })
}

/// Whether the input box holds `prompt` and nothing else, as the box draws it: spaces, line breaks
/// and the rows a long prompt wraps over left out.
pub fn restored(typed: &str, prompt: &str) -> bool {
    let want = squash(prompt);
    !want.is_empty() && squash(typed) == want
}

fn squash(text: &str) -> String {
    text.chars().filter(|c| !c.is_whitespace()).collect()
}

/// A row that opens the agent's input box (`deck_ui::opens_box`).
fn opens_box(line: &str) -> bool {
    let t = line.trim_start().trim_start_matches('│').trim_start();
    t.starts_with('>') || t.starts_with('❯') || t.starts_with('›')
}

/// Whether the screen shows `prompt` waiting: in the rows above the agent's input box (its last
/// `›` row), below the line that says the turn was interrupted when one shows there. Codex draws
/// its queue there ("Queued follow-up inputs", "Messages to be submitted at end of turn", TRAE's
/// "Queued for next turn"), an entry per row after `↳`, cut at the screen's edge. Matched on the
/// prompt's first characters with spaces left out, so a wrapped or cut preview still matches.
pub fn queue_shows(prompt: &str, screen: &str) -> bool {
    let needle: String = squash(prompt).chars().take(NEEDLE_CHARS).collect();
    if needle.is_empty() {
        return false;
    }
    let rows: Vec<&str> = screen.lines().collect();
    let Some(end) = rows.iter().rposition(|l| opens_box(l)) else { return false };
    let region = &rows[end.saturating_sub(QUEUE_ROWS)..end];
    let from = region.iter().rposition(|l| l.to_lowercase().contains("interrupted")).map_or(0, |i| i + 1);
    let shown: String = region[from..].iter().map(|l| squash(l.trim().trim_start_matches(['│', '↳', '•', '└', '├']))).collect();
    shown.contains(&needle)
}

/// The prompt the watcher sends now in `block_id`, with the block, when one is due; called about
/// once a second for a block with [`has_waiting`] (fugue-server's block poll), which runs the
/// send off its poll ([`send_now`] with `auto`).
pub fn due(bridge: &dyn ServerBridge, block_id: &str) -> Option<(BlockSnapshot, String)> {
    let block = bridge.get_block(block_id).filter(|b| b.exited.is_none() && crate::agent_input::has_queue(b.agent.as_deref()));
    let Some(block) = block else {
        waiting().lock().remove(block_id);
        return None;
    };
    let phase = phase_of(&block);
    let turn = block.activity.as_ref().map_or(0, |a| a.turn);
    let now = Instant::now();
    {
        let mut all = waiting().lock();
        let entry = all.get_mut(block_id)?;
        entry.prompts.retain(|w| now.duration_since(w.queued_at) < KEEP);
        if entry.prompts.is_empty() {
            all.remove(block_id);
            return None;
        }
        // At work: nothing to read until it rests.
        if matches!(phase, Some(Phase::Working)) {
            for w in &mut entry.prompts {
                w.resting = None;
            }
            entry.next_read = None;
            return None;
        }
        if entry.next_read.is_some_and(|at| now < at) {
            return None;
        }
    }
    let transcript = bridge.deck_transcript(block_id, &json!({})).unwrap_or(Value::Null);
    let interrupted = interrupted(&transcript);
    let asking = asking(&transcript);
    let mut all = waiting().lock();
    let entry = all.get_mut(block_id)?;
    let mut send: Option<String> = None;
    let mut settled = true;
    entry.prompts.retain_mut(|w| {
        let delivered = user_turns_with(&transcript, &w.text) > w.before;
        match step(delivered, phase, asking, interrupted) {
            Step::Forget => return false,
            Step::Wait => w.resting = None,
            Step::Send if w.acted == Some(turn) => {}
            Step::Send => match w.resting {
                Some((t, since)) if t == turn && now.duration_since(since) >= SETTLE => {
                    // One Enter sends what the agent holds: every prompt due goes with it.
                    w.acted = Some(turn);
                    send.get_or_insert_with(|| w.text.clone());
                }
                Some((t, _)) if t == turn => settled = false,
                _ => {
                    w.resting = Some((turn, now));
                    settled = false;
                }
            },
        }
        true
    });
    // Resting with nothing to do: looked at now and then (for its log, or an interrupt);
    // after a press, only for its log.
    entry.next_read = if send.is_some() || !settled {
        None
    } else if interrupted && entry.prompts.iter().all(|w| w.acted == Some(turn)) {
        Some(now + RECHECK)
    } else {
        Some(now + IDLE_READ)
    };
    if entry.prompts.is_empty() {
        all.remove(block_id);
    }
    send.map(|text| (block, text))
}

/// 立即发送 for a prompt waiting in Codex's or TRAE's queue after an interrupted turn, and the
/// watcher's send (`auto`): the conditions read again (see the module notes), then one Enter, and
/// Ok once the screen shows the queue took it (the prompt gone from it, or the agent at work).
/// Err with what the page is told: `busy` (working or asking), `queue` (no interrupted turn, or
/// for the watcher no prompt shown queued), `input` (text in the input box, or none shows),
/// `unsent` (pressed, nothing changed), `gone`.
pub fn send_now(bridge: &dyn ServerBridge, block: &BlockSnapshot, text: &str, auto: bool) -> Result<(), &'static str> {
    let id = block.block_id.as_str();
    let typing = crate::agent_input::typing(bridge, id);
    let _typing = typing.lock();
    let fresh = bridge.get_block(id).filter(|b| b.exited.is_none()).ok_or("gone")?;
    let phase = phase_of(&fresh);
    let turn = fresh.activity.as_ref().map_or(0, |a| a.turn);
    if matches!(phase, Some(Phase::Working | Phase::Blocked)) {
        return Err("busy");
    }
    let transcript = bridge.deck_transcript(id, &json!({})).unwrap_or(Value::Null);
    if asking(&transcript) {
        return Err("busy");
    }
    if !interrupted(&transcript) {
        return Err("queue");
    }
    let (full, typed) = crate::agent_screen::read_input_box(bridge, id);
    let shown = queue_shows(text, &full);
    // Every prompt of this block waiting for this interrupt has had its press.
    let acted = || {
        if let Some(entry) = waiting().lock().get_mut(id) {
            for w in &mut entry.prompts {
                w.acted = Some(turn);
            }
        }
    };
    if !shown && typed.as_deref() == Some("") && fresh.agent.as_deref() == Some("codex") {
        if let Some(sent) = type_queued(bridge, id, text, auto) {
            acted();
            return sent;
        }
    }
    if let Press::Leave(why) = press(typed.as_deref(), shown, auto, text) {
        return Err(why);
    }
    bridge.write_block(id, b"\r").map_err(|_| "gone")?;
    acted();
    let started = Instant::now();
    while started.elapsed() < TAKEN_WAIT {
        std::thread::sleep(Duration::from_millis(100));
        let working = bridge.get_block(id).is_some_and(|b| phase_of(&b) == Some(Phase::Working));
        let (after, _) = crate::agent_screen::read_input_box(bridge, id);
        if working || (!queue_shows(text, &after) && (shown || after != full)) {
            info!(block = %id, auto, "a prompt left in the agent's queue by an interrupt was sent");
            return Ok(());
        }
    }
    Err("unsent")
}

/// The prompt taken out of the queue Codex stopped (`text`, for the watcher the first one of
/// Fugue's there) and typed. None: Codex did not give one back, and nothing was done.
fn type_queued(bridge: &dyn ServerBridge, id: &str, text: &str, auto: bool) -> Option<Result<(), &'static str>> {
    let mut wanted = vec![text.trim().to_string()];
    if auto {
        wanted.extend(waiting().lock().get(id).into_iter().flat_map(|w| &w.prompts).map(|w| w.text.clone()));
    }
    let taken = match bridge.take_queued_prompt(id, &wanted) {
        Ok(taken) => taken?,
        Err(err) => {
            warn!(block = %id, error = %err, "a prompt could not be taken out of the agent's stopped queue");
            return None;
        }
    };
    if let Err(err) = crate::agent_input::type_and_submit(bridge, id, &taken, &crate::agent_input::SubmitTiming::for_text(&taken)) {
        let back = bridge.queue_agent_prompt(id, &taken);
        warn!(block = %id, error = %err, back = back.is_ok(), "a prompt taken out of the agent's stopped queue could not be typed");
        return Some(Err("unsent"));
    }
    info!(block = %id, auto, "a prompt taken out of the agent's stopped queue was sent");
    Some(Ok(()))
}

#[cfg(test)]
#[path = "queue_after_interrupt_tests.rs"]
mod tests;
