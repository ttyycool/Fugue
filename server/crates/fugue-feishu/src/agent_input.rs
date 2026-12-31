//! A prompt delivered to an agent's terminal UI so that the agent submits it: Fugue Agents' web
//! mode (`deckSend`, its model switches, a remote session's first prompt), the Feishu bridge's
//! replies to a tab that is not on the hosted app-server, a relay's kickoff typed into a sibling
//! tab, text of the user's own in an agent's question picker, and for clients the server's
//! `block.submit_prompt` (Fugue Agents' desktop) and the control socket's `send` with
//! `args.submit` (the CLI's `send --enter`).
//!
//! Text and Enter in one write, or Enter after a fixed pause the TUI may not have read the text
//! in, are taken as a paste by most agents (found in their installed builds, 2026-12-19): Codex
//! and TRAE (below); Cursor CLI turns `\r` in any chunk longer than one character into a newline
//! and counts an Enter less than 35 ms after two earlier input events as one too; Claude Code's
//! build has unbracketed-paste handling (`takesUnmarkedPaste`, its thresholds not readable).
//! Antigravity looks safe either way.
//!
//! Codex and TRAE take a burst of characters that arrives faster than anyone types as a paste, and
//! an Enter that follows such a burst within 120 ms (`PASTE_ENTER_SUPPRESS_WINDOW` in their TUI)
//! as part of it: a newline in the input, nothing sent. Fugue Agents' fixed 250 ms between the
//! text and the Enter only holds while the TUI reads its input at once. Busy, or handed a long
//! prompt, it reads the text late, with the Enter in the same batch (user report 2026-12-19: the
//! web Agents mode left a Codex prompt in its input with a new line under it). So:
//!
//! - Codex/TRAE: their own queue first, `<cli> queue --thread <id> --message=<text>`
//!   (`ServerBridge::queue_agent_prompt`, run by the server on the TUI's machine), as Fugue
//!   Agents' desktop does for a local tab (`DeckPromptDelivery`). The session's app-server hands
//!   the message to the TUI, which starts it after the turn, with no keys involved. Not for the
//!   TUI's own commands (`/model`) or Codex's shell escape (`!ls`), nor for a TUI on a remote
//!   app-server (`--remote`: the hosted one is reached with `app_server.prompt`).
//! - Codex at rest: typed. Codex 0.180 (2026-12-28) stops its queue when a turn is interrupted
//!   and starts it again only after the next turn that ends normally: a prompt queued meanwhile
//!   was never sent. At rest it also looks at its queue only every few seconds.
//! - Typed otherwise, and Enter sent once: after the text shows on the server's screen of the
//!   terminal (the TUI has read and drawn it) and the screen has been still for [`QUIET`], never
//!   sooner than [`MIN_SUBMIT_DELAY`] after the text, and at the latest after a deadline that grows
//!   with the text. One Enter, never a second one that could add a newline.
//! - Claude Code: typed, never pasted. It wraps what it takes for a paste in `<pasted_content>`
//!   tags, and the model then follows the user's own words more warily (user decision 2026-12-24).
//!   Measured with 2.1.358: a bracketed paste of a dozen lines or 900 characters is one, and so is
//!   an unbracketed burst of 2,000 characters; the same text in pieces ([`TYPED_PIECE`]) is not.
//!   After the Enter its input box is looked at: a prompt still in it is reported
//!   ([`Submitted::left_in_input`]), never sent again by itself (the Enter could answer a dialog
//!   that opened meanwhile). It stays, for one, when the text ends in a backslash: Claude Code
//!   takes the Enter as a line break then.

use crate::ServerBridge;
use fugue_protocol::{BlockSnapshot, Phase, WorkingSub};
use parking_lot::ReentrantMutex;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tracing::warn;

/// Never sooner than this between a prompt's text and its Enter (the old fixed pause, Fugue
/// Agents' `DeckPromptDelivery.submitDelay`).
pub const MIN_SUBMIT_DELAY: Duration = Duration::from_millis(250);
/// How long the screen stays still, with the text on it, before Enter: longer than the 120 ms
/// paste window, counted from when the TUI drew the text (it reads the keys before it draws).
pub const QUIET: Duration = Duration::from_millis(200);
/// How often the screen is looked at meanwhile.
const POLL: Duration = Duration::from_millis(25);
/// The screen changed since the text was written and then stayed still this long: Enter, even
/// when the text itself is not found (a TUI that shows it otherwise).
const SETTLED: Duration = Duration::from_millis(600);
/// Characters typed into Claude Code at once, and the pause between two such pieces.
const TYPED_PIECE: usize = 200;
const TYPED_PAUSE: Duration = Duration::from_millis(20);
/// How long after the Enter a prompt may still show in Claude Code's input box before it counts as
/// not sent. Only a prompt that stays there takes this long.
const LEFT_AFTER: Duration = Duration::from_secs(3);

/// The agents with a `queue` command (block `agent` ids).
pub fn has_queue(agent: Option<&str>) -> bool {
    matches!(agent, Some("codex" | "traex"))
}

/// Typed into the TUI, not queued: its own commands (`/model`), Codex's shell escape (`!ls`),
/// an empty text (`DeckPromptDelivery.canQueue`).
pub fn can_queue(text: &str) -> bool {
    let trimmed = text.trim();
    !trimmed.is_empty() && !trimmed.starts_with('/') && !trimmed.starts_with('!')
}

/// How a prompt reached the agent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Delivered {
    /// Handed to the agent's own queue.
    Queued,
    /// Typed, then Enter; `shown`: the text was seen on the screen before the Enter.
    Typed { shown: bool },
}

impl Delivered {
    pub fn id(self) -> &'static str {
        match self {
            Delivered::Queued => "queue",
            Delivered::Typed { .. } => "typed",
        }
    }
}

/// What became of a text typed (or pasted) and submitted with Enter.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Submitted {
    /// The text was seen on the screen before the Enter.
    pub shown: bool,
    /// The text still stood in Claude Code's input box after the Enter: probably not sent. False
    /// for the other agents, whose box is not looked at.
    pub left_in_input: bool,
}

/// When Enter follows typed text.
#[derive(Debug, Clone, Copy)]
pub struct SubmitTiming {
    pub min_delay: Duration,
    pub quiet: Duration,
    pub settled: Duration,
    pub deadline: Duration,
    /// How long the text may stay in Claude Code's input box after the Enter; zero: not looked at.
    pub left_after: Duration,
}

impl SubmitTiming {
    /// The deadline: 3 s, a second more for each 4,000 characters, at most 8 s.
    pub fn for_text(text: &str) -> Self {
        let extra = (text.chars().count() / 4000) as u64;
        Self {
            min_delay: MIN_SUBMIT_DELAY,
            quiet: QUIET,
            settled: SETTLED,
            deadline: Duration::from_secs((3 + extra).min(8)),
            left_after: LEFT_AFTER,
        }
    }

    /// No waiting at all: Enter right after the text (tests that run without pauses).
    pub fn immediate() -> Self {
        Self {
            min_delay: Duration::ZERO,
            quiet: Duration::ZERO,
            settled: Duration::ZERO,
            deadline: Duration::ZERO,
            left_after: Duration::ZERO,
        }
    }
}

/// Whether a chunk of picker keys (`dual_track::*_picker_key_chunks`) is text of the user's own:
/// not a key (an escape sequence, Space, Enter, another control byte).
pub fn is_typed_text(chunk: &[u8]) -> bool {
    !chunk.is_empty() && chunk != b" " && !chunk.starts_with(b"\x1b") && !(chunk.len() == 1 && chunk[0] < 0x20)
}

/// Picker keys typed one after another, `pause(chunk)` after each. Text of the user's own that an
/// Enter follows (the picker's "Other" field) goes as a prompt does ([`type_and_submit`] with
/// `timing`): the field shows the text before Enter, which a fixed pause does not make sure of
/// (an agent reading its input late gets both at once, a paste with a newline in it). After it,
/// the pause of an Enter. Blocking.
pub fn type_picker_keys(
    bridge: &dyn ServerBridge,
    block_id: &str,
    chunks: &[Vec<u8>],
    timing: &SubmitTiming,
    pause: impl Fn(&[u8]) -> Duration,
) -> anyhow::Result<()> {
    leave_side_chat(bridge, block_id)?;
    let mut i = 0;
    while i < chunks.len() {
        let chunk = chunks[i].as_slice();
        let submits = is_typed_text(chunk) && chunks.get(i + 1).is_some_and(|next| next.as_slice() == b"\r");
        if submits {
            type_and_submit(bridge, block_id, &String::from_utf8_lossy(chunk), timing)?;
            i += 2;
        } else {
            bridge.write_block(block_id, chunk)?;
            i += 1;
        }
        std::thread::sleep(pause(if submits { b"\r" } else { chunk }));
    }
    Ok(())
}

/// Held by whoever types into the terminal `block_id`, from the first key to the last: a prompt
/// typed while another goes in would end up inside it. The holder may take it again.
pub(crate) fn typing(bridge: &dyn ServerBridge, block_id: &str) -> Arc<ReentrantMutex<()>> {
    // None: another host's terminal, whose own server types there.
    bridge.last_prompt(block_id).map(|last| Arc::clone(&last.turn)).unwrap_or_default()
}

/// The agent is not in a turn of its own: a prompt typed now starts one. Only what it left running
/// in the background may still count as work. False while that is not known.
pub(crate) fn rests(block: &BlockSnapshot) -> bool {
    block.activity.as_ref().is_some_and(|a| match a.phase {
        Phase::Working => a.working.as_ref().is_some_and(|w| w.sub == WorkingSub::BackgroundOnly),
        Phase::Blocked => false,
        Phase::Idle | Phase::Done | Phase::Error => true,
    })
}

tokio::task_local! {
    static TRIGGER_INPUT: String;
}

/// Scoped to a single synchronous delivery, never to the terminal itself. Other
/// clients typing into the same terminal concurrently are still user input.
pub(crate) fn with_trigger_input<T>(block: &str, send: impl FnOnce() -> T) -> T {
    TRIGGER_INPUT.sync_scope(block.to_owned(), send)
}

pub fn is_trigger_input(block: &str) -> bool {
    TRIGGER_INPUT.try_with(|id| id == block).unwrap_or(false)
}

/// `text` to the agent in `block`: its queue when it has one that can take the text, else typed
/// with Enter once the TUI shows it. Blocking (waits on a subprocess or the screen): call it off
/// the async runtime.
pub fn deliver_prompt(bridge: &dyn ServerBridge, block: &BlockSnapshot, text: &str) -> anyhow::Result<Delivered> {
    if try_queue(bridge, block, text, false) {
        return Ok(Delivered::Queued);
    }
    let submitted = type_and_submit(bridge, &block.block_id, text, &SubmitTiming::for_text(text))?;
    Ok(Delivered::Typed { shown: submitted.shown })
}

/// The first half of [`deliver_prompt`]: true once the agent's queue took `text`; false when it
/// has none, cannot take this text, or refused it, and for a Codex at rest (the caller types it;
/// `clears`: into an input box it empties first, else only an empty one is typed into).
pub fn try_queue(bridge: &dyn ServerBridge, block: &BlockSnapshot, text: &str, clears: bool) -> bool {
    if !has_queue(block.agent.as_deref()) || !can_queue(text) {
        return false;
    }
    if block.agent.as_deref() == Some("codex") && bridge.get_block(&block.block_id).is_some_and(|b| rests(&b)) {
        let (_, typed) = crate::web_terminal::read_input_box(bridge, &block.block_id);
        if typed.is_some_and(|typed| clears || typed.is_empty()) {
            return false;
        }
    }
    match bridge.queue_agent_prompt(&block.block_id, text) {
        Ok(true) => {
            // Sent by the server if the turn it waits for is interrupted (`queue_after_interrupt`).
            crate::queue_after_interrupt::note_queued(bridge, &block.block_id, text);
            true
        }
        Ok(false) => false,
        Err(err) => {
            warn!(block = %block.block_id, error = %err, "the agent's queue refused a prompt; typing it");
            false
        }
    }
}

/// A single printable character (`y`, `1`, `好`): stays raw so single-key menus matching
/// `KeyCode::Char` still react, mirroring macOS `TerminalInputController.isSingleKey`.
fn is_single_key(text: &str) -> bool {
    let mut chars = text.chars();
    matches!((chars.next(), chars.next()), (Some(c), None) if !matches!(c, '\n' | '\r' | '\x1b'))
}

/// Types `text` into the terminal, then Enter once (see the module notes). When the terminal has
/// DEC mode 2004 (bracketed paste) enabled, multi-character / multiline text is automatically
/// encoded with Ghostty's paste encoder so TUIs receive an atomic paste frame instead of an
/// unbracketed burst. True when the text was seen on screen before the Enter.
pub fn type_and_submit(bridge: &dyn ServerBridge, block_id: &str, text: &str, timing: &SubmitTiming) -> anyhow::Result<Submitted> {
    submit_prompt_text(bridge, block_id, text, None, timing)
}

/// [`submit_prompt_text`], with `clear` after the agent's input box was emptied: nothing is typed
/// when it holds text that does not go.
pub fn submit_prompt(
    bridge: &dyn ServerBridge,
    block_id: &str,
    text: &str,
    bracketed: Option<bool>,
    clear: bool,
    timing: &SubmitTiming,
) -> anyhow::Result<Submitted> {
    let turn = typing(bridge, block_id);
    let _turn = turn.lock();
    if let Some(block) = bridge.get_block(block_id).filter(|_| clear) {
        crate::web_terminal::empty_box(bridge, &block)?;
    }
    submit_prompt_text(bridge, block_id, text, bracketed, timing)
}

/// [`type_and_submit`] with an explicit bracketed-paste choice: with `bracketed = true`, text is
/// wrapped between `ESC[200~` and `ESC[201~` (using Ghostty's paste encoder when DEC mode 2004 is
/// active, or stripping escape characters otherwise) so its lines stay one paste and the program
/// does not run them one by one.
pub fn paste_and_submit(bridge: &dyn ServerBridge, block_id: &str, text: &str, bracketed: bool, timing: &SubmitTiming) -> anyhow::Result<Submitted> {
    submit_prompt_text(bridge, block_id, text, Some(bracketed), timing)
}

/// Shared implementation for `block.submit_prompt`, [`type_and_submit`], and [`paste_and_submit`].
///
/// `bracketed`:
/// - `None`: typed for Claude Code (see the module's notes). For every other program, auto-detect from the terminal's live DEC mode 2004 state; when enabled (and `text` is
///   not a single printable key), encodes via Ghostty's paste encoder (`ServerBridge::encode_paste`).
/// - `Some(true)`: forces bracketed paste framing (still using Ghostty's paste encoder when mode
///   2004 is enabled).
/// - `Some(false)`: writes `text` without bracketed paste framing.
pub fn submit_prompt_text(
    bridge: &dyn ServerBridge,
    block_id: &str,
    text: &str,
    bracketed: Option<bool>,
    timing: &SubmitTiming,
) -> anyhow::Result<Submitted> {
    let clean_remote: String;
    let remote_text = if bracketed == Some(true) {
        clean_remote = text.replace('\x1b', "");
        clean_remote.as_str()
    } else {
        text
    };
    // A remote host's terminal: its own server checks its mode 2004 and waits on its screen.
    if let Some(submitted) = bridge.submit_prompt_elsewhere(block_id, remote_text, bracketed) {
        return submitted;
    }
    let turn = typing(bridge, block_id);
    let _turn = turn.lock();
    // Waits only while an interrupted prompt is deleted from the input box (`interrupt`).
    let last_prompt = bridge.last_prompt(block_id);
    let _typing = last_prompt.as_ref().map(|last| last.typing.read());
    leave_side_chat(bridge, block_id)?;

    let agent = bridge.get_block(block_id).and_then(|b| b.agent);
    let claude = agent.as_deref() == Some("claude");
    let spaced: String;
    let text = if matches!(agent.as_deref(), Some("codex" | "cursor")) && ends_in_mention(text) {
        spaced = format!("{text} ");
        spaced.as_str()
    } else {
        text
    };
    let typed = (claude && bracketed.is_none() && !is_single_key(text)).then(|| typed_text(text));
    let mode_2004 = bridge.bracketed_paste(block_id);
    let use_bracketed = match bracketed {
        _ if typed.is_some() => false,
        Some(explicit) => explicit,
        None => mode_2004 && !is_single_key(text),
    };
    let payload: Vec<u8> = if use_bracketed {
        if mode_2004 {
            if let Some(encoded) = bridge.encode_paste(block_id, text.as_bytes()) {
                encoded
            } else {
                format!("\x1b[200~{}\x1b[201~", text.replace('\x1b', "")).into_bytes()
            }
        } else {
            format!("\x1b[200~{}\x1b[201~", text.replace('\x1b', "")).into_bytes()
        }
    } else {
        typed.as_deref().unwrap_or(text).as_bytes().to_vec()
    };
    let write = || match &typed {
        Some(text) => type_in_pieces(bridge, block_id, text, if timing.min_delay.is_zero() { Duration::ZERO } else { TYPED_PAUSE }),
        None => bridge.write_block(block_id, &payload),
    };

    let visible_text: String = if use_bracketed {
        let inner = payload
            .strip_prefix(b"\x1b[200~")
            .and_then(|s| s.strip_suffix(b"\x1b[201~"))
            .unwrap_or(&payload);
        String::from_utf8_lossy(inner).into_owned()
    } else {
        typed.as_deref().unwrap_or(text).to_string()
    };
    let Ok(first) = bridge.capture_viewport(block_id, false) else {
        // A screen this server cannot read (a remote host's terminal whose server predates
        // `block.submit_prompt`): Enter after the minimum pause, as before.
        write()?;
        std::thread::sleep(timing.min_delay);
        bridge.write_block(block_id, b"\r")?;
        return Ok(Submitted::default());
    };
    let needle = needle(&visible_text);
    let screen = |id: &str| bridge.capture_viewport(id, false).unwrap_or_default();
    let before = Marks::of(&first, &needle);
    let still_before = still_view(&screen(block_id));
    write()?;
    let written = Instant::now();
    let mut last = still_before.clone();
    let mut changed_at: Option<Instant> = None;
    let mut shown = false;
    loop {
        let now = Instant::now();
        let raw = screen(block_id);
        let still = still_view(&raw);
        if still != last {
            last = still;
            changed_at = Some(now);
            shown = Marks::of(&raw, &needle).more_than(&before);
        }
        let waited = now.duration_since(written);
        if waited >= timing.min_delay {
            if let Some(at) = changed_at {
                let quiet = now.duration_since(at);
                if (shown && quiet >= timing.quiet) || quiet >= timing.settled {
                    break;
                }
            }
        }
        if waited >= timing.deadline {
            warn!(block = %block_id, shown, "the terminal did not settle with the prompt on screen; pressing Enter anyway");
            break;
        }
        std::thread::sleep(POLL);
    }
    let held = claude && !timing.left_after.is_zero() && holds(bridge, block_id, &needle);
    bridge.write_block(block_id, b"\r")?;
    let left_in_input = held && stays(bridge, block_id, &needle, timing.left_after);
    if left_in_input {
        warn!(block = %block_id, "the prompt still stands in Claude Code's input box after Enter");
    } else if let Some(last) = &last_prompt {
        last.set(text);
    }
    let text = text.trim_end();
    if let Some(block) = bridge.get_block(block_id) {
        crate::side_question::submitted(bridge, &block, text);
        crate::typed_queue::note_typed(&block, text);
    }
    Ok(Submitted { shown, left_in_input })
}

/// Its last word is a file (`@name`) or a skill (`$name`): Codex 0.180 and Cursor then open their
/// list of them, and the Enter meant to send the prompt takes the list's first row instead: the
/// prompt stays in the box with another name in it (2026-12-28). A space after it closes the list.
pub(crate) fn ends_in_mention(text: &str) -> bool {
    text.rsplit(char::is_whitespace).next().is_some_and(|word| word.starts_with(['@', '$']))
}

/// `text` as keys: line breaks as `\n`, which Claude Code takes as one in the input (a `\r` would
/// submit), a tab as the four spaces it makes of a pasted one (typed, it is dropped), and no other
/// control character.
pub(crate) fn typed_text(text: &str) -> String {
    text.replace("\r\n", "\n").replace('\r', "\n").replace('\t', "    ").chars().filter(|c| *c == '\n' || !c.is_control()).collect()
}

/// `text` in pieces of [`TYPED_PIECE`] characters, `pause` between two.
pub(crate) fn type_in_pieces(bridge: &dyn ServerBridge, block_id: &str, text: &str, pause: Duration) -> anyhow::Result<()> {
    let mut rest = text;
    while !rest.is_empty() {
        let end = rest.char_indices().nth(TYPED_PIECE).map_or(rest.len(), |(at, _)| at);
        bridge.write_block(block_id, rest[..end].as_bytes())?;
        rest = &rest[end..];
        if !rest.is_empty() {
            std::thread::sleep(pause);
        }
    }
    Ok(())
}

/// Claude Code's input box holds the text that ends in `needle`, or a paste's placeholder.
fn holds(bridge: &dyn ServerBridge, block_id: &str, needle: &str) -> bool {
    // A last backslash is gone once the Enter made it a line break.
    let needle = needle.trim_end_matches('\\');
    let Some(text) = bridge.capture_vt(block_id).ok().and_then(|vt| crate::web_terminal::claude_box_text(&String::from_utf8_lossy(&vt))) else {
        return false;
    };
    let text = flat(&text);
    !needle.is_empty() && text.contains(needle) || text.contains("[Pastedtext#")
}

/// The text is in the box for all of `within` after the Enter.
fn stays(bridge: &dyn ServerBridge, block_id: &str, needle: &str, within: Duration) -> bool {
    let entered = Instant::now();
    while holds(bridge, block_id, needle) {
        if entered.elapsed() >= within {
            return true;
        }
        std::thread::sleep(POLL * 2);
    }
    false
}

/// What is typed is for the agent's conversation, not for its side chat or side question panel
/// (`/btw`), which has the keys while it is open.
pub(crate) fn leave_side_chat(bridge: &dyn ServerBridge, block_id: &str) -> anyhow::Result<()> {
    match bridge.get_block(block_id) {
        Some(block) => crate::side_question::leave(bridge, &block),
        None => Ok(()),
    }
}

/// What marks the text on screen: its end (up to 16 characters, spaces and box lines left out,
/// as a wrapped input box draws it), or a TUI's stand-in for a long paste ("[Pasted Content …]").
#[derive(Debug, Default, PartialEq)]
struct Marks {
    tail: usize,
    pasted: usize,
}

impl Marks {
    fn of(screen: &str, needle: &str) -> Self {
        let flat = flat(screen);
        let lower = flat.to_lowercase();
        Self {
            tail: if needle.is_empty() { 0 } else { flat.matches(needle).count() },
            pasted: lower.matches("[pasted").count(),
        }
    }

    fn more_than(&self, before: &Marks) -> bool {
        self.tail > before.tail || self.pasted > before.pasted
    }
}

/// Spaces, line breaks and box-drawing characters left out.
pub(crate) fn flat(text: &str) -> String {
    text.chars().filter(|c| !c.is_whitespace() && !('\u{2500}'..='\u{257F}').contains(c)).collect()
}

fn needle(text: &str) -> String {
    let flat: Vec<char> = flat(text).chars().collect();
    flat[flat.len().saturating_sub(16)..].iter().collect()
}

/// The screen without what ticks while nothing happens (spinners, timers): what "still" compares.
fn still_view(screen: &str) -> String {
    screen
        .chars()
        .filter(|c| {
            !c.is_ascii_digit()
                && !('\u{2800}'..='\u{28FF}').contains(c)
                && !"✳✻✶✢✽·•●○◦◐◓◑◒⏺*|/-\\".contains(*c)
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::queue_terminal_stand_in::QueueTerminal;
    use parking_lot::Mutex;
    use serde_json::Value;

    #[test]
    fn queue_takes_prompts_not_commands() {
        assert!(can_queue("fix the build"));
        assert!(can_queue("-p is a prompt too"));
        assert!(can_queue("  multi\nline  "));
        assert!(!can_queue("/model gpt-5.4"));
        assert!(!can_queue("  !ls -la"));
        assert!(!can_queue(" \n "));
        assert!(has_queue(Some("codex")) && has_queue(Some("traex")));
        assert!(!has_queue(Some("claude")) && !has_queue(None));
    }

    #[test]
    fn a_space_after_a_name_keeps_the_agents_list_closed() {
        for text in ["see @README", "@README", "use $review", "two\n@src/a.rs"] {
            assert!(ends_in_mention(text), "{text}");
        }
        for text in ["see @README please", "mail me at a@b.c", "costs 5$", "@README ", ""] {
            assert!(!ends_in_mention(text), "{text}");
        }
        for (agent, sent) in [("cursor", "see @README "), ("claude", "see @README"), ("agy", "see @README")] {
            let term = QueueTerminal::new(agent, "ai-mention");
            term.send("see @README");
            assert_eq!(term.writes().concat(), format!("{sent}\r"), "{agent}");
        }
    }

    #[test]
    fn the_text_is_found_wrapped_in_a_box_and_ticks_are_still() {
        let n = needle("fix the flaky build\nthen run the tests");
        assert_eq!(n, "dthenrunthetests");
        let screen = "╭────╮\n│ > fix the flaky build then run │\n│   the tests                    │\n╰────╯";
        assert_eq!(Marks::of(screen, &n).tail, 1);
        assert_eq!(Marks::of("› [Pasted Content 5021 chars]", &n).pasted, 1);
        assert_eq!(still_view("⠋ Working (12s • esc to interrupt)"), still_view("⠙ Working (13s • esc to interrupt)"));
        assert_ne!(still_view("› hello"), still_view("› hello world"));
    }

    /// A terminal whose screen shows what was typed `echo_after` after it was written (a TUI that
    /// reads its input late), and records each write with its time.
    struct LateEcho {
        echo_after: Duration,
        writes: Mutex<Vec<(String, Instant)>>,
        queue: Mutex<Option<anyhow::Result<bool>>>,
        /// Its screen cannot be read here (a remote host's terminal).
        unreadable: bool,
        /// Typed and submitted by the server that runs it (`submit_prompt_elsewhere`).
        elsewhere: Mutex<Vec<(String, Option<bool>)>>,
        submits_elsewhere: bool,
        /// Simulated DEC mode 2004 state on the local terminal.
        mode_2004: bool,
    }

    impl LateEcho {
        fn new(echo_after: Duration) -> Self {
            Self {
                echo_after,
                writes: Mutex::new(Vec::new()),
                queue: Mutex::new(None),
                unreadable: false,
                elsewhere: Mutex::new(Vec::new()),
                submits_elsewhere: false,
                mode_2004: false,
            }
        }
    }

    /// A Claude Code whose side chat has the keys until `leaves_with` comes.
    struct SideChat {
        leaves_with: &'static str,
        writes: Mutex<Vec<String>>,
    }

    impl ServerBridge for SideChat {
        fn list_sessions(&self) -> Vec<fugue_protocol::SessionSnapshot> {
            Vec::new()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            Some(block("claude"))
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("no")
        }
        fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
            self.writes.lock().push(String::from_utf8_lossy(data).into_owned());
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            let left = self.writes.lock().iter().any(|w| w == self.leaves_with);
            let mouse = if self.leaves_with == CLICK { "\u{1b}[?1000h\u{1b}[?1006h" } else { "" };
            Ok(format!("{mouse}{}", crate::claude_side_chat::tests::answered(!left)).into_bytes())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("no")
        }
        fn app_server_thread(&self, _: &str) -> Option<Value> {
            None
        }
    }

    /// On the conversation's input box, at the end of its row.
    const CLICK: &str = "\u{1b}[<0;90;13M\u{1b}[<0;90;13m";

    /// While Claude Code's side chat has the keys, a prompt is typed only once the conversation has
    /// them again; never into the side chat.
    #[test]
    fn a_prompt_leaves_claudes_side_chat_first() {
        for (leaves_with, keys) in [(CLICK, vec![CLICK]), ("\t", vec!["\u{18}", "\t"]), ("\u{1b}", vec!["\u{18}", "\t", "\u{1b}"])] {
            let term = SideChat { leaves_with, writes: Mutex::default() };
            type_and_submit(&term, "block:a", "fix it", &SubmitTiming::immediate()).unwrap();
            assert_eq!(*term.writes.lock(), [keys, vec!["fix it", "\r"]].concat());
        }
        let stuck = SideChat { leaves_with: "never", writes: Mutex::default() };
        assert!(type_and_submit(&stuck, "block:a", "fix it", &SubmitTiming::immediate()).is_err());
        assert_eq!(*stuck.writes.lock(), ["\u{18}", "\t", "\u{1b}"], "one Esc only, and no prompt");
    }

    /// A Claude Code terminal: what is typed stands in its input box, 15 rows of it at most, until
    /// an Enter sends it; one after a backslash is a line break, one while it is `deaf` is lost.
    struct ClaudeBox {
        writes: Mutex<Vec<String>>,
        deaf: bool,
        /// How long after an Enter the screen still shows the box as it was.
        redraws_after: Duration,
        entered: Mutex<Option<(Instant, String)>>,
        input: Mutex<String>,
    }

    impl ClaudeBox {
        fn new() -> Self {
            Self { writes: Mutex::default(), deaf: false, redraws_after: Duration::ZERO, entered: Mutex::default(), input: Mutex::default() }
        }
        fn screen(&self) -> String {
            let input = match self.entered.lock().as_ref() {
                Some((at, before)) if at.elapsed() < self.redraws_after => before.clone(),
                _ => self.input.lock().clone(),
            };
            let rows: Vec<&str> = input.split('\n').collect();
            let hidden = rows.len().saturating_sub(15);
            let top = if hidden > 0 { format!("─── ↑ {hidden} more ─────────") } else { "─".repeat(40) };
            let mut shown: Vec<String> = rows[hidden..].iter().map(|r| format!("  {r}")).collect();
            if hidden == 0 {
                shown[0] = format!("❯ {}", rows[0]);
            }
            format!("⏺ an answer\n\n{top}\n{}\n{}\n  ⏵⏵ auto mode on", shown.join("\n"), "─".repeat(40))
        }
    }

    impl ServerBridge for ClaudeBox {
        fn list_sessions(&self) -> Vec<fugue_protocol::SessionSnapshot> {
            Vec::new()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            Some(block("claude"))
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("no")
        }
        fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
            let data = String::from_utf8_lossy(data).into_owned();
            let mut input = self.input.lock();
            if data != "\r" {
                input.push_str(data.trim_start_matches("\u{1b}[200~").trim_end_matches("\u{1b}[201~"));
            } else if !self.deaf {
                *self.entered.lock() = Some((Instant::now(), input.clone()));
                if input.ends_with('\\') {
                    input.pop();
                    input.push('\n');
                } else {
                    input.clear();
                }
            }
            self.writes.lock().push(data);
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(self.screen())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(self.screen())
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            Ok(self.screen().into_bytes())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("no")
        }
        fn bracketed_paste(&self, _: &str) -> bool {
            true
        }
        fn encode_paste(&self, _: &str, data: &[u8]) -> Option<Vec<u8>> {
            Some([b"\x1b[200~", data, b"\x1b[201~"].concat())
        }
        fn app_server_thread(&self, _: &str) -> Option<Value> {
            None
        }
    }

    /// Claude Code gets a prompt typed, a long one in pieces, though its terminal takes bracketed
    /// pastes; an explicit paste stays one.
    #[test]
    fn claude_code_gets_a_prompt_typed_not_pasted() {
        let quick = SubmitTiming { left_after: Duration::from_millis(300), ..SubmitTiming::for_text("x") };
        let term = ClaudeBox::new();
        let submitted = type_and_submit(&term, "block:a", "one\r\ntwo\rthree\t\u{1b}[31m", &quick).unwrap();
        assert_eq!(submitted, Submitted { shown: true, left_in_input: false });
        assert_eq!(*term.writes.lock(), ["one\ntwo\nthree    [31m", "\r"]);

        let long = "很长的一行 ".repeat(150);
        let term = ClaudeBox::new();
        assert_eq!(type_and_submit(&term, "block:a", &long, &quick).unwrap(), Submitted { shown: true, left_in_input: false });
        let writes = term.writes.lock().clone();
        let (enter, pieces) = writes.split_last().unwrap();
        assert_eq!((enter.as_str(), pieces.concat()), ("\r", long));
        assert!(pieces.len() == 5 && pieces.iter().all(|p| p.chars().count() <= TYPED_PIECE), "{}", pieces.len());

        let term = ClaudeBox::new();
        paste_and_submit(&term, "block:a", "fix it", true, &quick).unwrap();
        assert_eq!(*term.writes.lock(), ["\u{1b}[200~fix it\u{1b}[201~", "\r"]);
    }

    /// A prompt that still stands in Claude Code's input box after the Enter is reported, and the
    /// Enter is not pressed again. One that the TUI only clears late was sent.
    #[test]
    fn a_prompt_left_in_claudes_input_box_is_reported() {
        let quick = SubmitTiming { left_after: Duration::from_millis(600), ..SubmitTiming::for_text("x") };
        let tall = (1..=40).map(|i| format!("line {i}")).collect::<Vec<_>>().join("\n");
        for (text, deaf, left) in [
            ("fix the build", false, false),
            ("fix the build", true, true),
            ("a path that ends in \\", false, true),
            (tall.as_str(), false, false),
            (tall.as_str(), true, true),
        ] {
            let term = ClaudeBox { deaf, redraws_after: Duration::from_millis(250), ..ClaudeBox::new() };
            let submitted = type_and_submit(&term, "block:a", text, &quick).unwrap();
            assert_eq!(submitted, Submitted { shown: true, left_in_input: left }, "{text} deaf {deaf}");
            assert_eq!(term.writes.lock().iter().filter(|w| *w == "\r").count(), 1, "one Enter");
        }
    }

    impl ServerBridge for LateEcho {
        fn list_sessions(&self) -> Vec<fugue_protocol::SessionSnapshot> {
            Vec::new()
        }
        fn get_block(&self, _: &str) -> Option<BlockSnapshot> {
            None
        }
        fn create_block(&self, _: Option<&str>, _: Option<&str>, _: Option<Vec<String>>, _: Option<String>) -> anyhow::Result<BlockSnapshot> {
            anyhow::bail!("no")
        }
        fn write_block(&self, _: &str, data: &[u8]) -> anyhow::Result<()> {
            self.writes.lock().push((String::from_utf8_lossy(data).into_owned(), Instant::now()));
            Ok(())
        }
        fn resize_block(&self, _: &str, _: u16, _: u16) -> anyhow::Result<()> {
            Ok(())
        }
        fn capture_plain(&self, _: &str, _: bool) -> anyhow::Result<String> {
            Ok(String::new())
        }
        fn capture_viewport(&self, _: &str, _: bool) -> anyhow::Result<String> {
            if self.unreadable {
                anyhow::bail!("not supported for a remote terminal");
            }
            let now = Instant::now();
            let shown: String = self
                .writes
                .lock()
                .iter()
                .filter(|(_, at)| now.duration_since(*at) >= self.echo_after)
                .map(|(t, _)| t.clone())
                .collect();
            Ok(format!("› {shown}"))
        }
        fn capture_vt(&self, _: &str) -> anyhow::Result<Vec<u8>> {
            Ok(Vec::new())
        }
        fn subscribe_raw_output(&self, _: &str) -> anyhow::Result<tokio::sync::broadcast::Receiver<Vec<u8>>> {
            anyhow::bail!("no")
        }
        fn queue_agent_prompt(&self, _: &str, _: &str) -> anyhow::Result<bool> {
            self.queue.lock().take().unwrap_or(Ok(false))
        }
        fn bracketed_paste(&self, _: &str) -> bool {
            self.mode_2004
        }
        fn encode_paste(&self, _: &str, data: &[u8]) -> Option<Vec<u8>> {
            if !self.mode_2004 {
                return None;
            }
            let sanitized: Vec<u8> = data
                .iter()
                .map(|&b| if matches!(b, 0x00 | 0x03 | 0x1b | 0x7f) { b' ' } else { b })
                .collect();
            let mut out = b"\x1b[200~".to_vec();
            out.extend_from_slice(&sanitized);
            out.extend_from_slice(b"\x1b[201~");
            Some(out)
        }
        fn submit_prompt_elsewhere(&self, _: &str, text: &str, bracketed: Option<bool>) -> Option<anyhow::Result<Submitted>> {
            self.submits_elsewhere.then(|| {
                self.elsewhere.lock().push((text.to_string(), bracketed));
                Ok(Submitted { shown: true, left_in_input: true })
            })
        }
        fn app_server_thread(&self, _: &str) -> Option<Value> {
            None
        }
    }

    fn block(agent: &str) -> BlockSnapshot {
        serde_json::from_value(serde_json::json!({
            "block_id": "block:a", "window_id": "window:a", "session_id": "session:a", "title": "", "label": null,
            "program_name": agent, "cwd": "/w", "cols": 80, "rows": 24, "cell_width": 0, "cell_height": 0, "pid": 1,
            "foreground_group": 2, "starting": false, "exited": null, "output_seq": 0, "statuses": {}, "agent": agent
        }))
        .unwrap()
    }

    /// The TUI draws the text 700 ms after it was written: Enter waits for it (and the quiet after
    /// it), where the fixed 250 ms would have come before the TUI even read the text.
    #[test]
    fn enter_waits_until_a_late_terminal_shows_the_text() {
        let term = LateEcho::new(Duration::from_millis(700));
        let submitted = type_and_submit(&term, "block:a", "fix the build", &SubmitTiming::for_text("x")).unwrap();
        assert_eq!(submitted, Submitted { shown: true, left_in_input: false });
        let writes = term.writes.lock().clone();
        assert_eq!(writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(), ["fix the build", "\r"]);
        let gap = writes[1].1 - writes[0].1;
        assert!(gap >= Duration::from_millis(700) + QUIET, "{gap:?}");
        assert!(gap < Duration::from_millis(2000), "{gap:?}");
    }

    /// A terminal that shows the text at once still gets the old minimum pause.
    #[test]
    fn a_quick_terminal_keeps_the_minimum_pause() {
        let term = LateEcho::new(Duration::ZERO);
        assert!(type_and_submit(&term, "block:a", "hello there", &SubmitTiming::for_text("x")).unwrap().shown);
        let writes = term.writes.lock().clone();
        let gap = writes[1].1 - writes[0].1;
        assert!(gap >= MIN_SUBMIT_DELAY && gap < Duration::from_millis(900), "{gap:?}");
    }

    /// A terminal that never shows anything gets its one Enter at the deadline, never a second.
    #[test]
    fn a_silent_terminal_gets_one_enter_at_the_deadline() {
        let term = LateEcho::new(Duration::from_secs(3600));
        let timing = SubmitTiming { deadline: Duration::from_millis(500), ..SubmitTiming::for_text("x") };
        assert!(!type_and_submit(&term, "block:a", "hello", &timing).unwrap().shown);
        let writes = term.writes.lock().clone();
        assert_eq!(writes.iter().filter(|(t, _)| t == "\r").count(), 1);
        assert!(writes[1].1 - writes[0].1 >= Duration::from_millis(500));
    }

    /// A remote host's terminal: its own server submits the prompt when it can (nothing typed
    /// here); else, with a screen this server cannot read, Enter after the old minimum pause.
    #[test]
    fn a_terminal_on_another_server_is_submitted_there_or_after_the_old_pause() {
        let there = LateEcho { submits_elsewhere: true, ..LateEcho::new(Duration::ZERO) };
        let submitted = type_and_submit(&there, "block:a@host", "fix it", &SubmitTiming::for_text("x")).unwrap();
        assert!(submitted.shown && submitted.left_in_input, "what the other server says is passed on");
        assert_eq!(*there.elsewhere.lock(), [("fix it".to_string(), None)]);
        assert!(there.writes.lock().is_empty());

        let unread = LateEcho { unreadable: true, ..LateEcho::new(Duration::ZERO) };
        assert!(!type_and_submit(&unread, "block:a@host", "fix it", &SubmitTiming::for_text("x")).unwrap().shown);
        let writes = unread.writes.lock().clone();
        assert_eq!(writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(), ["fix it", "\r"]);
        let gap = writes[1].1 - writes[0].1;
        assert!(gap >= MIN_SUBMIT_DELAY && gap < Duration::from_millis(900), "{gap:?}");
    }

    /// Picker keys: arrows and Space go as they are; text of the user's own and its Enter go as a
    /// prompt does, the Enter once the late terminal shows the text.
    #[test]
    fn picker_text_waits_for_the_field_and_keys_do_not() {
        assert!(is_typed_text("全部模块".as_bytes()) && is_typed_text(b"x"));
        assert!(!is_typed_text(b"\x1b[B") && !is_typed_text(b" ") && !is_typed_text(b"\r") && !is_typed_text(b"\x1b"));
        let term = LateEcho::new(Duration::from_millis(500));
        let chunks = vec![b"\x1b[B".to_vec(), b" ".to_vec(), "全部模块".as_bytes().to_vec(), b"\r".to_vec()];
        type_picker_keys(&term, "block:a", &chunks, &SubmitTiming::for_text("x"), |_| Duration::from_millis(10)).unwrap();
        let writes = term.writes.lock().clone();
        assert_eq!(writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(), ["\x1b[B", " ", "全部模块", "\r"]);
        assert!(writes[1].1 - writes[0].1 < Duration::from_millis(300), "keys keep their own pause");
        let gap = writes[3].1 - writes[2].1;
        assert!(gap >= Duration::from_millis(500) + QUIET, "Enter after the field showed the text: {gap:?}");
        // Without pauses (tests): Enter right after the text.
        let quick = LateEcho::new(Duration::from_secs(3600));
        type_picker_keys(&quick, "block:a", &chunks[2..], &SubmitTiming::immediate(), |_| Duration::ZERO).unwrap();
        let writes = quick.writes.lock().clone();
        assert!(writes[1].1 - writes[0].1 < Duration::from_millis(200));
    }

    /// A bracketed paste: the text between `ESC[200~` and `ESC[201~`, escape characters left out
    /// of it, then Enter once the text shows; a remote host's server is asked to paste it so.
    #[test]
    fn a_bracketed_paste_is_wrapped_and_waited_for() {
        let term = LateEcho::new(Duration::from_millis(300));
        assert!(paste_and_submit(&term, "block:a", "one\rtwo\u{1b}[201~", true, &SubmitTiming::for_text("x")).unwrap().shown);
        let writes = term.writes.lock().clone();
        assert_eq!(writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(), ["\u{1b}[200~one\rtwo[201~\u{1b}[201~", "\r"]);
        assert!(writes[1].1 - writes[0].1 >= Duration::from_millis(300) + QUIET);
        let there = LateEcho { submits_elsewhere: true, ..LateEcho::new(Duration::ZERO) };
        assert!(paste_and_submit(&there, "block:a@host", "x\u{1b}y", true, &SubmitTiming::for_text("x")).unwrap().shown);
        assert_eq!(*there.elsewhere.lock(), [("xy".to_string(), Some(true))]);
    }

    /// Auto mode (`type_and_submit` / `submit_prompt_text(..., None, ...)`): wraps multi-char text
    /// via Ghostty paste encoding when DEC mode 2004 is enabled, keeps single printable keys raw,
    /// and still waits for the screen to show the text before pressing Enter.
    #[test]
    fn auto_mode_uses_ghostty_paste_when_mode_2004_is_enabled() {
        let term = LateEcho { mode_2004: true, ..LateEcho::new(Duration::from_millis(300)) };
        assert!(type_and_submit(&term, "block:a", "line1\nline2\u{1b}x", &SubmitTiming::for_text("x")).unwrap().shown);
        let writes = term.writes.lock().clone();
        assert_eq!(
            writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(),
            ["\u{1b}[200~line1\nline2 x\u{1b}[201~", "\r"]
        );
        assert!(writes[1].1 - writes[0].1 >= Duration::from_millis(300) + QUIET);

        // Single printable key stays raw even with mode 2004 enabled.
        let single = LateEcho { mode_2004: true, ..LateEcho::new(Duration::ZERO) };
        assert!(type_and_submit(&single, "block:a", "y", &SubmitTiming::for_text("y")).unwrap().shown);
        let writes = single.writes.lock().clone();
        assert_eq!(writes.iter().map(|(t, _)| t.as_str()).collect::<Vec<_>>(), ["y", "\r"]);
    }

    /// Codex's queue when it takes the prompt; typed when it cannot, or refuses; commands and
    /// other agents always typed.
    #[test]
    fn codex_prompts_go_to_its_queue_first() {
        let term = LateEcho::new(Duration::ZERO);
        *term.queue.lock() = Some(Ok(true));
        assert_eq!(deliver_prompt(&term, &block("codex"), "fix it").unwrap(), Delivered::Queued);
        assert!(term.writes.lock().is_empty());
        *term.queue.lock() = Some(Err(anyhow::anyhow!("queue timed out")));
        assert_eq!(deliver_prompt(&term, &block("codex"), "fix it").unwrap(), Delivered::Typed { shown: true });
        assert_eq!(deliver_prompt(&term, &block("traex"), "fix it").unwrap(), Delivered::Typed { shown: true });
        *term.queue.lock() = Some(Ok(true));
        assert_eq!(deliver_prompt(&term, &block("codex"), "/model").unwrap(), Delivered::Typed { shown: true });
        assert_eq!(deliver_prompt(&term, &block("claude"), "hi").unwrap(), Delivered::Typed { shown: true });
        assert!(term.queue.lock().is_some(), "neither a command nor Claude asks the queue");
    }
}
