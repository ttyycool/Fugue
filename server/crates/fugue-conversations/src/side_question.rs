//! Side questions (`/btw`) of the coding agents: asked while the main turn goes on and answered apart
//! from the conversation. Fugue Agents and the Web Shell show the one of a terminal in a card of its
//! own ([`current`]), and what is sent to the conversation must not land in it ([`leave`]).
//!
//! What each one does with `/btw <question>` (looked at in the real programs, 2026-12):
//! - Claude Code and Codex open a side chat, which goes on for as long as the user asks: a pane with
//!   an input of its own (`side_chats`).
//! - Claude Code asked in a terminal of less than 110 columns, and before 2.1.354 in any, draws a panel
//!   in its input box's place: the session's questions, the shown one bold, and its answer from the
//!   top, scrolled with ↑/↓. Nothing can be asked on. It takes the keys until Esc (`c`, `f`, `x` copy,
//!   fork, clear its history).
//! - TRAE 0.226 draws a panel above its input box: the session's questions, the shown one not
//!   faint, and its answer, scrolled to the end; ↑/↓ scroll it row by row. It takes the keys (`c`
//!   copies, `x` clears its history) until Esc.
//! - Cursor CLI 2026.12 draws the answer in the input box's place, all of it: a long one runs into
//!   the scrollback. Any key that types closes the panel and goes no further, a pasted prompt too.
//! - Antigravity 1.6 draws a card above its input box, which stays in use; a long answer is cut
//!   until Tab, then scrolled with PgDn, its rows numbered.
//!
//! The panels are not written to disk: the answer is read off the screen while it shows, by
//! scrolling where it is longer. The card stands for the panel: closed on either side, by the user,
//! it is gone on both. One that a prompt of the user's took away ([`leave`]) keeps what it said.

use crate::claude_side_chat::{cells, is_wide, wait};
use crate::side_chats::{self, Chats, Exchange, Waits};
use crate::ServerBridge;
use fugue_protocol::BlockSnapshot;
use parking_lot::Mutex;
use serde::Serialize;
use std::collections::HashMap;
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

/// `server.info` / `server.version` feature: `block.side_question {block_id, op}`.
pub const FEATURE: &str = "side_question.v1";

/// How long a question just sent may go without its panel showing.
const PANEL_GRACE: Duration = Duration::from_secs(5);
/// How long an answer is scrolled for, at most, to read all of it.
const SCROLL_LIMIT: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Asking,
    Answered,
    /// Closed before an answer was seen, stopped, or not taken by the agent.
    Unanswered,
}

/// The latest side question of a terminal, as clients show it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct SideQuestion {
    pub id: String,
    pub question: String,
    pub state: State,
    pub answer: String,
    /// `answer` is Markdown (from the log), not the terminal's rendering of it.
    pub markdown: bool,
    /// Longer than what was read of it.
    pub partial: bool,
    /// More of the answer may come.
    pub streaming: bool,
    /// The agent's panel is open in the terminal (never for Codex, whose side chat may stay).
    pub panel_open: bool,
    /// The conversation went on since.
    pub followed: bool,
    /// A side chat, open in the terminal for as long as this is told: gone there, it is gone here, and
    /// closing it here closes it there (`side_chats`).
    pub chat: bool,
    /// It can be asked on.
    pub asks: bool,
    /// Why the answer to the last question is not here though the terminal may show it.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub waits: Option<Waits>,
    /// Every question of a side chat, the last one (`question`, `answer`) too.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub exchanges: Vec<Exchange>,
}

/// A side question's text: `/btw <question>`.
pub fn asked_in(text: &str) -> Option<&str> {
    let rest = text.trim().strip_prefix("/btw")?;
    let question = rest.trim();
    (rest.starts_with(char::is_whitespace) && !question.is_empty()).then_some(question)
}

/// The agents whose side questions are read here.
pub fn agent_of(block: &BlockSnapshot) -> Option<&'static str> {
    let id = crate::agent_screen::agent_id(block);
    ["claude", "codex", "traex", "cursor", "agy"].into_iter().find(|a| *a == id)
}

struct Kept {
    item: SideQuestion,
    asked_at: Instant,
    /// The main conversation's turn count then (`activity.turn`).
    turn: u64,
    /// Its panel was on the screen.
    seen: bool,
    changed_at: Instant,
    /// The whole answer was read, or could not be.
    read: bool,
}

impl Kept {
    fn new(question: &str, turn: u64, now: Instant) -> Self {
        let item = SideQuestion {
            id: new_id(),
            question: question.to_string(),
            state: State::Asking,
            answer: String::new(),
            markdown: false,
            partial: false,
            streaming: true,
            panel_open: false,
            followed: false,
            chat: false,
            asks: false,
            waits: None,
            exchanges: Vec::new(),
        };
        Self { item, asked_at: now, turn, seen: false, changed_at: now, read: false }
    }

    fn ended(&mut self) {
        self.item.panel_open = false;
        self.item.streaming = false;
        if self.item.state == State::Asking {
            self.item.state = State::Unanswered;
        }
    }
}

/// Not the same after a restart of the server, which clients would take for one they know.
pub(crate) fn new_id() -> String {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let started = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
    format!("btw-{started}-{}", NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed))
}

/// What is known of one terminal. The first lock is held while keys are typed for the panel, so that
/// two clients never scroll it at once, nor a prompt goes in between.
#[derive(Default)]
struct Slot {
    panel: Mutex<Option<Kept>>,
    chats: Mutex<Chats>,
}

fn slot(block_id: &str) -> Arc<Slot> {
    static SLOTS: OnceLock<Mutex<HashMap<String, Arc<Slot>>>> = OnceLock::new();
    let mut slots = SLOTS.get_or_init(Default::default).lock();
    if slots.len() > 512 {
        slots.retain(|_, s| Arc::strong_count(s) > 1 || s.panel.lock().is_some() || !s.chats.lock().is_empty());
    }
    slots.entry(block_id.to_string()).or_default().clone()
}

fn turn(block: &BlockSnapshot) -> u64 {
    block.activity.as_ref().map_or(0, |a| a.turn as u64)
}

/// What a client asks of a terminal's side question.
#[derive(Debug, Clone, Copy, Default)]
pub struct Request<'a> {
    /// `read` (the default) gives it (null without one), `dismiss` closes it in the terminal and
    /// forgets it, `close` (older clients) closes the agent's panel and keeps what it said (a side
    /// chat goes with its pane), `ask` asks on in a side chat, `leave` gives the keys back to the conversation,
    /// before a client types into its input box.
    pub op: &'a str,
    /// The one the client shows, for `dismiss`, `close` and `ask`: another one is left alone.
    pub id: &'a str,
    /// What to `ask`.
    pub text: &'a str,
}

/// The answer to a client: `{side_question, refused?}` (`side_chats::Refused`). Blocking.
pub fn request(bridge: &dyn ServerBridge, block_id: &str, request: Request<'_>) -> anyhow::Result<serde_json::Value> {
    if let Some(answer) = bridge.side_question_elsewhere(block_id, request) {
        return answer;
    }
    let block = bridge.get_block(block_id).ok_or_else(|| anyhow::anyhow!("block not found: {block_id}"))?;
    let slot = slot(block_id);
    // Claude Code has both: what shows now says which one is meant.
    let shows = |id: &str| current(bridge, &block).filter(|q| id.is_empty() || q.id == id);
    let chats = agent_of(&block).filter(|a| side_chats::has_chats(a));
    let mut refused = None;
    match request.op {
        "" | "read" => {}
        "dismiss" | "close" => match (shows(request.id), chats) {
            (Some(q), Some(agent)) if q.chat => refused = side_chats::close(bridge, &block, agent, &slot.chats, &q.id)?,
            (Some(_), _) => {
                close(bridge, &block)?;
                if request.op == "dismiss" {
                    *slot.panel.lock() = None;
                }
            }
            (None, _) => {}
        },
        "ask" => match (shows(request.id), chats) {
            (Some(q), Some(agent)) if q.chat => refused = side_chats::ask(bridge, &block, agent, &slot.chats, &q.id, request.text)?,
            _ => refused = Some(side_chats::Refused::Gone),
        },
        "leave" => leave(bridge, &block)?,
        other => anyhow::bail!("bad_request: unknown op {other}"),
    }
    // `chats`: null means that the terminal shows none, which an older server's does not.
    let mut answer = serde_json::json!({ "side_question": current(bridge, &block), "chats": true });
    if let Some(why) = refused {
        answer["refused"] = serde_json::json!(why);
    }
    Ok(answer)
}

/// The latest side question of the terminal, asked from a client or in the terminal itself. An
/// answer longer than its panel is read by scrolling the panel, once. Blocking.
pub fn current(bridge: &dyn ServerBridge, block: &BlockSnapshot) -> Option<SideQuestion> {
    let agent = agent_of(block)?;
    let slot = slot(&block.block_id);
    if agent == "codex" {
        return slot.chats.lock().told(bridge, block, agent);
    }
    let mut kept = slot.panel.lock();
    refresh(bridge, block, agent, &mut kept);
    if agent == "claude" && !kept.as_ref().is_some_and(|k| k.item.panel_open) {
        // A side chat, unless what was asked got a panel.
        if let Some(chat) = slot.chats.lock().told(bridge, block, agent) {
            if chat.asks {
                *kept = None;
            }
            return Some(chat);
        }
    } else if agent == "claude" {
        slot.chats.lock().not_a_pane();
    }
    kept.as_ref().filter(|k| k.seen || agent != "claude").map(|k| k.item.clone())
}

fn refresh(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str, kept: &mut Option<Kept>) {
    let mut panel = read_panel(bridge, block, agent);
    if panel.is_none() && kept.as_ref().is_some_and(|k| k.seen && k.item.panel_open) {
        // Closed, or only half drawn again.
        wait(Duration::from_millis(250), || {
            panel = read_panel(bridge, block, agent);
            panel.is_some()
        });
    }
    let now = Instant::now();
    take_panel(kept, panel, agent, turn(block), now);
    if let Some(k) = kept.as_mut() {
        if k.item.panel_open && !k.item.streaming && !k.read {
            read_whole(bridge, block, agent, k);
        }
        if agent == "cursor" && k.item.panel_open {
            // Its state is read off the screen, where answering a side question counts as a turn;
            // its input box is not there meanwhile, so nothing else was asked.
            k.turn = turn(block);
        }
        k.item.followed |= turn(block) > k.turn;
    }
}

/// `text` was typed into the terminal and submitted: a side question, or the conversation's next
/// prompt.
pub fn submitted(bridge: &dyn ServerBridge, block: &BlockSnapshot, text: &str) {
    let Some(agent) = agent_of(block) else { return };
    let slot = slot(&block.block_id);
    let Some(question) = asked_in(text) else {
        slot.chats.lock().followed();
        if let Some(k) = slot.panel.lock().as_mut() {
            k.item.followed = true;
        }
        return;
    };
    let mut asked = Kept::new(question, turn(block), Instant::now());
    if side_chats::has_chats(agent) {
        slot.chats.lock().opened(&asked.item.id, question);
    } else {
        asked.item.panel_open = true;
    }
    if agent != "codex" {
        *slot.panel.lock() = Some(asked);
    }
    // The side chat takes the keys, and Codex names the terminal and its state after it: it answers
    // all the same with the conversation back in front.
    let inside = || match agent {
        "codex" => codex_rests(bridge, &block.block_id, Duration::from_secs(1)) == Some(true),
        _ => crate::claude_side_chat::shown(bridge, &block.block_id).is_some_and(|p| p.focused),
    };
    let panel = || agent == "claude" && read_panel(bridge, block, agent).is_some();
    if !side_chats::has_chats(agent) {
        return;
    }
    let refused = || agent == "codex" && side_chats::codex_refused(&shown(bridge, &block.block_id));
    if wait(Duration::from_secs(4), || inside() || panel() || refused()) {
        if refused() {
            slot.chats.lock().too_early();
        }
        if let Some(Err(err)) = (!panel()).then(|| leave(bridge, block)) {
            tracing::warn!(block = %block.block_id, error = %err, "the side chat keeps the keys");
        }
    } else if agent == "codex" {
        // Not taken. Should it only be slow, its log says so later.
        slot.chats.lock().not_opened();
    }
}

/// Before anything is typed for the conversation: its input box gets the keys back from the side
/// question. What its panel shows is read first. An error when it keeps them: nothing is to be
/// typed then. Blocking.
pub fn leave(bridge: &dyn ServerBridge, block: &BlockSnapshot) -> anyhow::Result<()> {
    let Some(agent) = agent_of(block) else { return Ok(()) };
    if agent == "codex" {
        return leave_codex(bridge, &block.block_id);
    }
    if agent == "claude" {
        crate::claude_side_chat::leave(bridge, &block.block_id)?;
    }
    // Antigravity's input box is in use beside its card.
    if agent != "agy" {
        close(bridge, block)?;
    }
    Ok(())
}

/// Closes the agent's panel, when one shows. Esc, the only key most have for it, would interrupt the turn if the panel were gone: it is sent once, right after the panel was seen.
pub fn close(bridge: &dyn ServerBridge, block: &BlockSnapshot) -> anyhow::Result<()> {
    let Some(agent) = agent_of(block).filter(|a| *a != "codex") else { return Ok(()) };
    let slot = slot(&block.block_id);
    let mut kept = slot.panel.lock();
    let open = || read_panel(bridge, block, agent).is_some();
    if !open() {
        return Ok(());
    }
    refresh(bridge, block, agent, &mut kept);
    // The last chance to read all of it.
    if let Some(k) = kept.as_mut().filter(|k| k.item.state == State::Answered && !k.read) {
        read_whole(bridge, block, agent, k);
    }
    if !open() {
        return Ok(());
    }
    // Cursor's "any key" is one that types a character.
    bridge.write_block(&block.block_id, if agent == "cursor" { b" " } else { b"\x1b" })?;
    if !wait(Duration::from_millis(1500), || !open()) {
        anyhow::bail!("the agent's /btw panel stays open in the terminal; nothing was sent");
    }
    if agent == "cursor" {
        // The space, should the panel have been gone and the input box have taken it.
        bridge.write_block(&block.block_id, b"\x7f")?;
    }
    if let Some(k) = kept.as_mut() {
        k.ended();
    }
    Ok(())
}

fn shown(bridge: &dyn ServerBridge, block_id: &str) -> String {
    bridge.capture_vt(block_id).map(|vt| String::from_utf8_lossy(&vt).into_owned()).unwrap_or_default()
}

// MARK: - Codex's side chat

/// Whether Codex's side chat has the keys, on a screen as `capture_vt` gives it; None when none
/// shows. Its first row holds the side chats' tabs (`Side chat  ×   +  ›`), from the pane's divider
/// on, or from the first column where the pane takes the whole of a narrow terminal.
fn codex_pane(vt: &str) -> Option<bool> {
    let (rows, cursor) = cells(vt);
    let top = rows.first()?;
    let text: String = top.iter().flatten().collect();
    let text = text.trim_end();
    if !text.ends_with('›') || !text.contains('×') || !text.contains('+') {
        return None;
    }
    let divider = top.iter().rposition(|c| *c == Some('│')).filter(|d| {
        rows.iter().take(6).all(|r| r.get(*d).copied().flatten() == Some('│'))
    });
    Some(divider.map_or(true, |d| cursor.is_some_and(|(_, column)| column > d)))
}

/// [`codex_pane`] once the screen has come to rest: Codex slides the pane in with its cursor hidden
/// and anywhere, and a half-drawn frame says that the conversation has the keys when it has not.
/// Two readings alike with the cursor showing; the last one when there are none within `limit`
/// (a dialog of the conversation's hides the cursor for good).
fn codex_rests(bridge: &dyn ServerBridge, block_id: &str, limit: Duration) -> Option<bool> {
    let started = Instant::now();
    let mut before = None;
    loop {
        let vt = shown(bridge, block_id);
        let now = codex_pane(&vt);
        let hidden = vt.rfind("\x1b[?25l").is_some_and(|off| vt.rfind("\x1b[?25h").is_none_or(|on| on < off));
        if (!hidden && before == Some(now)) || started.elapsed() >= limit {
            return now;
        }
        before = (!hidden).then_some(now);
        std::thread::sleep(Duration::from_millis(60));
    }
}

/// The keys back to Codex's conversation: ⌃X c (Focus Main Composer), again where a Codex that was
/// still opening the pane dropped it, then ⌃/ (switch). The side chat stays open.
fn leave_codex(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<()> {
    if !side_chats::codex_put_away(bridge, block_id)? {
        anyhow::bail!("Codex's side pane has the keyboard and did not give it back; nothing was sent");
    }
    let inside = || codex_rests(bridge, block_id, Duration::from_secs(1)) == Some(true);
    if !inside() {
        return Ok(());
    }
    let main: &[&[u8]] = &[b"\x18", b"c"];
    for keys in [main, main, &[b"\x1f"]] {
        for key in keys {
            bridge.write_block(block_id, key)?;
            std::thread::sleep(Duration::from_millis(40));
        }
        if wait(Duration::from_millis(2000), || !inside()) {
            return Ok(());
        }
    }
    anyhow::bail!("Codex's /btw side chat has the keyboard and did not give it back; nothing was sent")
}

// MARK: - The panels

/// A side question's panel as the terminal shows it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct Panel {
    question: String,
    /// The question is cut where its row ends.
    cut_question: bool,
    /// The panel says that it still answers; None where it does not tell.
    answering: Option<bool>,
    /// The answer's rows on screen, without the indent.
    rows: Vec<String>,
    /// The columns they are wrapped to.
    width: usize,
    /// Antigravity: the rows shown of how many, once the card is expanded.
    range: Option<(usize, usize, usize)>,
    /// Antigravity: cut until Tab.
    truncated: bool,
    /// Claude Code: there are rows below.
    below: bool,
}

fn read_panel(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str) -> Option<Panel> {
    let columns = block.cols as usize;
    if agent == "cursor" {
        // With the scrollback, which a long answer runs into; the cheaper look at the screen first.
        let screen = bridge.capture_viewport(&block.block_id, false).ok()?;
        cursor_ends(&screen)?;
        return cursor_panel(&bridge.capture_plain(&block.block_id, false).ok()?, columns);
    }
    let vt = shown(bridge, &block.block_id);
    let (full, bright) = crate::agent_screen::vt_rows(&vt);
    match agent {
        "agy" => agy_card(&full, columns),
        "claude" => claude_panel(&full, &bright),
        _ => trae_panel(&full, &bright, columns),
    }
}

/// Rows without the blank ones at both ends.
fn trimmed(rows: impl Iterator<Item = String>) -> Vec<String> {
    let mut rows: Vec<String> = rows.map(|r| r.trim_end().to_string()).skip_while(|r| r.is_empty()).collect();
    while rows.last().is_some_and(|r| r.is_empty()) {
        rows.pop();
    }
    rows
}

/// The row of Cursor CLI's `Press any key to dismiss`, when nothing follows it.
fn cursor_ends(text: &str) -> Option<usize> {
    let rows: Vec<&str> = text.lines().collect();
    let last = rows.iter().rposition(|r| !r.trim().is_empty())?;
    (rows[last].trim() == "Press any key to dismiss").then_some(last)
}

fn cursor_panel(text: &str, columns: usize) -> Option<Panel> {
    let end = cursor_ends(text)?;
    let rows: Vec<&str> = text.lines().take(end).collect();
    // Every row of it is behind a bar in the second column, which plain text shows as a blank.
    let from = rows.iter().rposition(|r| !r.trim().is_empty() && !r.starts_with("   ")).map_or(0, |at| at + 1);
    let start = from + rows[from..].iter().position(|r| r.starts_with("   /btw "))?;
    let inside: Vec<String> = rows[start..].iter().map(|r| r.chars().skip(3).collect::<String>().trim_end().to_string()).collect();
    let width = columns.saturating_sub(4).max(10);
    let head = inside.iter().position(|r| r.is_empty()).unwrap_or(inside.len());
    let answer = trimmed(inside[head..].iter().cloned());
    let thinking = answer.len() <= 1 && answer.first().is_none_or(|r| r.ends_with("Thinking"));
    Some(Panel {
        question: question_of(&inside[..head], width),
        answering: thinking.then_some(true),
        rows: if thinking { Vec::new() } else { answer },
        width,
        ..Panel::default()
    })
}

fn question_of(rows: &[String], width: usize) -> String {
    let text = unwrap(rows, width);
    text.trim_start().strip_prefix("/btw").unwrap_or(&text).trim().to_string()
}

/// Antigravity's card: rows behind a `┃`, the last of them its keys.
fn agy_card(full: &str, columns: usize) -> Option<Panel> {
    let rows: Vec<&str> = full.lines().collect();
    let bar = |r: &str| r.trim_start().strip_prefix('┃').map(|rest| rest.strip_prefix(' ').unwrap_or(rest).trim_end().to_string());
    let last = rows.iter().rposition(|r| bar(r).is_some())?;
    let first = rows[..last].iter().rposition(|r| bar(r).is_none()).map_or(0, |at| at + 1);
    let mut inside: Vec<String> = rows[first..=last].iter().filter_map(|r| bar(r)).collect();
    // Another card above it: this one starts at the last question.
    let start = inside.iter().rposition(|r| r.starts_with("/btw "))?;
    inside.drain(..start);
    // The keys, on as many rows as a narrow terminal takes for them: not set in, as the answer is.
    let from = inside.iter().rposition(|r| r.is_empty() || r.starts_with(' ')).map_or(0, |at| at + 1);
    let keys = inside.split_off(from.max(1)).join(" ");
    if !keys.contains("Enter/Esc to") {
        return None;
    }
    let width = columns.saturating_sub(6).max(10);
    let head = inside.iter().position(|r| r.is_empty()).unwrap_or(inside.len());
    let question = question_of(&inside[..head], width + 2);
    let answering = keys.contains("to cancel");
    let range = keys.split_once("scroll (").and_then(|(_, rest)| {
        let numbers: Vec<usize> = rest.split(')').next()?.split(|c: char| !c.is_ascii_digit()).filter_map(|n| n.parse().ok()).collect();
        (numbers.len() == 3).then(|| (numbers[0], numbers[1], numbers[2]))
    });
    let body = inside[head..].iter().skip(1).map(|r| r.strip_prefix("  ").unwrap_or(r).to_string());
    Some(Panel {
        question,
        answering: Some(answering),
        // Numbered rows stay as many as their numbers say.
        rows: if range.is_some() { body.collect() } else { trimmed(body) },
        width,
        range,
        truncated: keys.contains("(truncated)"),
        ..Panel::default()
    })
}

/// TRAE's panel above its input box. `bright` is the screen without what is drawn faint: the
/// questions but the shown one.
fn trae_panel(full: &str, bright: &str, columns: usize) -> Option<Panel> {
    let rows: Vec<&str> = full.lines().collect();
    let keys = rows.iter().rposition(|r| r.trim_end().ends_with("esc close"))?;
    // Only its input box and status rows follow.
    if rows.len() - keys > 24 {
        return None;
    }
    // Those keys (`s side chat  |  esc close`) take a few rows of a narrow terminal.
    let names_keys = |r: &str| {
        let mut parts = r.split("  |  ").map(|p| p.trim().split_once(' '));
        parts.all(|p| p.is_some_and(|(key, what)| {
            matches!(key, "←/→" | "↑/↓" | "c" | "f" | "s" | "x" | "esc") && what.split(' ').count() <= 2 && what.chars().all(|c| c == ' ' || c.is_ascii_lowercase())
        }))
    };
    let keys = (keys.saturating_sub(5)..keys).rev().take_while(|r| names_keys(rows[*r])).last().unwrap_or(keys);
    let asks = |r: &&str| r.starts_with("  /btw ");
    let last = rows[..keys].iter().rposition(asks)?;
    let mut first = last;
    while first > 0 && asks(&rows[first - 1]) {
        first -= 1;
    }
    // An answer that shows such a row itself: the questions are the first of them on screen, right
    // above a blank row.
    let bright: Vec<&str> = bright.lines().collect();
    let chosen = (first..=last).rev().find(|r| bright.get(*r).is_some_and(|b| b.contains("/btw"))).unwrap_or(last);
    let question = rows[chosen].trim().strip_prefix("/btw")?.trim().to_string();
    // Below a blank row; every row as it stands, for scrolling to join them.
    let answer: Vec<String> = rows[last + 1..keys].iter().skip(1).map(|r| r.strip_prefix("  ").unwrap_or(r).trim_end().to_string()).collect();
    let answering = answer.iter().filter(|r| !r.is_empty()).count() <= 1 && answer.iter().find(|r| !r.is_empty()).is_none_or(|r| r.ends_with("Answering…"));
    Some(Panel {
        cut_question: columns_of(rows[chosen].trim_end()) + 4 >= columns,
        question,
        answering: answering.then_some(true),
        rows: if answering { Vec::new() } else { answer },
        width: columns.saturating_sub(4).max(10),
        ..Panel::default()
    })
}

/// Claude Code's panel in its input box's place, under a line of `▔`: `/btw` rows, the answer set in
/// by four columns, its keys up to `esc to close`. `bright` as in [`trae_panel`].
fn claude_panel(full: &str, bright: &str) -> Option<Panel> {
    let rows: Vec<&str> = full.lines().map(str::trim_end).collect();
    let top = rows.iter().rposition(|r| r.chars().count() >= 10 && r.chars().all(|c| c == '▔'))?;
    let columns = rows[top].chars().count();
    // Only its own rows follow; the keys take two in a narrow terminal (`… · esc to` / `close`).
    let last = rows.iter().rposition(|r| !r.is_empty()).filter(|r| *r > top)?;
    let mut keys = last;
    while keys > top + 1 && !rows[keys - 1].is_empty() {
        keys -= 1;
    }
    if !rows[keys..=last].iter().map(|r| r.trim()).collect::<Vec<_>>().join(" ").to_lowercase().ends_with("esc to close") {
        return None;
    }
    let head = top + 1 + rows[top + 1..keys].iter().position(|r| r.is_empty())?;
    let asks: Vec<usize> = (top + 1..head).filter(|r| rows[*r].starts_with("  /btw ")).collect();
    let bright: Vec<&str> = bright.lines().collect();
    let chosen = asks.iter().rev().find(|r| bright.get(**r).is_some_and(|b| b.contains("/btw"))).or(asks.last())?;
    let question = rows[*chosen].trim().strip_prefix("/btw")?.trim().to_string();
    let mut below = false;
    let answer = rows[head..keys].iter().map(|r| {
        // The mark of what is above or below, in the last column.
        let mark = r.chars().last().filter(|c| matches!(c, '↑' | '↓') && columns_of(r) + 1 >= columns);
        below |= mark == Some('↓');
        let r = mark.map_or(*r, |c| r.trim_end_matches(c)).trim_end();
        r.strip_prefix("    ").unwrap_or(r.trim_start()).to_string()
    });
    let answer = trimmed(answer);
    let answering = answer.len() == 1 && answer[0].ends_with("Answering…");
    Some(Panel {
        cut_question: question.ends_with('…'),
        question,
        answering: Some(answering),
        rows: if answering { Vec::new() } else { answer },
        width: columns.saturating_sub(6).max(10),
        below,
        ..Panel::default()
    })
}

fn columns_of(text: &str) -> usize {
    text.chars().map(|c| if is_wide(c) { 2 } else { 1 }).sum()
}

/// `shown` is `asked` as a panel draws it: wrapped, or `cut` where its row ends.
pub(crate) fn same_question(asked: &str, shown: &str, cut: bool) -> bool {
    let squeezed = |s: &str| s.chars().filter(|c| !c.is_whitespace()).collect::<String>();
    let (asked, shown) = (squeezed(asked), squeezed(shown));
    let start = shown.trim_end_matches('…');
    asked == shown || ((cut || start.len() < shown.len()) && !start.is_empty() && asked.starts_with(start))
}

fn take_panel(kept: &mut Option<Kept>, panel: Option<Panel>, agent: &str, turn: u64, now: Instant) {
    let Some(panel) = panel else {
        match kept.as_mut().filter(|k| k.item.panel_open) {
            // Closed in the terminal, as a side chat is; not by a prompt from here (`close`).
            Some(k) if k.seen => *kept = None,
            // None came of it.
            Some(k) if now.duration_since(k.asked_at) > PANEL_GRACE => k.ended(),
            _ => {}
        }
        return;
    };
    let same = kept.as_ref().is_some_and(|k| same_question(&k.item.question, &panel.question, panel.cut_question));
    if !same {
        // The one before, until the one just sent shows.
        if kept.as_ref().is_some_and(|k| !k.seen && now.duration_since(k.asked_at) < PANEL_GRACE) {
            return;
        }
        let question = if panel.cut_question { format!("{}…", panel.question) } else { panel.question.clone() };
        *kept = Some(Kept::new(&question, turn, now));
    }
    let Some(k) = kept.as_mut() else { return };
    k.seen = true;
    k.item.panel_open = true;
    if panel.answering == Some(true) && panel.rows.is_empty() {
        (k.item.state, k.item.streaming, k.read) = (State::Asking, true, false);
        k.item.answer.clear();
        return;
    }
    // Read to its end: the panel shows a part of it.
    if k.read || panel.rows.is_empty() {
        return;
    }
    let answer = unwrap(&trimmed(panel.rows.iter().cloned()), panel.width);
    if answer != k.item.answer {
        k.item.answer = answer;
        k.changed_at = now;
    }
    k.item.state = State::Answered;
    // Cursor and TRAE do not say when an answer is whole: it is once it stands still.
    k.item.streaming = match panel.answering {
        Some(answering) => answering,
        None => now.duration_since(k.changed_at) < Duration::from_millis(if agent == "cursor" { 2500 } else { 1200 }),
    };
}

/// The whole of an answer longer than its panel, by scrolling that; the panel is left as it was.
fn read_whole(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str, k: &mut Kept) {
    k.read = true;
    let read = || {
        read_panel(bridge, block, agent).filter(|p| same_question(&k.item.question, &p.question, p.cut_question) && p.answering != Some(true))
    };
    let whole = match agent {
        "agy" => read_agy(bridge, &block.block_id, read),
        "traex" => read_trae(bridge, &block.block_id, read),
        "claude" => read_claude(bridge, &block.block_id, read),
        // Cursor's stands whole in the scrollback.
        _ => return,
    };
    if let Some((rows, width, complete)) = whole {
        k.item.answer = unwrap(&trimmed(rows.into_iter()), width);
        k.item.partial = !complete;
    }
}

/// `keys` typed, and the panel once it changed; None when it did not.
fn after_keys(bridge: &dyn ServerBridge, block_id: &str, keys: &[u8], before: &Panel, read: &impl Fn() -> Option<Panel>) -> Option<Panel> {
    bridge.write_block(block_id, keys).ok()?;
    let mut now = None;
    let changed = wait(Duration::from_millis(600), || {
        now = read().filter(|p| p != before);
        now.is_some()
    });
    if !changed {
        return None;
    }
    // Drawn in more than one go.
    for _ in 0..5 {
        std::thread::sleep(Duration::from_millis(40));
        let again = read();
        if again.is_none() || again == now {
            break;
        }
        now = again;
    }
    now
}

type Whole = Option<(Vec<String>, usize, bool)>;

fn read_agy(bridge: &dyn ServerBridge, block_id: &str, read: impl Fn() -> Option<Panel>) -> Whole {
    let mut panel = read()?;
    if !panel.truncated && panel.range.is_none() {
        return None;
    }
    let started = Instant::now();
    let cut = panel.clone();
    let expanded = panel.truncated;
    if expanded {
        let Some(next) = after_keys(bridge, block_id, b"\t", &panel, &read).filter(|p| !p.truncated) else {
            return Some((cut.rows, cut.width, false));
        };
        panel = next;
    }
    let Some((_, _, total)) = panel.range else {
        // All of it fits.
        let whole = Some((panel.rows.clone(), panel.width, true));
        let _ = expanded.then(|| after_keys(bridge, block_id, b"\t", &panel, &read));
        return whole;
    };
    let mut rows: Vec<Option<String>> = vec![None; total.min(20_000)];
    let mut take = |p: &Panel| {
        if let Some((from, _, _)) = p.range {
            for (i, row) in p.rows.iter().enumerate() {
                if let Some(at) = rows.get_mut((from + i).saturating_sub(1)) {
                    *at = Some(row.clone());
                }
            }
        }
    };
    take(&panel);
    // From wherever it stands: to the end, then up again for what is above.
    for key in [&b"\x1b[6~"[..], b"\x1b[5~"] {
        while panel.range.is_some_and(|(from, to, total)| if key == b"\x1b[6~" { to < total } else { from > 1 }) && started.elapsed() < SCROLL_LIMIT {
            let Some(next) = after_keys(bridge, block_id, key, &panel, &read) else { break };
            panel = next;
            take(&panel);
        }
    }
    if expanded {
        after_keys(bridge, block_id, b"\t", &panel, &read);
    }
    let complete = rows.iter().all(Option::is_some);
    Some((rows.into_iter().flatten().collect(), panel.width, complete))
}

/// TRAE shows the answer's end and no position: up by a few rows at a time, which the rows seen
/// before must follow, until nothing moves.
fn read_trae(bridge: &dyn ServerBridge, block_id: &str, read: impl Fn() -> Option<Panel>) -> Whole {
    let mut panel = read()?;
    let started = Instant::now();
    let mut rows = panel.rows.clone();
    // One row first: an answer that fits does not move.
    let mut step = 1;
    let mut pressed = 0;
    let mut complete = false;
    while started.elapsed() < SCROLL_LIMIT {
        let Some(next) = after_keys(bridge, block_id, &b"\x1b[A".repeat(step), &panel, &read) else {
            complete = true;
            break;
        };
        pressed += step;
        let Some(above) = above(&next.rows, &rows, step) else { break };
        rows.splice(0..0, next.rows[..above].iter().cloned());
        panel = next;
        step = (panel.rows.len() / 2).clamp(1, 12);
    }
    if pressed > 0 {
        let _ = bridge.write_block(block_id, &b"\x1b[B".repeat(pressed + step));
    }
    Some((rows, panel.width, complete))
}

/// Claude Code shows the answer from its top, with a mark while there is more below: down by half a
/// page at a time, which must begin with the last rows seen before. Not with ↓, many of which in a
/// row it takes for a mouse wheel's and says so.
fn read_claude(bridge: &dyn ServerBridge, block_id: &str, read: impl Fn() -> Option<Panel>) -> Whole {
    let mut panel = read()?;
    let started = Instant::now();
    let mut rows = panel.rows.clone();
    let mut moved = false;
    while panel.below && started.elapsed() < SCROLL_LIMIT {
        let Some(next) = after_keys(bridge, block_id, b"\x1b[6~", &panel, &read) else { break };
        moved = true;
        let Some(met) = (1..=next.rows.len()).rev().find(|n| rows.ends_with(&next.rows[..*n])) else { break };
        rows.extend_from_slice(&next.rows[met..]);
        panel = next;
    }
    if moved {
        let _ = bridge.write_block(block_id, b"\x1b[H");
    }
    Some((rows, panel.width, !panel.below))
}

/// How many rows of `shown` stand above `known`, scrolled up by at most `step`; None when they do
/// not meet. The most first: equal rows (blank ones) also meet nearer.
fn above(shown: &[String], known: &[String], step: usize) -> Option<usize> {
    (0..=step.min(shown.len())).rev().find(|by| {
        let rest = &shown[*by..];
        let both = rest.len().min(known.len());
        both > 0 && rest[..both] == known[..both]
    })
}

/// Rows the terminal wrapped joined again (`DeckClaudeSidePanel.unwrap`): a full row (a few columns
/// short where a wide character did not fit) was cut inside the text, a word only where it is
/// longer than a row; a shorter one whose next
/// row's first word would not have fit after it was wrapped at a space. Other line ends stay.
fn unwrap(rows: &[String], width: usize) -> String {
    let mut out = String::new();
    let mut previous: Option<usize> = None;
    for (i, row) in rows.iter().enumerate() {
        let content = row.trim();
        match previous.filter(|_| !content.is_empty()) {
            None => {
                if i > 0 {
                    out.push('\n');
                }
                out.push_str(row);
            }
            Some(before) => {
                let wide = content.chars().next().is_some_and(is_wide) || out.chars().last().is_some_and(is_wide);
                let word = content.split(' ').next().unwrap_or("");
                // Both halves of a cut word would have stood on one row: two words, then.
                let half = rows[i - 1].split(' ').next_back().unwrap_or("");
                let fits = columns_of(half) + columns_of(word) <= width;
                // A list's next item is a line of its own, however full the one before.
                if item(content) {
                    out.push('\n');
                    out.push_str(row);
                } else if (before >= width && (wide || !fits)) || (before + 3 >= width && wide) {
                    out.push_str(content);
                } else if before + 1 + columns_of(word).min(width) > width {
                    out.push(' ');
                    out.push_str(content);
                } else {
                    out.push('\n');
                    out.push_str(row);
                }
            }
        }
        previous = (!content.is_empty()).then(|| columns_of(row));
    }
    out
}

fn item(content: &str) -> bool {
    let mark = content.split(' ').next().unwrap_or("");
    ["-", "•", "*", "◦"].contains(&mark)
        || mark.strip_suffix('.').is_some_and(|n| (1..=3).contains(&n.len()) && n.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(test)]
#[path = "side_question_tests.rs"]
mod tests;
