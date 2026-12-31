//! What a topic's cards show of its agent's record, saved with the topic (`ShownRecord`), and how
//! a server started later goes on from it. That server has nothing of the stream's memory
//! (`PaneState`), and what the agent happens to be doing says neither which turns are on the cards
//! nor whether the last card is still being written.

use super::super::topics::{compact_payload_hash, LastCard, ShownRecord};
use super::*;
use fugue_conversations::dual_track::{TranscriptTurn, TranscriptTurnKind};

fn is_user(turn: &TranscriptTurn) -> bool {
    turn.kind == TranscriptTurnKind::User
}

/// The first turn of the conversation in which somebody says something.
fn first_said(turns: &[TranscriptTurn]) -> Option<usize> {
    turns.iter().position(|t| matches!(t.kind, TranscriptTurnKind::User | TranscriptTurnKind::Assistant))
}

/// Nobody has said anything in the conversation yet.
pub(super) fn is_blank(turns: &[TranscriptTurn]) -> bool {
    first_said(turns).is_none()
}

/// The agent's turn that opens the conversation, with no prompt before it.
pub(super) fn opening(turns: &[TranscriptTurn]) -> Option<usize> {
    first_said(turns).filter(|at| !is_user(&turns[*at]))
}

/// That turn, when nobody has said anything after it.
pub(super) fn only_opening(turns: &[TranscriptTurn]) -> Option<usize> {
    opening(turns).filter(|at| is_blank(&turns[at + 1..]))
}

/// The user turn with `later` after it, or the opening one with all of them after it.
fn turn_before(later: usize, turns: &[TranscriptTurn]) -> Option<usize> {
    let users: Vec<usize> = (0..turns.len()).filter(|i| is_user(&turns[*i])).collect();
    match users.len().checked_sub(later + 1) {
        Some(at) => Some(users[at]),
        None => opening(turns).filter(|_| users.len() == later),
    }
}

/// The turn at `at` (a user turn, or the opening one) and what followed it, up to the next user
/// turn, as the cards show them.
fn turn_lines(turns: &[TranscriptTurn], at: usize, include_thinking: bool) -> Vec<String> {
    let end = turns[at + 1..].iter().position(is_user).map_or(turns.len(), |n| at + 1 + n);
    render_virtual_screen(&turns[at..end], include_thinking)
}

fn hash(lines: &[String]) -> String {
    compact_payload_hash(&lines.join("\n"))
}

/// The topic has a new last card, or none that goes on.
pub(super) fn set_last_card(ps: &mut PaneState, binding: &mut TopicBinding, last_card: LastCard) {
    if let Some(shown) = binding.shown.as_mut() {
        shown.last_card = last_card;
    }
    if let Some((_, card)) = ps.restoring.as_mut() {
        *card = last_card;
    }
}

/// How a pass of the sync left a topic's cards.
pub(super) struct Pass<'a> {
    pub(super) buffer: &'a TerminalStreamBuffer,
    /// The segments that have no card.
    pub(super) unsent: &'a [ClassifiedSegment],
    /// Every card took what it was sent.
    pub(super) complete: bool,
    /// The last card is a finished turn's.
    pub(super) finished: bool,
    /// The record has nothing new to show.
    pub(super) no_text: bool,
    /// It has a prompt from Feishu with nothing in answer yet.
    pub(super) unanswered: bool,
}

impl ShownRecord {
    /// The cards show all `reading` holds. None for a reading of no conversation.
    pub(super) fn all_of(reading: &TrackAReading, include_thinking: bool, last_card: LastCard) -> Option<Self> {
        Self::all_but(0, reading, include_thinking, last_card)
    }

    /// What the cards show after a pass. None when it is what they showed before it, as far as
    /// can be told.
    pub(super) fn after_pass(reading: &TrackAReading, include_thinking: bool, pass: &Pass<'_>) -> Option<Self> {
        let tail = pass.buffer.segment_card_ids.last();
        let Some(next) = pass.unsent.first() else {
            // Every segment has its card, but the last one may not have taken its latest text.
            let last_card = match tail {
                Some(_) if pass.finished && !pass.complete => return None,
                Some(_) if pass.finished => LastCard::Done,
                Some(card) if pass.no_text && pass.buffer.shows_no_text(card) => LastCard::Empty,
                Some(_) => LastCard::Open,
                None => LastCard::Done,
            };
            // A prompt with nothing in answer yet is on its card, which is written anew from the
            // record.
            return Self::all_but(pass.unanswered as usize, reading, include_thinking, last_card);
        };
        // A card was refused, or more is new than one pass sends. The last card is done with,
        // unless it was refused its last touch too.
        if !tail.is_some_and(|card| pass.buffer.sealed_card_ids.contains(card)) {
            return None;
        }
        let turns = pass.unsent.iter().filter(|s| s.starts_with_user_prompt()).count();
        let last_card = if next.starts_with_user_prompt() { LastCard::Done } else { LastCard::Open };
        Self::all_but(turns, reading, include_thinking, last_card)
    }

    /// The cards show all but the `last` turns.
    pub(super) fn all_but(last: usize, reading: &TrackAReading, include_thinking: bool, last_card: LastCard) -> Option<Self> {
        let turns = reading.turns.as_ref()?;
        Some(Self::up_to(turns, turn_before(last, turns), reading.session_key.clone()?, include_thinking, last_card))
    }

    fn up_to(turns: &[TranscriptTurn], at: Option<usize>, session_key: String, include_thinking: bool, last_card: LastCard) -> Self {
        let lines = at.map(|at| turn_lines(turns, at, include_thinking)).unwrap_or_default();
        let hash = at.map(|_| hash(&lines)).unwrap_or_default();
        Self { session_key, turn_id: at.map(|at| turns[at].id.clone()), lines: lines.len(), hash, last_card }
    }

    /// What the cards of a topic saved by a version without this show, as far as the rest of
    /// what it saved tells.
    fn assumed(binding: &TopicBinding, turns: &[TranscriptTurn], session_key: String, include_thinking: bool, last_card: LastCard) -> Self {
        let users: Vec<usize> = (0..turns.len()).filter(|i| is_user(&turns[*i])).collect();
        // An empty card waits for a turn that is on none: the only one, or the prompt's own.
        let waited_for = last_card == LastCard::Empty
            && users.last().is_some_and(|last| {
                let prompt = render_virtual_screen(&turns[*last..=*last], false);
                users.len() == 1 || is_echoed_prompt_only(&prompt, binding.pending_turn_prompt.as_deref())
            });
        Self::up_to(turns, turn_before(waited_for as usize, turns), session_key, include_thinking, last_card)
    }
}

impl FeishuService {
    /// Takes up the stream of a topic an earlier server wrote, once the agent's record is found:
    /// the turns before the last one its cards show are history, the last card goes on, waits
    /// for its first text or is done with, and what the cards do not show yet is new. False
    /// while the record is not found.
    pub(super) fn restore_stream(
        &self,
        ps: &mut PaneState,
        binding: &TopicBinding,
        reading: Option<&TrackAReading>,
        include_thinking: bool,
        now: DateTime<Utc>,
    ) -> bool {
        if ps.buffer.is_none() && ps.restoring.is_none() && (!binding.last_signature.is_empty() || binding.shown.is_some()) {
            // Told once: what is saved of the topic from here on is this server's.
            ps.restoring = Some((now, binding.shown.as_ref().map_or_else(|| self.last_card(binding), |s| s.last_card)));
        }
        let Some((_, last_card)) = ps.restoring else { return true };
        let Some((reading, session_key)) = reading.and_then(|r| Some((r, r.session_key.clone()?))) else { return false };
        ps.restoring = None;
        let Some(turns) = reading.turns.as_ref() else { return true };
        let shown = binding.shown.clone().unwrap_or_else(|| {
            let session_key = binding.agent_session_key.clone().unwrap_or(session_key.clone());
            ShownRecord::assumed(binding, turns, session_key, include_thinking, last_card)
        });
        let mut buffer = TerminalStreamBuffer::new();
        ps.last_observed_turn_text = None;
        if shown.session_key != session_key {
            // Another conversation runs there now: it gets cards of its own.
            ps.transcript = None;
            ps.buffer = Some(buffer);
            return true;
        }
        // A turn no longer found by its id (the agent's other log, read since an upgrade, counts
        // differently) is the last one.
        let at = shown.turn_id.as_ref().and_then(|id| turns.iter().position(|t| t.id == *id).or_else(|| turns.iter().rposition(is_user)));
        let lines = at.map(|at| turn_lines(turns, at, include_thinking)).unwrap_or_default();
        if last_card == LastCard::Open {
            buffer.initialize_on_bind(&lines, None, false);
        } else {
            // Lines that are not the ones shown (written another way since) count as shown.
            let seen = lines.get(..shown.lines).filter(|seen| hash(seen) == shown.hash).unwrap_or(&lines);
            buffer.rebaseline_to_current_history(seen);
        }
        self.take_last_card(&mut buffer, binding, last_card);
        ps.buffer = Some(buffer);
        let history = turns[..at.unwrap_or(0)].iter().filter(|t| is_user(t)).map(|t| t.id.clone()).collect();
        let opening = at.filter(|at| !is_user(&turns[*at])).map(|at| turns[at].id.clone());
        // Nothing of the conversation is on a card. An opening turn there is by now is new, unless
        // an earlier version saved this: it did not say whether there was one.
        let blank = shown.turn_id.is_none() && (shown.hash.is_empty() || is_blank(turns));
        ps.transcript = Some(TranscriptFeed { session_key: Some(session_key), history, unwritten: false, blank, opening });
        true
    }

    /// The stream of such a topic while the record is not found: its last card, unless it is
    /// done with, keeps the text it has.
    pub(super) fn stream_without_record(&self, ps: &PaneState, binding: &TopicBinding) -> TerminalStreamBuffer {
        let mut buffer = TerminalStreamBuffer::new();
        self.take_last_card(&mut buffer, binding, ps.restoring.map_or(LastCard::Done, |(_, card)| card));
        buffer
    }

    /// How the last card of a topic saved without a `ShownRecord` stood.
    fn last_card(&self, binding: &TopicBinding) -> LastCard {
        let running = matches!(binding.activity_state, TopicActivityState::Working | TopicActivityState::Blocked)
            || binding.pending_completion_notify_open_id.is_some();
        let has_text = binding.last_mention_open_id.is_some() || self.exit_cache.read(&binding.block_id).is_some_and(|t| !trim_ws_nl(&t).is_empty());
        match binding.pending_turn_prompt {
            None if running => LastCard::Open,
            None if has_text => LastCard::Done,
            _ => LastCard::Empty,
        }
    }

    fn take_last_card(&self, buffer: &mut TerminalStreamBuffer, binding: &TopicBinding, last_card: LastCard) {
        let card = &binding.streaming_message_id;
        if last_card == LastCard::Done || card.is_empty() || *card == binding.root_message_id {
            return;
        }
        buffer.segment_card_ids = vec![card.clone()];
        let text = binding.recover_persisted_tail(self.exit_cache.read(&binding.block_id).as_deref());
        if let Some(text) = text.filter(|t| last_card == LastCard::Open && !t.terminal_text.is_empty()) {
            let sent = segment_payload_signature(&SegmentSignatureInput {
                terminal_text: &text.terminal_text,
                segment_index: text.segment_index,
                mention_open_id: text.mention_open_id.as_deref(),
                ..Default::default()
            });
            buffer.record_sent_payload(&sent, card, false);
        }
    }
}
