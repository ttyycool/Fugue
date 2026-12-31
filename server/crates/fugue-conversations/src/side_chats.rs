//! The side chats (`/btw`) of Claude Code and Codex: panes of the terminal with an input of their
//! own, where the user can ask on. A client's card and the terminal show the same: the chat whose
//! pane is open in the terminal stands in the card, its ✕ closes it there ([`close`]), one closed or
//! hidden in the terminal goes from the card, and what is asked in the card is typed into the pane
//! ([`ask`]).
//!
//! Which chat shows is read off the screen, for only the screen says it: Codex does not write down
//! that a side chat was closed, Claude Code only when the main turn is over. Questions and answers
//! come from the agents' logs. Claude Code writes them, too, when the main turn is over: until then a
//! question has no answer here, however long the terminal has shown it ([`Waits`]).
//!
//! What Codex 0.180 does (looked at 2026-12-28; Claude Code's are in `claude_side_chat`):
//! - from some 104 columns on, the pane stands at the right; in a narrower terminal it takes the whole
//!   screen while it has the keys, and `⌃/ for side` under the conversation's composer says that
//!   there is one;
//! - ⌃/ goes to it, or back; ⌃X c goes to the composer; ⌃X w closes the chat that has the keys, and
//!   asks first when it answers; ⌃X - hides the pane;
//! - each `/btw <question>` opens another chat, a thread of its own with a tab whose name changes;
//! - before the conversation's first message it opens none: its pane says so and keeps the keys, also
//!   once there is a message, until Esc puts it away.

use crate::agent_input::{ends_in_mention, flat, rests, type_in_pieces, typed_text, typing};
use crate::claude_side_chat::{self, cells, click, wait, Cells};
use crate::side_question::{same_question, SideQuestion, State};
use crate::ServerBridge;
use fugue_protocol::{BlockSnapshot, Phase};
use parking_lot::Mutex;
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

/// `server.info` / `server.version` feature: `block.side_question` tells of Claude Code's side chats
/// as well, says what of a chat is open (`chat`, `exchanges`, `asks`, `waits`), closes it, and asks on
/// in it (`op: "ask"`, `text`).
pub const FEATURE: &str = "side_chats.v1";

/// How long a chat just asked for may go without its pane showing.
const OPENING: Duration = Duration::from_secs(5);
/// The same for Codex's chat to be in the thread store.
const LOG_GRACE: Duration = Duration::from_secs(120);
/// How long an answer may take, apart from the turn it waits for.
const ANSWER_LIMIT: Duration = Duration::from_secs(15 * 60);
/// Exchanges told of one chat; earlier ones are left out.
const TOLD: usize = 30;
/// Columns from which on Codex shows its pane beside the conversation.
const CODEX_BESIDE: u16 = 104;

/// One question of a chat.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct Exchange {
    pub question: String,
    pub state: State,
    /// Markdown.
    pub answer: String,
    /// The messages it was asked with: one added while Codex answers belongs to the same answer.
    #[serde(skip)]
    parts: Vec<String>,
}

impl Exchange {
    fn asked(question: &str) -> Self {
        Self { question: question.to_string(), state: State::Asking, answer: String::new(), parts: vec![question.to_string()] }
    }
}

/// Why an answer that the terminal shows is not here yet.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Waits {
    /// Claude Code writes it down when the main turn is over.
    Turn,
    /// Or once the conversation has its first message, before which there is no log. Of one with no
    /// answer: Codex opens a side chat only after that message.
    FirstMessage,
}

/// Why something was not done, for a client to say.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Refused {
    /// The chat does not show in the terminal any more.
    Gone,
    /// The agent asks something in the terminal, which has the keys.
    Blocked,
    /// The side chat's input did not take the keys or the text; nothing was asked.
    Input,
    /// The text stands in the side chat's input after Enter.
    Unsent,
}

/// A chat as the agent's log has it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct Logged {
    key: String,
    /// When it was first written, as the log writes times.
    began: String,
    /// Which of two was written last.
    order: u64,
    exchanges: Vec<Exchange>,
    /// The conversation went on since.
    followed: bool,
}

fn parts(exchanges: &[Exchange]) -> Vec<&str> {
    exchanges.iter().flat_map(|e| e.parts.iter().map(String::as_str)).collect()
}

/// A chat that this server knows of.
struct Chat {
    id: String,
    /// The one in the log it was matched with.
    key: Option<String>,
    exchanges: Vec<Exchange>,
    /// When its last question was sent, or first seen.
    asked_at: Instant,
    /// The main turn ran when that was last looked at; since when it does not.
    waits: Option<Waits>,
    free_since: Instant,
    /// Its pane was on the screen.
    seen: bool,
    followed: bool,
    /// Codex opened none: the conversation had no message yet.
    refused: bool,
}

impl Chat {
    fn new(questions: &[String], now: Instant) -> Self {
        let exchanges = questions.iter().map(|q| Exchange::asked(q)).collect();
        Self { id: crate::side_question::new_id(), key: None, exchanges, asked_at: now, waits: None, free_since: now, seen: false, followed: false, refused: false }
    }

    fn asking(&self) -> bool {
        self.exchanges.last().is_some_and(|e| e.state == State::Asking)
    }

    /// The questions the pane shows, from the top, stand in this chat: how many of them, when its last
    /// ones may follow. None for another chat's.
    fn fits(&self, pane: &Pane) -> Option<usize> {
        let mine = parts(&self.exchanges);
        let alike = |a: &[&str], b: &[String]| a.iter().zip(b).all(|(a, b)| same_question(a, b, a.contains("\n\n")));
        let n = if pane.whole {
            (mine.len() <= pane.questions.len() && alike(&mine, &pane.questions)).then_some(mine.len())?
        } else {
            (0..mine.len()).map(|i| (i, (mine.len() - i).min(pane.questions.len()))).find(|(i, n)| alike(&mine[*i..i + n], &pane.questions)).map(|(_, n)| n)?
        };
        // The same question asked again, in another chat: the terminal has no answer to it yet.
        let again = pane.whole && pane.answering && n == pane.questions.len() && !self.asking();
        (n > 0 && !again).then_some(n)
    }

    /// What the log has of it, and after that what was asked since.
    fn take(&mut self, log: &Logged) {
        let have = parts(&log.exchanges).len();
        let mut from = 0;
        if self.key.is_none() {
            // Known from the middle on, when its first questions were scrolled out of the pane.
            let all = parts(&log.exchanges);
            let mine = parts(&self.exchanges);
            let run = |i: usize| all[i..].iter().zip(&mine).all(|(a, b)| same_question(a, b, false));
            from = (0..all.len()).find(|i| run(*i)).unwrap_or(0);
            self.key = Some(log.key.clone());
        }
        let mut at = from;
        let since: Vec<Exchange> = std::mem::take(&mut self.exchanges)
            .into_iter()
            .filter(|e| {
                at += e.parts.len();
                at > have
            })
            .collect();
        self.exchanges = log.exchanges.iter().cloned().chain(since).collect();
        self.followed = log.followed;
    }
}

/// The side chats of one terminal.
#[derive(Default)]
pub(crate) struct Chats {
    list: Vec<Chat>,
    /// The one its pane shows.
    current: Option<String>,
    /// Closed from here: their logs may say so late, or never.
    closed: HashSet<String>,
}

/// What the terminal shows of its side chats.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Screen {
    Pane(Pane),
    /// There are some behind the conversation of a narrow terminal.
    Behind,
    /// None, or the user put the pane away.
    Gone,
    /// Something else covers the screen.
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct Pane {
    questions: Vec<String>,
    whole: bool,
    answering: bool,
    unanswered: bool,
    /// It has an input to ask on in.
    asks: bool,
}

pub(crate) fn has_chats(agent: &str) -> bool {
    matches!(agent, "claude" | "codex")
}

fn capture(bridge: &dyn ServerBridge, block_id: &str) -> String {
    bridge.capture_vt(block_id).map(|vt| String::from_utf8_lossy(&vt).into_owned()).unwrap_or_default()
}

fn look(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str) -> Screen {
    let vt = capture(bridge, &block.block_id);
    if agent == "codex" {
        return codex_screen(&vt, block.cols);
    }
    match claude_side_chat::parse(&vt) {
        Some(p) => Screen::Pane(Pane { questions: p.questions, whole: p.whole, answering: p.answering, unanswered: p.unanswered, asks: p.input.is_some() }),
        // Its own input box, with no pane over or beside it. Not in a dialog, or the transcript.
        None if crate::agent_screen::claude_box_text(&vt).is_some() => Screen::Gone,
        None => Screen::Unknown,
    }
}

impl Chats {
    /// The chat that the terminal shows, as clients show it.
    pub(crate) fn told(&mut self, bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str) -> Option<SideQuestion> {
        let seen = self.current().is_some_and(|i| self.list[i].seen);
        let mut screen = look(bridge, block, agent);
        if seen && screen == Screen::Gone {
            // A frame between two (a resize, the pane sliding in): gone only when it stays so.
            std::thread::sleep(Duration::from_millis(200));
            screen = look(bridge, block, agent);
        }
        // Without a chat there is nothing to look up.
        let nothing = matches!(screen, Screen::Gone | Screen::Unknown) && self.list.is_empty();
        let logs = if nothing { Some(Vec::new()) } else { logged(bridge, block, agent) };
        self.refresh(&screen, logs, agent, rests(block), Instant::now());
        let i = self.current()?;
        Some(self.list[i].told(agent, matches!(&screen, Screen::Pane(p) if !p.asks)))
    }

    fn current(&self) -> Option<usize> {
        let id = self.current.as_ref()?;
        self.list.iter().position(|c| c.id == *id)
    }

    /// `logs`: the conversation's chats, None when it has no log; `free`: its agent is not in a turn.
    fn refresh(&mut self, screen: &Screen, logs: Option<Vec<Logged>>, agent: &str, free: bool, now: Instant) {
        let unwritten = logs.is_none();
        let mut logs = logs.unwrap_or_default();
        logs.retain(|l| !self.closed.contains(&l.key));
        logs.sort_by_key(|l| std::cmp::Reverse(l.order));
        self.take(&logs);

        match screen {
            Screen::Pane(pane) => {
                self.list.retain(|c| !c.refused);
                // One just asked for: the pane still shows the chat before it.
                let opening = self.current().filter(|i| !self.list[*i].seen && self.list[*i].key.is_none() && now.saturating_duration_since(self.list[*i].asked_at) < OPENING);
                let mut i = self.showing(pane, &logs, now);
                if let Some(opening) = opening.filter(|o| *o != i) {
                    i = opening;
                }
                let chat = &mut self.list[i];
                chat.seen |= opening.is_none_or(|o| o != i) || chat.fits(pane).is_some();
                // What was asked in the terminal since.
                if let Some(n) = chat.fits(pane) {
                    chat.exchanges.extend(pane.questions[n..].iter().map(|q| Exchange::asked(q)));
                    if n < pane.questions.len() {
                        (chat.asked_at, chat.free_since) = (now, now);
                    }
                }
                if let Some(last) = chat.exchanges.last_mut().filter(|e| chat.seen && e.answer.is_empty()) {
                    if pane.answering {
                        last.state = State::Asking;
                    } else if pane.unanswered {
                        last.state = State::Unanswered;
                    }
                }
                self.current = Some(chat.id.clone());
            }
            Screen::Gone => {
                if let Some(i) = self.current() {
                    let chat = &mut self.list[i];
                    if chat.seen {
                        self.current = None;
                        self.list.clear();
                    } else if chat.key.is_none() && now.saturating_duration_since(chat.asked_at) > if agent == "codex" { LOG_GRACE } else { OPENING } {
                        // It never opened.
                        chat.unanswered();
                    }
                }
            }
            Screen::Behind if self.current().is_none() => {
                // Which one is not told: the latest, unless the conversation went on since.
                if let Some(log) = logs.first().filter(|l| !l.followed) {
                    let i = self.known(log, now);
                    self.current = Some(self.list[i].id.clone());
                }
            }
            Screen::Behind | Screen::Unknown => {}
        }

        for chat in &mut self.list {
            if !free {
                chat.free_since = now;
            }
            chat.waits = match agent {
                "claude" if !chat.asking() => None,
                "claude" if !free => Some(Waits::Turn),
                // It answers, for all that is known: said once the pane shows no sign of it.
                "claude" if unwritten && matches!(screen, Screen::Pane(p) if !p.answering) => Some(Waits::FirstMessage),
                _ => None,
            };
            if chat.asking() && chat.waits != Some(Waits::FirstMessage) && now.saturating_duration_since(chat.free_since.max(chat.asked_at)) > ANSWER_LIMIT {
                chat.unanswered();
            }
        }
        // Those that show are few; what the log has is read again.
        while self.list.len() > 8 {
            let Some(i) = self.list.iter().position(|c| Some(&c.id) != self.current.as_ref()) else { break };
            self.list.remove(i);
        }
    }

    /// The log's exchanges into the chats known here, one that was not in the log yet matched with
    /// the chat that begins as it does and was written since.
    fn take(&mut self, logs: &[Logged]) {
        for chat in &mut self.list {
            if let Some(log) = logs.iter().find(|l| chat.key.as_ref() == Some(&l.key)) {
                chat.take(log);
            }
        }
        for i in 0..self.list.len() {
            if self.list[i].key.is_some() {
                continue;
            }
            let chat = &self.list[i];
            let free = |l: &&Logged| self.list.iter().all(|c| c.key.as_ref() != Some(&l.key));
            let log = logs.iter().filter(free).find(|l| {
                let (all, mine) = (parts(&l.exchanges), parts(&chat.exchanges));
                let run = |i: usize| all[i..].iter().zip(&mine).all(|(a, b)| same_question(a, b, false));
                !mine.is_empty() && written_since(&l.began, chat.asked_at) && (0..all.len()).any(run)
            });
            if let Some(log) = log.cloned() {
                self.list[i].take(&log);
            }
        }
    }

    /// The chat that the pane shows, a new one when none of those known is it.
    fn showing(&mut self, pane: &Pane, logs: &[Logged], now: Instant) -> usize {
        if pane.questions.is_empty() {
            // An answer longer than the pane, or a terminal too low for any of it.
            if let Some(i) = self.current() {
                return i;
            }
            if let Some(log) = logs.first() {
                return self.known(log, now);
            }
        }
        for log in logs {
            if self.list.iter().all(|c| c.key.as_ref() != Some(&log.key)) && Chat::of(log, now).fits(pane).is_some() {
                self.known(log, now);
            }
        }
        // The one with the most of its questions; of two alike the one still asked, then the one
        // written last.
        let order = |c: &Chat| match &c.key {
            None => u64::MAX,
            Some(key) => logs.iter().find(|l| l.key == *key).map_or(0, |l| l.order),
        };
        let best = (0..self.list.len()).filter_map(|i| Some((self.list[i].fits(pane)?, order(&self.list[i]), i))).max();
        if let Some((_, _, i)) = best {
            return i;
        }
        // One just sent, whose question shows otherwise than it was typed.
        if let Some(i) = self.current().filter(|i| !self.list[*i].seen && self.list[*i].key.is_none() && pane.questions.len() == 1) {
            return i;
        }
        self.list.push(Chat::new(&pane.questions, now));
        self.list.len() - 1
    }

    fn known(&mut self, log: &Logged, now: Instant) -> usize {
        self.list.iter().position(|c| c.key.as_ref() == Some(&log.key)).unwrap_or_else(|| {
            self.list.push(Chat::of(log, now));
            self.list.len() - 1
        })
    }

    /// `/btw <question>` was typed into the conversation: another chat.
    pub(crate) fn opened(&mut self, id: &str, question: &str) {
        let mut chat = Chat::new(&[question.to_string()], Instant::now());
        chat.id = id.to_string();
        self.current = Some(chat.id.clone());
        self.list.push(chat);
    }

    /// The agent did not take the `/btw` just typed.
    pub(crate) fn not_opened(&mut self) {
        if let Some(i) = self.current() {
            self.list[i].unanswered();
        }
    }

    /// Codex opens no side chat before the conversation's first message.
    pub(crate) fn too_early(&mut self) {
        self.not_opened();
        if let Some(i) = self.current() {
            self.list[i].refused = true;
        }
    }

    /// Claude Code answers what was just asked in a panel instead.
    pub(crate) fn not_a_pane(&mut self) {
        self.list.retain(|c| c.seen);
        self.current = None;
    }

    /// The conversation went on.
    pub(crate) fn followed(&mut self) {
        if let Some(i) = self.current() {
            self.list[i].followed = true;
        }
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.list.is_empty()
    }

    fn asked_on(&mut self, id: &str, text: &str) {
        let Some(chat) = self.list.iter_mut().find(|c| c.id == id) else { return };
        // A look at the pane meanwhile may have found it.
        let known = chat.exchanges.last().is_some_and(|e| e.state == State::Asking && e.parts.last().is_some_and(|p| same_question(p, text, false)));
        if !known {
            chat.exchanges.push(Exchange::asked(text));
        }
        chat.asked_at = Instant::now();
    }

    fn closed(&mut self, id: &str) {
        if let Some(i) = self.list.iter().position(|c| c.id == id) {
            self.closed.extend(self.list.remove(i).key);
        }
        self.current = None;
    }
}

impl Chat {
    fn of(log: &Logged, now: Instant) -> Self {
        let mut chat = Self::new(&[], now);
        chat.key = Some(log.key.clone());
        chat.exchanges = log.exchanges.clone();
        chat.followed = log.followed;
        chat
    }

    fn unanswered(&mut self) {
        if let Some(last) = self.exchanges.last_mut().filter(|e| e.state == State::Asking) {
            last.state = State::Unanswered;
        }
    }

    fn told(&self, agent: &str, no_input: bool) -> SideQuestion {
        let last = self.exchanges.last().cloned().unwrap_or_else(|| Exchange::asked(""));
        SideQuestion {
            id: self.id.clone(),
            question: last.question,
            state: last.state,
            answer: last.answer,
            markdown: true,
            partial: false,
            streaming: last.state == State::Asking,
            panel_open: false,
            followed: self.followed,
            chat: true,
            asks: !no_input && !self.refused && (agent == "codex" || self.seen),
            waits: if self.refused { Some(Waits::FirstMessage) } else { self.waits },
            exchanges: self.exchanges[self.exchanges.len().saturating_sub(TOLD)..].to_vec(),
        }
    }
}

/// `at`, as a log writes times, is not before `asked` (some seconds allowed for the clocks, and for
/// one seen a while after it was asked).
fn written_since(at: &str, asked: Instant) -> bool {
    let asked = chrono::Utc::now() - chrono::Duration::from_std(asked.elapsed()).unwrap_or_default();
    chrono::DateTime::parse_from_rfc3339(at).map_or(true, |at| at >= asked - chrono::Duration::seconds(3))
}

// MARK: - In the terminal

/// Closes the chat `id` (empty: the one that shows) in the terminal; the keys stay with the
/// conversation. Blocking, under the terminal's typing lock.
pub(crate) fn close(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str, chats: &Mutex<Chats>, id: &str) -> anyhow::Result<Option<Refused>> {
    let turn = typing(bridge, &block.block_id);
    let _turn = turn.lock();
    let told = chats.lock().told(bridge, block, agent);
    // The terminal went on to another one since the client looked: that one stays.
    let Some(told) = told.filter(|t| id.is_empty() || t.id == id) else { return Ok(None) };
    let closed = match look(bridge, block, agent) {
        // Never opened, or gone already.
        Screen::Gone => true,
        Screen::Unknown => return Ok(Some(Refused::Blocked)),
        _ if agent == "claude" => claude_side_chat::close(bridge, &block.block_id)?,
        _ if blocked(block) => return Ok(Some(Refused::Blocked)),
        _ => codex_close(bridge, &block.block_id)?,
    };
    give_back(bridge, block);
    if !closed {
        return Ok(Some(if blocked(block) { Refused::Blocked } else { Refused::Input }));
    }
    chats.lock().closed(&told.id);
    Ok(None)
}

/// The conversation has the keys again. What was done stays done where it does not get them: a
/// prompt for it goes only once it has them (`leave`).
fn give_back(bridge: &dyn ServerBridge, block: &BlockSnapshot) {
    if let Err(err) = crate::side_question::leave(bridge, block) {
        tracing::warn!(block = %block.block_id, error = %err, "the side chat keeps the keys");
    }
}

/// Asks `text` in the chat `id` (empty: the one that shows), by typing it into its input: Enter goes
/// only once the text stands there, and once. The keys go back to the conversation. Blocking, under
/// the terminal's typing lock.
pub(crate) fn ask(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str, chats: &Mutex<Chats>, id: &str, text: &str) -> anyhow::Result<Option<Refused>> {
    let text = crate::side_question::asked_in(text).unwrap_or(text).trim();
    if text.is_empty() {
        anyhow::bail!("bad_request: text required");
    }
    let turn = typing(bridge, &block.block_id);
    let _turn = turn.lock();
    let shows = || chats.lock().told(bridge, block, agent);
    let Some(told) = shows().filter(|t| id.is_empty() || t.id == id) else { return Ok(Some(Refused::Gone)) };
    // The keys would go to what the agent asks: the pane does not get them then.
    if blocked(block) {
        return Ok(Some(Refused::Blocked));
    }
    let focused = if agent == "codex" { codex_focus(bridge, &block.block_id)? } else { claude_side_chat::focus(bridge, &block.block_id)? };
    let refused = if !focused {
        Some(Refused::Input)
    } else if shows().is_none_or(|now| now.id != told.id) {
        // Codex's pane, behind the conversation until now, holds another one.
        Some(Refused::Gone)
    } else {
        submit(bridge, &block.block_id, agent, text)?
    };
    if refused.is_none() {
        chats.lock().asked_on(&told.id, text);
    }
    give_back(bridge, block);
    Ok(refused)
}

fn blocked(block: &BlockSnapshot) -> bool {
    block.activity.as_ref().is_some_and(|a| a.phase == Phase::Blocked)
}

/// What stands in the side chat's input, while that has the keys.
fn typed(bridge: &dyn ServerBridge, block_id: &str, agent: &str) -> Option<String> {
    let vt = capture(bridge, block_id);
    if agent == "codex" {
        return codex_view(&vt).filter(|v| v.focused).map(|v| v.typed);
    }
    claude_side_chat::parse(&vt).filter(|p| p.focused).map(|p| p.typed)
}

fn submit(bridge: &dyn ServerBridge, block_id: &str, agent: &str, text: &str) -> anyhow::Result<Option<Refused>> {
    let now = || typed(bridge, block_id, agent);
    // A draft of the user's there would go with it: ⌃U deletes a line of it, then the line break.
    for _ in 0..40 {
        match now() {
            Some(draft) if draft.is_empty() => break,
            Some(_) => bridge.write_block(block_id, b"\x15")?,
            None => return Ok(Some(Refused::Input)),
        }
        std::thread::sleep(Duration::from_millis(60));
    }
    if now().is_none_or(|draft| !draft.is_empty()) {
        return Ok(Some(Refused::Input));
    }
    let mut clean = typed_text(text);
    if clean.starts_with(['/', '!']) {
        // A question all the same, not a command.
        clean.insert(0, ' ');
    }
    if agent == "codex" && ends_in_mention(&clean) {
        clean.push(' ');
    }
    if agent == "codex" {
        let paste = bridge.encode_paste(block_id, clean.as_bytes()).unwrap_or_else(|| format!("\x1b[200~{clean}\x1b[201~").into_bytes());
        bridge.write_block(block_id, &paste)?;
    } else {
        type_in_pieces(bridge, block_id, &clean, Duration::from_millis(25))?;
    }
    // Its end, or what a TUI shows for a long paste.
    let end: Vec<char> = flat(&clean).chars().collect();
    let end: String = end[end.len().saturating_sub(16)..].iter().collect();
    let stands = |draft: &str| {
        let draft = flat(draft);
        draft.ends_with(&end) || draft.contains("[Pasted")
    };
    if !wait(Duration::from_secs(5), || now().is_some_and(|draft| stands(&draft))) {
        return Ok(Some(Refused::Input));
    }
    // The screen is ahead of the program at times, which takes keys that come in one read as a paste.
    std::thread::sleep(Duration::from_millis(120));
    bridge.write_block(block_id, b"\r")?;
    let sent = wait(Duration::from_secs(4), || now().is_none_or(|draft| !stands(&draft)));
    Ok((!sent).then_some(Refused::Unsent))
}

// MARK: - Codex's pane

/// Codex's pane on a screen.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct CodexView {
    questions: Vec<String>,
    answering: bool,
    /// It has the keys.
    focused: bool,
    typed: String,
    /// The chats' tabs.
    tabs: usize,
}

/// The pane's divider, or None where it takes the whole screen; no pane without its head:
/// `Side chat  ×      +  ›`.
fn codex_head(rows: &Cells) -> Option<(Option<usize>, String)> {
    let top = rows.first()?;
    let divider = top.iter().rposition(|c| *c == Some('│')).filter(|d| rows.iter().take(6).all(|r| r.get(*d).copied().flatten() == Some('│')));
    let text: String = top[divider.map_or(0, |d| d + 1)..].iter().flatten().collect();
    let text = text.trim_end().to_string();
    (text.ends_with('›') && text.contains('×') && text.contains('+')).then_some((divider, text))
}

fn codex_view(vt: &str) -> Option<CodexView> {
    let (rows, cursor) = cells(vt);
    let (divider, head) = codex_head(&rows)?;
    let from = divider.map_or(0, |d| d + 1);
    let pane: Vec<String> = rows.iter().map(|r| r[from.min(r.len())..].iter().flatten().collect::<String>().trim_end().to_string()).collect();
    let opens = |t: &String| t.starts_with('›');
    let input = pane.iter().rposition(opens).filter(|i| *i > 0);
    let ends = |t: &String| t.is_empty() || t.starts_with("──");
    let run = |i: usize| {
        let end = pane[i..].iter().position(ends).map_or(pane.len(), |n| i + n);
        pane[i..end].iter().map(|t| t.trim_start_matches('›').trim().to_string()).collect::<Vec<_>>()
    };
    let shown = 1..input.unwrap_or(pane.len());
    // Right under the tabs it is the question of an answer that is scrolled: one row of it, cut there,
    // and the answer's rows go on below.
    let asked = |i: usize| if i > 1 { run(i).join(" ") } else { format!("{}…", run(i)[0].trim_end_matches('…')) };
    let questions = shown.clone().filter(|i| opens(&pane[*i])).map(asked).filter(|q| !q.trim_end_matches('…').is_empty()).collect();
    let typed = input.map_or(String::new(), |i| {
        // Up to the rule under it: a draft may have blank lines.
        let end = pane[i..].iter().position(|t| t.starts_with("──")).map_or(pane.len(), |n| i + n);
        pane[i..end].iter().map(|t| t.trim_start_matches('›').trim()).collect::<Vec<_>>().join("\n").trim().to_string()
    });
    Some(CodexView {
        questions,
        answering: shown.clone().any(|i| pane[i].starts_with("• Working (")),
        focused: divider.is_none_or(|d| cursor.is_some_and(|(_, column)| column > d)),
        typed: if CODEX_HINTS.contains(&typed.as_str()) { String::new() } else { typed },
        tabs: head.matches('×').count(),
    })
}

/// Whether the pane stands there without a chat, for the conversation has no message yet: "'/side' is
/// unavailable until the current conversation has started … enter retry · esc back", and after an
/// Esc "You can start a side chat after your first message in the main chat". It has the keys.
pub(crate) fn codex_refused(vt: &str) -> bool {
    let (rows, _) = cells(vt);
    let Some(top) = rows.first() else { return false };
    let divider = top.iter().rposition(|c| *c == Some('│')).filter(|d| rows.iter().take(6).all(|r| r.get(*d).copied().flatten() == Some('│')));
    let from = divider.map_or(0, |d| d + 1);
    let pane: Vec<String> = rows.iter().map(|r| r[from.min(r.len())..].iter().flatten().collect::<String>().trim().to_string()).collect();
    let says = |start: &str, within: usize| pane.iter().take(within).any(|t| t.starts_with(start));
    says("'/side' is unavailable", 4) && says("enter retry · esc back", 12) || says("Open in sidebar", 4) && pane.iter().rev().take(3).any(|t| t.starts_with("esc back · ⌃x -"))
}

/// Puts that pane away, with an Esc for each of the two things it says: the conversation has the keys
/// again. Esc would interrupt a turn if the pane were gone, so each goes right after a look at it.
pub(crate) fn codex_put_away(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<bool> {
    let refused = || codex_refused(&capture(bridge, block_id));
    for _ in 0..3 {
        let before = capture(bridge, block_id);
        if !codex_refused(&before) {
            return Ok(true);
        }
        bridge.write_block(block_id, b"\x1b")?;
        wait(Duration::from_millis(1500), || !refused() || cells(&capture(bridge, block_id)).0 != cells(&before).0);
        // A frame between the two.
        std::thread::sleep(Duration::from_millis(150));
    }
    Ok(!refused())
}

/// "This will stop the running turn. Close “…”?", asked in the pane's place and wrapped there: where
/// its `Close` is.
fn codex_asks_to_close(vt: &str) -> Option<(usize, usize)> {
    let (rows, _) = cells(vt);
    let text = |r: usize| rows[r].iter().flatten().collect::<String>();
    let row = (1..rows.len()).find(|r| {
        let words: Vec<String> = text(*r).split_whitespace().map(String::from).collect();
        let above = || (r.saturating_sub(6)..*r).map(|r| text(r).rsplit('│').next().unwrap_or_default().trim().to_string()).collect::<Vec<_>>().join(" ");
        words.ends_with(&["Cancel".into(), "Close".into()]) && above().contains("Close “")
    })?;
    let end = rows[row].iter().rposition(|c| c.is_some_and(|c| !c.is_whitespace()))?;
    Some((row, end.checked_sub(2)?))
}

/// What its empty input shows.
const CODEX_HINTS: &[&str] = &["Ask a follow-up question", "Ask Codex to do anything"];

fn codex_screen(vt: &str, columns: u16) -> Screen {
    if let Some(view) = codex_view(vt) {
        return Screen::Pane(Pane { questions: view.questions, whole: false, answering: view.answering, unanswered: false, asks: true });
    }
    // The pane slides in and out with the cursor hidden.
    let hidden = vt.rfind("\x1b[?25l").is_some_and(|off| vt.rfind("\x1b[?25h").is_none_or(|on| on < off));
    let (rows, _) = cells(vt);
    let text = |r: &Vec<Option<char>>| r.iter().flatten().collect::<String>().trim_end().to_string();
    if hidden || !rows.first().is_some_and(|r| text(r).ends_with('‹')) {
        return Screen::Unknown;
    }
    if columns >= CODEX_BESIDE {
        return Screen::Gone;
    }
    let keys = rows.iter().rev().map(text).find(|t| !t.is_empty()).unwrap_or_default();
    match (keys.contains("⌃/ for side"), keys.contains("? for shortcuts")) {
        (true, _) => Screen::Behind,
        // Of its hints this one goes first where they have no room.
        (false, true) => Screen::Gone,
        (false, false) => Screen::Unknown,
    }
}

/// The pane, once two looks alike show the cursor: it slides in with that hidden and anywhere.
fn codex_settled(bridge: &dyn ServerBridge, block_id: &str) -> Option<CodexView> {
    let mut before = None;
    let mut view = None;
    wait(Duration::from_secs(1), || {
        let vt = capture(bridge, block_id);
        let hidden = vt.rfind("\x1b[?25l").is_some_and(|off| vt.rfind("\x1b[?25h").is_none_or(|on| on < off));
        view = codex_view(&vt);
        let same = !hidden && before == Some(view.clone());
        before = (!hidden).then(|| view.clone());
        same
    });
    view
}

fn codex_focus(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<bool> {
    for _ in 0..2 {
        if codex_settled(bridge, block_id).is_some_and(|v| v.focused) {
            return Ok(true);
        }
        bridge.write_block(block_id, b"\x1f")?;
        if wait(Duration::from_millis(1500), || codex_view(&capture(bridge, block_id)).is_some_and(|v| v.focused)) && codex_settled(bridge, block_id).is_some_and(|v| v.focused) {
            return Ok(true);
        }
    }
    Ok(false)
}

fn codex_close(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<bool> {
    if !codex_focus(bridge, block_id)? {
        return Ok(false);
    }
    let Some(before) = codex_settled(bridge, block_id) else { return Ok(true) };
    for key in [b"\x18", b"w"] {
        bridge.write_block(block_id, key)?;
        std::thread::sleep(Duration::from_millis(40));
    }
    let asks = || codex_asks_to_close(&capture(bridge, block_id));
    let gone = || {
        let vt = capture(bridge, block_id);
        // The last one's: the conversation's own first row is back.
        let alone = || cells(&vt).0.first().is_some_and(|r| r.iter().flatten().collect::<String>().trim_end().ends_with('‹'));
        codex_asks_to_close(&vt).is_none() && codex_view(&vt).map_or_else(alone, |v| v.tabs < before.tabs)
    };
    if !wait(Duration::from_secs(2), || asks().is_some() || gone()) {
        return Ok(false);
    }
    if let Some((row, column)) = asks() {
        if !click(bridge, block_id, row, column)? || !wait(Duration::from_secs(2), gone) {
            if asks().is_some() {
                bridge.write_block(block_id, b"\x1b")?;
            }
            return Ok(false);
        }
    }
    Ok(true)
}

// MARK: - In the logs

/// The conversation's side chats as its agent's log has them. None when it has no log.
fn logged(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str) -> Option<Vec<Logged>> {
    let main = conversation_log(bridge, block, agent)?;
    if agent == "codex" {
        return Some(codex_logged(&main));
    }
    Some(claude_logged(&main))
}

/// Which log the terminal's conversation has takes a look at its processes: kept for a while.
fn conversation_log(bridge: &dyn ServerBridge, block: &BlockSnapshot, agent: &str) -> Option<PathBuf> {
    #[cfg(test)]
    if let Some(path) = tests::LOGS.lock().get(&block.block_id) {
        return path.clone();
    }
    static LOGS: OnceLock<Mutex<HashMap<String, (Instant, Option<PathBuf>)>>> = OnceLock::new();
    let logs = LOGS.get_or_init(Default::default);
    if let Some((_, path)) = logs.lock().get(&block.block_id).filter(|(at, _)| at.elapsed() < Duration::from_secs(4)) {
        return path.clone();
    }
    let hosted = || bridge.app_server_thread(&block.block_id).and_then(|t| t["thread_id"].as_str().map(String::from));
    let path = match agent {
        "claude" => crate::dual_track::claude_conversation_log(block),
        _ => match hosted() {
            Some(id) => crate::codex_lookup::codex_data_dir("codex", |name| std::env::var_os(name))
                .and_then(|dir| crate::codex_lookup::find_rollout(&dir.join("sessions"), &id))
                .map(crate::codex_lookup::main_rollout),
            None => crate::dual_track::codex_conversation_log(block),
        },
    };
    let mut logs = logs.lock();
    logs.retain(|_, (at, _)| at.elapsed() < Duration::from_secs(60));
    logs.insert(block.block_id.clone(), (Instant::now(), path.clone()));
    path
}

#[derive(Default)]
struct Scan {
    /// Read up to here.
    offset: u64,
    chats: Vec<Logged>,
}

/// Claude Code's: a `system` record with every exchange of one chat, written anew as it grows and
/// without them when it is closed; its id is used again then. The log is read on from where it was
/// last read.
fn claude_logged(path: &Path) -> Vec<Logged> {
    use std::io::{Read, Seek, SeekFrom};
    const FIRST: u64 = 64 << 20;
    static SCANS: OnceLock<Mutex<HashMap<PathBuf, Scan>>> = OnceLock::new();
    let mut scans = SCANS.get_or_init(Default::default).lock();
    if scans.len() > 64 {
        scans.clear();
    }
    let scan = scans.entry(path.to_path_buf()).or_default();
    let mut read = || -> std::io::Result<()> {
        let mut file = std::fs::File::open(path)?;
        let len = file.metadata()?.len();
        if len < scan.offset {
            *scan = Scan::default();
        }
        if scan.offset == 0 {
            scan.offset = len.saturating_sub(FIRST);
        }
        file.seek(SeekFrom::Start(scan.offset))?;
        let mut new = Vec::new();
        file.take(len - scan.offset).read_to_end(&mut new)?;
        // A line still being written is read next time.
        let end = new.iter().rposition(|b| *b == b'\n').map_or(0, |n| n + 1);
        let mut at = scan.offset;
        for line in new[..end].split_inclusive(|b| *b == b'\n') {
            const MARK: &[u8] = b"\"cc-plugin-btw\"";
            if line.windows(MARK.len()).any(|w| w == MARK) {
                note_claude_record(&mut scan.chats, line, at);
            }
            at += line.len() as u64;
        }
        scan.offset += end as u64;
        Ok(())
    };
    if let Err(err) = read() {
        tracing::debug!(error = %err, "the side chats' log was not read");
    }
    scan.chats.clone()
}

fn note_claude_record(chats: &mut Vec<Logged>, line: &[u8], offset: u64) {
    let Ok(record) = serde_json::from_slice::<serde_json::Value>(line) else { return };
    let (row, data) = (&record["pluginRow"], &record["pluginRow"]["data"]);
    if row["plugin"] != "cc-plugin-btw" || data["key"] != "chat" {
        return;
    }
    let id = data["id"].as_str().unwrap_or("");
    let known = chats.iter().position(|c| c.key.split('@').next() == Some(id));
    let Some(exchanges) = data["value"].as_array() else {
        if let Some(i) = known {
            chats.remove(i);
        }
        return;
    };
    let exchanges: Vec<Exchange> = exchanges
        .iter()
        .filter_map(|e| {
            let question = e["question"].as_str()?.trim();
            let answer = crate::deck_log::truncate_message(e["answer"].as_str().unwrap_or("").trim());
            let state = if answer.is_empty() { State::Unanswered } else { State::Answered };
            Some(Exchange { question: crate::deck_log::truncate_message(question), state, answer, parts: vec![question.to_string()] })
        })
        .collect();
    if exchanges.is_empty() {
        return;
    }
    let i = known.unwrap_or_else(|| {
        let began = record["timestamp"].as_str().unwrap_or("").to_string();
        chats.push(Logged { key: format!("{id}@{offset}"), began, ..Logged::default() });
        chats.len() - 1
    });
    (chats[i].exchanges, chats[i].order) = (exchanges, offset);
}

/// Codex's: threads attached to the conversation's in the thread store beside the logs, each with a
/// rollout log of its own. The latest few.
fn codex_logged(main: &Path) -> Vec<Logged> {
    let read = || {
        let stem = main.file_stem()?.to_str()?;
        let id = stem.get(stem.len().checked_sub(36)?..)?;
        let home = main.ancestors().find(|d| d.file_name().is_some_and(|n| n == "sessions" || n == "archived_sessions"))?.parent()?;
        let db = fugue_agents::titles::stores::codex_state_db(home)?;
        Some(fugue_agents::titles::stores::codex_side_chats(&db, id))
    };
    let threads = read().unwrap_or_default();
    if threads.is_empty() {
        return Vec::new();
    }
    let went_on = last_user_message(&end_of(main, 1 << 20).unwrap_or_default());
    let count = threads.len() as u64;
    let chats = threads.into_iter().enumerate().filter_map(|(i, (id, log))| {
        let exchanges = codex_chat(&log)?;
        let (began, asked) = (exchanges.first()?.1.clone(), exchanges.last()?.1.clone());
        let followed = went_on.as_ref().is_some_and(|at| *at > asked);
        Some(Logged { key: id, began, order: count - i as u64, exchanges: exchanges.into_iter().map(|(e, _)| e).collect(), followed })
    });
    chats.collect()
}

fn end_of(path: &Path, limit: u64) -> Option<String> {
    use std::io::{Read, Seek, SeekFrom};
    let mut file = std::fs::File::open(path).ok()?;
    let len = file.metadata().ok()?.len();
    file.seek(SeekFrom::Start(len.saturating_sub(limit))).ok()?;
    let mut end = Vec::new();
    file.take(limit).read_to_end(&mut end).ok()?;
    Some(String::from_utf8_lossy(&end).into_owned())
}

/// What the user wrote in a completed `UserMessage` item (never what Codex adds: instructions, the
/// side chat's boundary).
fn user_message(payload: &serde_json::Value) -> Option<String> {
    let item = &payload["item"];
    if payload["type"] != "item_completed" || item["type"] != "UserMessage" {
        return None;
    }
    let parts = item["content"].as_array()?;
    Some(parts.iter().filter_map(|p| p["text"].as_str()).collect::<Vec<_>>().join("\n").trim().to_string())
}

fn last_user_message(log: &str) -> Option<String> {
    log.lines().rev().filter(|l| l.contains("\"UserMessage\"")).find_map(|l| {
        let record: serde_json::Value = serde_json::from_str(l).ok()?;
        user_message(&record["payload"])?;
        record["timestamp"].as_str().map(String::from)
    })
}

/// [`codex_exchanges`] of the log at `path`, read again only once it was written to.
fn codex_chat(path: &Path) -> Option<Vec<(Exchange, String)>> {
    type Read = (u64, Option<std::time::SystemTime>, Vec<(Exchange, String)>);
    static READ: OnceLock<Mutex<HashMap<PathBuf, Read>>> = OnceLock::new();
    let meta = std::fs::metadata(path).ok()?;
    let mut read = READ.get_or_init(Default::default).lock();
    if let Some((.., exchanges)) = read.get(path).filter(|(len, at, _)| (*len, *at) == (meta.len(), meta.modified().ok())) {
        return Some(exchanges.clone());
    }
    let exchanges = codex_exchanges(&end_of(path, 8 << 20)?);
    if read.len() > 128 {
        read.clear();
    }
    read.insert(path.to_path_buf(), (meta.len(), meta.modified().ok(), exchanges.clone()));
    Some(exchanges)
}

/// The exchanges in a side chat's rollout log, each with when it was asked.
fn codex_exchanges(log: &str) -> Vec<(Exchange, String)> {
    let mut all: Vec<(Exchange, String)> = Vec::new();
    for line in log.lines() {
        if !["\"UserMessage\"", "\"task_complete\"", "\"turn_aborted\""].iter().any(|k| line.contains(k)) {
            continue;
        }
        let Ok(record) = serde_json::from_str::<serde_json::Value>(line) else { continue };
        let payload = &record["payload"];
        let open = all.last_mut().filter(|(e, _)| e.state == State::Asking);
        if let Some(text) = user_message(payload) {
            // A message added while it answers belongs to the same answer.
            if let Some((open, _)) = open {
                open.question = format!("{}\n{text}", open.question);
                open.parts.push(text);
                continue;
            }
            all.push((Exchange::asked(&text), record["timestamp"].as_str().unwrap_or("").to_string()));
        } else if record["type"] == "event_msg" && (payload["type"] == "task_complete" || payload["type"] == "turn_aborted") {
            if let Some((open, _)) = open {
                open.answer = payload["last_agent_message"].as_str().unwrap_or("").trim().to_string();
                open.state = if open.answer.is_empty() { State::Unanswered } else { State::Answered };
            }
        }
    }
    all
}

#[cfg(test)]
#[path = "side_chats_tests.rs"]
mod tests;
