//! Prompts typed into Antigravity (`agy`) or Cursor CLI that wait in the agent's own queue.
//!
//! Both queue a prompt typed while they work and take it up by themselves when the turn ends:
//! Antigravity all of them joined into one message, Cursor one after another. After an interrupt
//! (Ctrl+C, in Antigravity Esc too) neither does, checked with agy 1.6.4 and cursor-agent
//! 2026.12.15 (2026-12-28):
//!
//! - Antigravity puts the whole queue into its input box, in place of what stood there, under
//!   "Interrupted · What should Antigravity CLI do instead?". The next prompt typed would be glued
//!   to it.
//! - Cursor leaves it in its `follow-ups` box. Enter on the empty prompt bar sends the first, and
//!   the others follow by themselves.
//!
//! A prompt of Fugue's that an interrupt left waiting is sent by Fugue once the agent rests (user
//! decision 2026-12-20, `queue_after_interrupt` for Codex and TRAE); Claude Code sends its queue
//! itself. Here that is one Enter, by the server that typed the prompt, and only when what it
//! sends is known: Antigravity's box holds prompts Fugue typed and nothing else, or Cursor's
//! follow-ups show one of them over an empty bar. Read right before the key, after the screen has
//! been so for [`SETTLE`], and once: a press that changed nothing is not repeated.

use crate::agent_input::{can_queue, flat, typing};
use crate::dual_track::cursor_queued_messages_on_screen;
use crate::agent_screen::{agent_id, shown_rows};
use crate::ServerBridge;
use fugue_protocol::{BlockSnapshot, Phase};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};
use tracing::info;

/// How long the screen shows what an interrupt left before Enter.
const SETTLE: Duration = Duration::from_millis(900);
/// How long nothing waits on the screen before the prompts typed count as taken up.
const GONE: Duration = Duration::from_millis(2500);
/// A prompt still waiting after this long is no longer watched.
const KEEP: Duration = Duration::from_secs(12 * 3600);
/// How long the agent may take to show that a key did something.
const TAKEN_WAIT: Duration = Duration::from_secs(3);
/// How long after an interrupt Cursor may put the prompt back into its bar.
const RETURNS: Duration = Duration::from_secs(6);
/// How long a prompt sent after an interrupt waits at most for the agent to stop.
const STOP_WAIT: Duration = Duration::from_secs(3);
const POLL: Duration = Duration::from_millis(80);

#[derive(Debug, Default)]
struct Waiting {
    prompts: Vec<(String, Instant)>,
    /// Since when nothing waits on the screen.
    absent: Option<Instant>,
    /// Since when the screen shows what an interrupt left.
    left: Option<Instant>,
    /// Enter was pressed for what the screen shows.
    acted: bool,
}

fn waiting() -> &'static Mutex<HashMap<String, Waiting>> {
    static W: OnceLock<Mutex<HashMap<String, Waiting>>> = OnceLock::new();
    W.get_or_init(Default::default)
}

fn queues_typed(agent: &str) -> bool {
    matches!(agent, "agy" | "cursor")
}

/// `text` was typed into the agent in `block` and submitted: watched while it may wait.
pub(crate) fn note_typed(block: &BlockSnapshot, text: &str) {
    if !queues_typed(&agent_id(block)) || !can_queue(text) {
        return;
    }
    let mut all = waiting().lock();
    let entry = all.entry(block.block_id.clone()).or_default();
    entry.prompts.push((text.trim().to_string(), Instant::now()));
    entry.absent = None;
}

/// Whether prompts typed into `block_id` may still wait there.
pub fn has_waiting(block_id: &str) -> bool {
    waiting().lock().contains_key(block_id)
}

fn prompts(block_id: &str) -> Vec<String> {
    waiting().lock().get(block_id).map(|w| w.prompts.iter().map(|(text, _)| text.clone()).collect()).unwrap_or_default()
}

/// What the agent's screen shows of the prompts typed into it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Look {
    /// An interrupt left them there, and Enter sends them.
    Left,
    /// None waits.
    Nothing,
    /// Anything else: they wait behind the turn, the box holds other text, a dialog is up.
    Other,
}

fn look(bridge: &dyn ServerBridge, block: &BlockSnapshot, prompts: &[String]) -> Look {
    let phase = block.activity.as_ref().map(|a| a.phase);
    if phase == Some(Phase::Blocked) {
        return Look::Other;
    }
    let shown = Screen::of(bridge, &block.block_id);
    if agent_id(block) == "agy" {
        // Its phase stays `working` while something runs in the background: the screen says it.
        return match agy_box(&shown) {
            Some(input) if input.text.is_empty() && !agy_queue_shown(&shown.full) => Look::Nothing,
            Some(input) if input.interrupted && run_in_box(&input, prompts).is_some() => Look::Left,
            _ => Look::Other,
        };
    }
    match follow_ups(&shown.full) {
        None if shown.full.lines().any(|l| l.trim_start().starts_with('→')) => Look::Nothing,
        Some(ups) if phase != Some(Phase::Working) && !ups.running && ups.enter_sends && ups.shows_one_of(prompts) => Look::Left,
        _ => Look::Other,
    }
}

/// Whether the prompts an interrupt left in `block_id` are to be sent now ([`send_left`], off the
/// caller's poll); called about once a second for a block with [`has_waiting`].
pub fn due(bridge: &dyn ServerBridge, block_id: &str) -> bool {
    let block = bridge.get_block(block_id).filter(|b| b.exited.is_none() && queues_typed(&agent_id(b)));
    let Some(block) = block else {
        waiting().lock().remove(block_id);
        return false;
    };
    let look = look(bridge, &block, &prompts(block_id));
    let now = Instant::now();
    let mut all = waiting().lock();
    let Some(entry) = all.get_mut(block_id) else { return false };
    entry.prompts.retain(|(_, at)| now.duration_since(*at) < KEEP);
    if look != Look::Nothing {
        entry.absent = None;
    }
    match look {
        Look::Left if entry.acted => {}
        Look::Left => {
            if now.duration_since(*entry.left.get_or_insert(now)) >= SETTLE {
                entry.acted = true;
                return true;
            }
        }
        _ => (entry.left, entry.acted) = (None, false),
    }
    let taken = look == Look::Nothing && now.duration_since(*entry.absent.get_or_insert(now)) >= GONE;
    if taken || entry.prompts.is_empty() {
        all.remove(block_id);
    }
    false
}

/// Enter for the prompts an interrupt left in `block_id`, when the screen still shows them so.
pub fn send_left(bridge: &dyn ServerBridge, block_id: &str) -> Result<(), &'static str> {
    let turn = typing(bridge, block_id);
    let _turn = turn.lock();
    let block = bridge.get_block(block_id).filter(|b| b.exited.is_none()).ok_or("gone")?;
    if look(bridge, &block, &prompts(block_id)) != Look::Left {
        return Err("queue");
    }
    if agent_id(&block) == "agy" {
        enter_agy_box(bridge, block_id)?;
    } else {
        enter_follow_up(bridge, block_id)?;
    }
    info!(block = %block_id, "prompts left waiting by an interrupt were sent");
    Ok(())
}

fn wait_until(max: Duration, mut ok: impl FnMut() -> bool) -> bool {
    let until = Instant::now() + max;
    loop {
        std::thread::sleep(POLL);
        if ok() {
            return true;
        }
        if Instant::now() >= until {
            return false;
        }
    }
}

/// A terminal's screen: its rows, the same without what is drawn faint, and the cursor's row.
struct Screen {
    full: String,
    typed: String,
    cursor: Option<usize>,
}

impl Screen {
    fn of(bridge: &dyn ServerBridge, id: &str) -> Self {
        let vt = bridge.capture_vt(id);
        let cursor = vt.as_ref().ok().filter(|vt| !vt.is_empty()).and_then(|vt| crate::claude_side_chat::cells(&String::from_utf8_lossy(vt)).1);
        let (full, typed) = shown_rows(vt, || bridge.capture_viewport(id, false).unwrap_or_default());
        Self { full, typed, cursor: cursor.map(|(row, _)| row) }
    }
}

/// Whether the agent's screen shows a turn at work, which an interrupt would stop.
pub(crate) fn turn_runs(bridge: &dyn ServerBridge, block: &BlockSnapshot) -> bool {
    let shown = Screen::of(bridge, &block.block_id);
    if agent_id(block) == "agy" {
        return agy_box(&shown).is_some_and(|input| input.working);
    }
    shown.full.lines().any(|row| row.contains(CURSOR_STOPS))
}

/// Returns once the agent has stopped after an interrupt, or [`STOP_WAIT`] is over.
pub(crate) fn wait_for_stop(bridge: &dyn ServerBridge, id: &str) {
    // Twice in a row: one look may meet a screen that is being drawn.
    let mut still = 0;
    wait_until(STOP_WAIT, || {
        let runs = bridge.get_block(id).filter(|b| b.exited.is_none()).is_some_and(|b| turn_runs(bridge, &b));
        still = if runs { 0 } else { still + 1 };
        still == 2
    });
}

// MARK: - Antigravity

/// Antigravity's input box, the rows between two rules, the first opened by `>`.
#[derive(Debug, PartialEq, Eq)]
struct AgyBox {
    text: String,
    /// Its upper rows are scrolled out ("↑ 12 more lines").
    scrolled: bool,
    /// The line over it says that the turn was interrupted.
    interrupted: bool,
    /// A turn's spinner stands over it ("⣾ Running command... 2s").
    working: bool,
}

fn agy_box(screen: &Screen) -> Option<AgyBox> {
    let rows: Vec<&str> = screen.full.lines().collect();
    let rule = |row: &str| Some(row.trim_end().chars().count()).filter(|n| *n >= 10 && row.trim_end().chars().all(|c| c == '─'));
    let bottom = rows.iter().rposition(|r| rule(r).is_some())?;
    let top = rows[..bottom].iter().rposition(|r| rule(r).is_some())?;
    // Two rules of the conversation, with a dialog in the box's place, differ in length, and the
    // cursor is not between them.
    if rule(rows[top]) != rule(rows[bottom]) || !rows.get(top + 1)?.starts_with('>') || !screen.cursor.is_none_or(|row| (top + 1..bottom).contains(&row)) {
        return None;
    }
    let mut lines: Vec<&str> = screen.typed.lines().skip(top + 1).take(bottom - top - 1).map(|l| l.trim_end()).collect();
    lines[0] = lines[0].strip_prefix('>').unwrap_or(lines[0]);
    let more = lines[0].trim();
    let scrolled = more.starts_with('↑') && more.contains("more line");
    if scrolled {
        lines.remove(0);
    }
    let text = lines.iter().map(|l| l.strip_prefix("  ").or(l.strip_prefix(' ')).unwrap_or(l)).collect::<Vec<_>>().join("\n").trim().to_string();
    let interrupted = rows[..top].iter().rev().find(|r| !r.trim().is_empty()).is_some_and(|r| r.contains("Interrupted"));
    let working = !interrupted && rows[..top].iter().any(|r| r.starts_with(|c| ('\u{2800}'..='\u{28ff}').contains(&c)));
    Some(AgyBox { text, scrolled, interrupted, working })
}

/// Antigravity shows its queue over the box: "▸ fix it (alt+m to send immediately)".
fn agy_queue_shown(screen: &str) -> bool {
    flat(screen).contains("(alt+mtosend")
}

/// The run of `prompts`, one after another, that the box holds with nothing else.
fn run_in_box(input: &AgyBox, prompts: &[String]) -> Option<std::ops::Range<usize>> {
    let runs = (0..prompts.len()).flat_map(|from| (from + 1..=prompts.len()).rev().map(move |to| from..to));
    runs.into_iter().find(|run| crate::interrupt::is_prompt(&input.text, input.scrolled, &prompts[run.clone()].join("\n")))
}

fn enter_agy_box(bridge: &dyn ServerBridge, id: &str) -> Result<(), &'static str> {
    bridge.write_block(id, b"\r").map_err(|_| "gone")?;
    let taken = wait_until(TAKEN_WAIT, || agy_box(&Screen::of(bridge, id)).is_some_and(|input| input.text.is_empty()));
    taken.then_some(()).ok_or("unsent")
}

/// Send Now: Alt+M has Antigravity take its whole queue after the current step. What an interrupt
/// put into the box goes with Enter.
pub(crate) fn agy_send_now(bridge: &dyn ServerBridge, id: &str) -> Result<(), &'static str> {
    let turn = typing(bridge, id);
    let _turn = turn.lock();
    let shown = Screen::of(bridge, id);
    let input = agy_box(&shown).ok_or("input")?;
    if !input.text.is_empty() {
        run_in_box(&input, &prompts(id)).ok_or("input")?;
        return enter_agy_box(bridge, id);
    }
    if !agy_queue_shown(&shown.full) {
        return Err("queue");
    }
    bridge.write_block(id, b"\x1bm").map_err(|_| "gone")?;
    wait_until(TAKEN_WAIT, || !agy_queue_shown(&Screen::of(bridge, id).full)).then_some(()).ok_or("unsent")
}

/// Edit: ↑ takes Antigravity's whole queue into its box; its text is the answer, and the box is
/// emptied again.
pub(crate) fn agy_edit(bridge: &dyn ServerBridge, id: &str) -> Result<String, &'static str> {
    let turn = typing(bridge, id);
    let _turn = turn.lock();
    let shown = Screen::of(bridge, id);
    if !agy_box(&shown).ok_or("input")?.text.is_empty() {
        return Err("input");
    }
    if !agy_queue_shown(&shown.full) {
        return Err("queue");
    }
    bridge.write_block(id, b"\x1b[A").map_err(|_| "gone")?;
    let mut taken = None;
    wait_until(TAKEN_WAIT, || {
        let shown = Screen::of(bridge, id);
        taken = agy_box(&shown).filter(|input| !input.text.is_empty() && !agy_queue_shown(&shown.full));
        taken.is_some()
    });
    let input = taken.ok_or("queue")?;
    let texts = prompts(id);
    let text = match run_in_box(&input, &texts) {
        Some(run) => texts[run].join("\n"),
        None if !input.scrolled && !input.text.contains("[Pasted text #") => input.text.clone(),
        // Not all of it can be read: back into the queue.
        None => {
            let _ = bridge.write_block(id, b"\r");
            return Err("unread");
        }
    };
    if !erase_agy_box(bridge, id, &text) {
        return Err("input");
    }
    waiting().lock().remove(id);
    Ok(text)
}

/// Empties Antigravity's box before a prompt is typed. Prompts of Fugue's that an interrupt put
/// there are sent first. False: no box shows. Err: it holds them among other text, or stays full.
pub(crate) fn empty_agy_box(bridge: &dyn ServerBridge, id: &str) -> Result<bool, &'static str> {
    let Some(input) = agy_box(&Screen::of(bridge, id)) else { return Ok(false) };
    if input.text.is_empty() {
        return Ok(true);
    }
    let texts = prompts(id);
    if run_in_box(&input, &texts).is_some() {
        return enter_agy_box(bridge, id).map(|()| true);
    }
    let text = flat(&input.text);
    if texts.iter().any(|prompt| text.contains(&flat(prompt))) {
        return Err("input");
    }
    erase_agy_box(bridge, id, &input.text).then_some(true).ok_or("input")
}

/// Backspaces until the box is empty; the cursor stands at its end. A text scrolled out of the
/// box shows as those below it go.
fn erase_agy_box(bridge: &dyn ServerBridge, id: &str, text: &str) -> bool {
    let mut count = text.chars().count() + 8;
    let mut last = String::new();
    for _ in 0..12 {
        if bridge.write_block(id, &vec![0x7f; count]).is_err() {
            return false;
        }
        // It may still be deleting: looked at until it is empty or stands still.
        let mut still = 0;
        let empty = wait_until(TAKEN_WAIT, || {
            let Some(now) = agy_box(&Screen::of(bridge, id)).map(|input| input.text) else { return false };
            still = if now == last { still + 1 } else { 0 };
            last = now;
            last.is_empty() || still >= 4
        }) && last.is_empty();
        if empty {
            return true;
        }
        count = last.chars().count() + 8;
    }
    false
}

// MARK: - Cursor CLI

/// Beside Cursor's prompt bar while a turn runs.
const CURSOR_STOPS: &str = "ctrl+c to stop";

/// Cursor's `follow-ups` box.
struct FollowUps {
    items: Vec<String>,
    /// Its tip row offers Enter for the first one: the prompt bar is empty, and no row is being
    /// edited ("enter send now · ↑ select/edit · esc cancel"; "enter steer", "enter interrupt and
    /// send").
    enter_sends: bool,
    /// The first one is on its way into the running turn.
    steering: bool,
    /// The bar offers to stop a running turn.
    running: bool,
}

fn follow_ups(screen: &str) -> Option<FollowUps> {
    let items = cursor_queued_messages_on_screen(screen)?;
    let rows: Vec<&str> = screen.lines().map(str::trim).collect();
    let top = rows.iter().rposition(|r| r.starts_with('┌') && r.to_lowercase().contains("follow-ups"))?;
    let inside: String = rows[top + 1..].iter().take_while(|r| !r.starts_with('└')).map(|r| flat(r)).collect();
    Some(FollowUps {
        items,
        enter_sends: inside.contains("enter") && inside.contains("·↑select/edit"),
        steering: inside.contains("·steering"),
        running: rows.iter().any(|r| r.contains(CURSOR_STOPS)),
    })
}

impl FollowUps {
    /// The box joins a prompt's lines, may cut it, and shows a paste as a token.
    fn is(shown: &str, prompt: &str) -> bool {
        let start = |text: &str| flat(text).chars().take(24).collect::<String>();
        let shown = start(shown);
        match shown.split_once('…') {
            Some((kept, _)) => !kept.is_empty() && flat(prompt).starts_with(kept),
            None => shown == start(prompt) || shown.starts_with("[Pastedtext"),
        }
    }

    fn shows_one_of(&self, prompts: &[String]) -> bool {
        self.items.iter().any(|shown| prompts.iter().any(|prompt| Self::is(shown, prompt)))
    }
}

/// The text in Cursor's prompt bar: the row its "→" opens and those under it, four columns in.
/// None when no bar shows.
fn cursor_bar(screen: &Screen) -> Option<String> {
    let rows: Vec<&str> = screen.full.lines().collect();
    let at = rows.iter().rposition(|r| r.trim_start().starts_with('→')).filter(|at| rows.len() - at <= 20)?;
    Some(crate::agent_screen::cursor_bar_text(&screen.typed, at))
}

/// Whether Cursor's `follow-ups` box holds one of `prompts` over an empty bar.
pub(crate) fn cursor_holds(bridge: &dyn ServerBridge, id: &str, prompts: &[String]) -> bool {
    follow_ups(&Screen::of(bridge, id).full).is_some_and(|ups| ups.enter_sends && ups.shows_one_of(prompts))
}

/// Cursor puts the prompt that an interrupt stopped before its answer back into the bar: deleted
/// when it is one of `prompts` and follow-ups wait, which [`due`] then sends. Watched for
/// [`RETURNS`], as long as the terminal gets no other input (`only`, `interrupt::delete_returned`).
pub(crate) fn delete_returned_from_bar(bridge: &dyn ServerBridge, id: &str, prompts: &[String], only: &dyn Fn(u64) -> bool) {
    let until = Instant::now() + RETURNS;
    let mut own = 0;
    while Instant::now() < until && only(own) {
        std::thread::sleep(POLL);
        let shown = Screen::of(bridge, id);
        let Some(ups) = follow_ups(&shown.full) else { return };
        if ups.enter_sends {
            if own > 0 {
                info!(block = %id, "deleted the interrupted prompt from Cursor's prompt bar");
                return;
            }
            continue;
        }
        let Some(text) = cursor_bar(&shown).filter(|text| own > 0 || prompts.iter().any(|p| flat(p) == flat(text))) else { continue };
        let turn = typing(bridge, id);
        let _turn = turn.lock();
        if own < 4 && only(own) && bridge.write_block(id, &vec![0x7f; text.chars().count() + 8]).is_ok() {
            own += 1;
            std::thread::sleep(Duration::from_millis(250));
        }
    }
}

fn enter_follow_up(bridge: &dyn ServerBridge, id: &str) -> Result<(), &'static str> {
    let before = follow_ups(&Screen::of(bridge, id).full).ok_or("queue")?;
    bridge.write_block(id, b"\r").map_err(|_| "gone")?;
    let taken = wait_until(TAKEN_WAIT, || {
        follow_ups(&Screen::of(bridge, id).full).is_none_or(|now| now.items.len() < before.items.len() || now.items[0] != before.items[0] || now.steering)
    });
    taken.then_some(()).ok_or("unsent")
}

/// Send Now: Enter on the empty bar sends the first follow-up, `text` when given (`first`: it is
/// not the first one).
pub(crate) fn cursor_send_now(bridge: &dyn ServerBridge, id: &str, text: &str) -> Result<(), &'static str> {
    let turn = typing(bridge, id);
    let _turn = turn.lock();
    let ups = follow_ups(&Screen::of(bridge, id).full).ok_or("queue")?;
    if !ups.enter_sends {
        return Err("input");
    }
    if !text.trim().is_empty() && !FollowUps::is(&ups.items[0], text) {
        return Err("first");
    }
    enter_follow_up(bridge, id)
}

#[cfg(test)]
#[path = "typed_queue_tests.rs"]
mod tests;
