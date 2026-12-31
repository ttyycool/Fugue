//! The incremental record of one bound terminal's lines across syncs: which lines are already
//! history (the baseline), what the active turn added since (the delta), and which Feishu cards
//! show the turn's segments. A port of `FeishuTerminalStreamBuffer`
//! (Sources/FugueCodingAgents/FeishuDualTrackExtractor.swift), handling primary-screen scrollback,
//! alternate-screen scrolling and in-place TUI redraws as the app does.

use std::collections::{HashMap, HashSet};

use crate::bridge::segmenter::{
    count_top_level_user_prompts, is_horizontal_border_line, is_interactive_resume_picker_screen,
    segment_with_line_ranges, DEFAULT_MAX_SEGMENT_CHARACTERS,
};
use crate::bridge::topics::{compact_payload_hash, parse_segment_payload_signature, SHA256_PREFIX};
use fugue_conversations::text::{trim_hws, trim_ws_nl};

const MAX_ARCHIVED_LINES: usize = 16_000;

/// `FeishuTerminalStreamBuffer`.
#[derive(Debug, Clone, Default)]
pub struct TerminalStreamBuffer {
    archived_lines: Vec<String>,
    last_screen_lines: Vec<String>,
    baseline_lines: Vec<String>,
    pub segment_card_ids: Vec<String>,
    pub last_sent_payload_by_card_id: HashMap<String, String>,
    pub sealed_card_ids: HashSet<String>,
    compacted_segment_count: usize,
    has_observed_record_bullet: bool,
    last_delta_start_in_full: usize,
    did_replace_top_origin_without_scroll_shift: bool,
    did_reset_on_last_ingest: bool,
    baseline_revision: u64,
    failed_recovery_baseline_revision: Option<u64>,
    failed_recovery_archived_count: usize,
}

/// `archived + screen` seen as one list without copying either.
struct VirtualLines<'a> {
    archived: &'a [String],
    screen: &'a [String],
}

impl<'a> VirtualLines<'a> {
    fn len(&self) -> usize {
        self.archived.len() + self.screen.len()
    }
    fn get(&self, index: usize) -> &'a str {
        if index < self.archived.len() {
            &self.archived[index]
        } else {
            &self.screen[index - self.archived.len()]
        }
    }
    fn slice(&self, lower: usize, upper: usize) -> Vec<String> {
        (lower..upper).map(|i| self.get(i).to_string()).collect()
    }
    fn matches(&self, lhs: &[String], start: usize) -> bool {
        lhs.iter().enumerate().all(|(offset, line)| self.get(start + offset) == line)
    }
}

impl TerminalStreamBuffer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn baseline_lines(&self) -> &[String] {
        &self.baseline_lines
    }
    pub fn archived_lines(&self) -> &[String] {
        &self.archived_lines
    }
    pub fn last_screen_lines(&self) -> &[String] {
        &self.last_screen_lines
    }
    /// Whether `card_id` was last sent without any text (a card waiting for its first output).
    pub fn shows_no_text(&self, card_id: &str) -> bool {
        let sent = self.last_sent_payload_by_card_id.get(card_id).and_then(|s| parse_segment_payload_signature(s));
        sent.is_none_or(|p| trim_ws_nl(&p.terminal_text).is_empty())
    }
    /// Every line taken so far, history first.
    pub fn all_lines(&self) -> Vec<String> {
        [self.archived_lines.as_slice(), self.last_screen_lines.as_slice()].concat()
    }
    pub fn compacted_segment_count(&self) -> usize {
        self.compacted_segment_count
    }
    pub fn has_observed_record_bullet(&self) -> bool {
        self.has_observed_record_bullet
    }
    pub fn last_delta_start_in_full(&self) -> usize {
        self.last_delta_start_in_full
    }
    /// The last ingest saw a screen whose top lines changed without scrolling (a redraw).
    pub fn did_replace_top_origin_without_scroll_shift(&self) -> bool {
        self.did_replace_top_origin_without_scroll_shift
    }
    /// The last ingest saw the terminal cleared (`/clear`, a reset).
    pub fn did_reset_on_last_ingest(&self) -> bool {
        self.did_reset_on_last_ingest
    }

    /// Records the last payload sent for `card_id`. A sealed card keeps only its 71-byte hash;
    /// only the one active tail card keeps its raw payload.
    pub fn record_sent_payload(&mut self, raw_payload: &str, card_id: &str, is_sealed: bool) {
        if is_sealed {
            self.sealed_card_ids.insert(card_id.to_string());
            let value = if raw_payload.starts_with(SHA256_PREFIX) {
                raw_payload.to_string()
            } else {
                compact_payload_hash(raw_payload)
            };
            self.last_sent_payload_by_card_id.insert(card_id.to_string(), value);
        } else {
            let sealed = &self.sealed_card_ids;
            for (id, value) in self.last_sent_payload_by_card_id.iter_mut() {
                if id != card_id && sealed.contains(id) && !value.starts_with(SHA256_PREFIX) {
                    *value = compact_payload_hash(value);
                }
            }
            self.last_sent_payload_by_card_id.insert(card_id.to_string(), raw_payload.to_string());
        }
    }

    /// Puts `new_card_id` in the place of `old_card_id`, a card sent again as a new message.
    pub fn replace_card_id(&mut self, old_card_id: &str, new_card_id: &str) {
        let Some(index) = self.segment_card_ids.iter().position(|id| id == old_card_id) else { return };
        self.segment_card_ids[index] = new_card_id.to_string();
        if let Some(payload) = self.last_sent_payload_by_card_id.remove(old_card_id) {
            self.last_sent_payload_by_card_id.insert(new_card_id.to_string(), payload);
        }
        if self.sealed_card_ids.remove(old_card_id) {
            self.sealed_card_ids.insert(new_card_id.to_string());
        }
    }

    /// Seals `card_id`, keeping only the hash of what it last showed.
    pub fn seal_card(&mut self, card_id: &str) {
        self.sealed_card_ids.insert(card_id.to_string());
        if let Some(existing) = self.last_sent_payload_by_card_id.get_mut(card_id) {
            if !existing.starts_with(SHA256_PREFIX) {
                *existing = compact_payload_hash(existing);
            }
        }
    }

    /// Gives up on a card Feishu no longer lets us update: the last card is dropped so its
    /// segment goes out again as a new card; one with cards after it is sealed instead.
    pub fn abandon_card(&mut self, card_id: &str) {
        let Some(index) = self.segment_card_ids.iter().position(|id| id == card_id) else { return };
        if index != self.segment_card_ids.len() - 1 {
            self.seal_card(card_id);
            return;
        }
        self.segment_card_ids.pop();
        self.last_sent_payload_by_card_id.remove(card_id);
        self.sealed_card_ids.remove(card_id);
    }

    fn invalidate_baseline_tracking(&mut self) {
        self.baseline_revision = self.baseline_revision.wrapping_add(1);
        self.failed_recovery_baseline_revision = None;
    }

    /// Starts the buffer when a terminal is bound: history already on screen shows only its last
    /// segment, or nothing when `suppress_historical_replay` (a resumed session).
    pub fn initialize_on_bind(&mut self, clean_lines: &[String], initial_card_id: Option<&str>, suppress_historical_replay: bool) {
        self.archived_lines.clear();
        self.last_screen_lines = clean_lines.to_vec();
        self.sealed_card_ids.clear();
        self.compacted_segment_count = 0;
        self.has_observed_record_bullet = false;
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        let slices = segment_with_line_ranges(clean_lines, DEFAULT_MAX_SEGMENT_CHARACTERS, false);
        if suppress_historical_replay
            || is_interactive_resume_picker_screen(clean_lines)
            || count_top_level_user_prompts(clean_lines) >= 2
        {
            self.baseline_lines = clean_lines.to_vec();
            self.last_delta_start_in_full = clean_lines.len();
        } else if slices.len() > 1 {
            let start = slices.last().map(|s| s.start_line).unwrap_or(0).min(clean_lines.len());
            self.baseline_lines = clean_lines[..start].to_vec();
            self.last_delta_start_in_full = start;
        } else {
            self.baseline_lines.clear();
            self.last_delta_start_in_full = 0;
        }
        self.invalidate_baseline_tracking();
        self.segment_card_ids = initial_card_id.map(|id| vec![id.to_string()]).unwrap_or_default();
        self.last_sent_payload_by_card_id.clear();
    }

    /// Before a prompt from Feishu: what follows streams into fresh cards below the message.
    pub fn reset_for_new_turn(&mut self, current_clean_lines: &[String], fresh_card_id: Option<&str>) {
        self.archived_lines.clear();
        self.last_screen_lines = current_clean_lines.to_vec();
        self.baseline_lines = current_clean_lines.to_vec();
        self.segment_card_ids = fresh_card_id.map(|id| vec![id.to_string()]).unwrap_or_default();
        self.last_sent_payload_by_card_id.clear();
        self.sealed_card_ids.clear();
        self.compacted_segment_count = 0;
        self.has_observed_record_bullet = false;
        self.last_delta_start_in_full = current_clean_lines.len();
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        self.invalidate_baseline_tracking();
    }

    /// Everything visible becomes history (`/resume`, a session switch, a bulk dump).
    pub fn rebaseline_to_current_history(&mut self, clean_lines: &[String]) {
        self.archived_lines.clear();
        self.last_screen_lines = clean_lines.to_vec();
        self.baseline_lines = clean_lines.to_vec();
        self.segment_card_ids.clear();
        self.last_sent_payload_by_card_id.clear();
        self.sealed_card_ids.clear();
        self.compacted_segment_count = 0;
        self.has_observed_record_bullet = false;
        self.last_delta_start_in_full = clean_lines.len();
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        self.invalidate_baseline_tracking();
    }

    /// The first unsealed card (made before the transcript was found) moves to the transcript
    /// stream with nothing in the baseline.
    pub fn transition_initial_unsealed_card_to_track_a(&mut self) {
        if !self.sealed_card_ids.is_empty() || self.segment_card_ids.len() > 1 {
            return;
        }
        self.archived_lines.clear();
        self.last_screen_lines.clear();
        self.baseline_lines.clear();
        self.last_delta_start_in_full = 0;
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        self.invalidate_baseline_tracking();
    }

    /// Rebaselines to `prefix_lines` (earlier turns of a revived session), keeping the cards.
    pub fn rebaseline_prefix_preserving_cards(&mut self, prefix_lines: &[String]) {
        self.archived_lines.clear();
        self.last_screen_lines = prefix_lines.to_vec();
        self.baseline_lines = prefix_lines.to_vec();
        self.last_delta_start_in_full = prefix_lines.len();
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        self.invalidate_baseline_tracking();
    }

    fn advance_baseline(&mut self, next_offset: usize, echo_stripped_count: usize, delta_lines: &[String]) -> bool {
        if delta_lines[..next_offset].iter().any(|l| l.starts_with('⏺') || l.starts_with('●')) {
            self.has_observed_record_bullet = true;
        }
        let full_cut = self.last_delta_start_in_full + echo_stripped_count + next_offset;
        let full = VirtualLines { archived: &self.archived_lines, screen: &self.last_screen_lines };
        if full_cut > full.len() {
            return false;
        }
        self.baseline_lines = full.slice(0, full_cut);
        let common = longest_common_prefix(&self.baseline_lines, &self.archived_lines);
        if common > 0 {
            self.baseline_lines.drain(..common);
            self.archived_lines.drain(..common);
        }
        self.invalidate_baseline_tracking();
        true
    }

    fn drop_leading_cards(&mut self, count: usize) {
        for id in self.segment_card_ids.drain(..count).collect::<Vec<_>>() {
            self.last_sent_payload_by_card_id.remove(&id);
            self.sealed_card_ids.remove(&id);
        }
        self.compacted_segment_count += count;
    }

    /// Folds a sealed prefix of cards and their lines into history, so a long session keeps a
    /// bounded number of active cards.
    pub fn compact_sealed_prefix(
        &mut self,
        sealed_count: usize,
        next_group_start_offset_in_delta: usize,
        echo_stripped_count: usize,
        delta_lines: &[String],
    ) {
        if sealed_count == 0
            || sealed_count >= self.segment_card_ids.len()
            || next_group_start_offset_in_delta == 0
            || next_group_start_offset_in_delta > delta_lines.len()
        {
            return;
        }
        if !self.advance_baseline(next_group_start_offset_in_delta, echo_stripped_count, delta_lines) {
            return;
        }
        self.drop_leading_cards(sealed_count);
    }

    /// Retires leading sealed cards when the turn's segments contracted inside them (transcript
    /// trimming, scrollback eviction, a display toggle); with an offset the baseline moves to it.
    pub fn retire_leading_sealed_cards(
        &mut self,
        sealed_count: usize,
        next_group_start_offset_in_delta: Option<usize>,
        echo_stripped_count: usize,
        delta_lines: &[String],
    ) {
        if sealed_count == 0
            || sealed_count > self.segment_card_ids.len()
            || !self.segment_card_ids[..sealed_count].iter().all(|id| self.sealed_card_ids.contains(id))
        {
            return;
        }
        if let Some(offset) = next_group_start_offset_in_delta {
            if offset > 0 && offset <= delta_lines.len() {
                self.advance_baseline(offset, echo_stripped_count, delta_lines);
            }
        }
        self.drop_leading_cards(sealed_count);
    }

    /// Takes the latest cleaned capture; returns the active turn's new lines.
    pub fn ingest(&mut self, clean_lines: &[String]) -> Vec<String> {
        self.did_replace_top_origin_without_scroll_shift = false;
        self.did_reset_on_last_ingest = false;
        let screen_unchanged = self.last_screen_lines == clean_lines;
        if !screen_unchanged {
            self.failed_recovery_baseline_revision = None;
        }

        if self.last_screen_lines.is_empty() {
            self.last_screen_lines = clean_lines.to_vec();
        } else if clean_lines.is_empty() {
            // A blank redraw: history stays.
            self.last_screen_lines.clear();
        } else if screen_unchanged {
        } else if !shares_top_origin(&self.last_screen_lines, clean_lines) {
            match detect_scroll_up_shift(&self.last_screen_lines, clean_lines) {
                Some(shift) if shift > 0 => {
                    let scrolled: Vec<String> = self.last_screen_lines[..shift].to_vec();
                    self.archived_lines.extend(scrolled);
                    let common = longest_common_prefix(&self.baseline_lines, &self.archived_lines);
                    if common > 0 {
                        self.baseline_lines.drain(..common);
                        self.archived_lines.drain(..common);
                        self.invalidate_baseline_tracking();
                    }
                    if self.archived_lines.len() > MAX_ARCHIVED_LINES {
                        let overflow = self.archived_lines.len() - MAX_ARCHIVED_LINES;
                        self.archived_lines.drain(..overflow);
                        if self.baseline_lines.len() >= overflow {
                            self.baseline_lines.drain(..overflow);
                        } else {
                            self.baseline_lines.clear();
                        }
                        self.invalidate_baseline_tracking();
                    }
                }
                _ => {
                    self.did_replace_top_origin_without_scroll_shift = true;
                    if clean_lines.len() * 2 < self.last_screen_lines.len() {
                        // The terminal was cleared (`/clear`, Reset Terminal).
                        self.did_reset_on_last_ingest = true;
                        self.archived_lines.clear();
                        self.baseline_lines.clear();
                        self.sealed_card_ids.clear();
                        self.compacted_segment_count = 0;
                        self.has_observed_record_bullet = false;
                        self.invalidate_baseline_tracking();
                        if self.segment_card_ids.len() > 1 {
                            self.segment_card_ids.clear();
                            self.last_sent_payload_by_card_id.clear();
                        }
                    }
                }
            }
            self.last_screen_lines = clean_lines.to_vec();
        } else {
            self.last_screen_lines = clean_lines.to_vec();
        }

        let full_len = self.archived_lines.len() + self.last_screen_lines.len();
        let lcp = {
            let full = VirtualLines { archived: &self.archived_lines, screen: &self.last_screen_lines };
            let limit = self.baseline_lines.len().min(full.len());
            (0..limit).take_while(|&i| self.baseline_lines[i] == full.get(i)).count()
        };
        let mut start = lcp;
        if lcp < self.baseline_lines.len() {
            let skip_known_failed = screen_unchanged
                && self.failed_recovery_baseline_revision == Some(self.baseline_revision)
                && self.failed_recovery_archived_count == self.archived_lines.len();
            if !skip_known_failed {
                let recovered = {
                    let full = VirtualLines { archived: &self.archived_lines, screen: &self.last_screen_lines };
                    find_recovered_baseline_end(&self.baseline_lines, &full, lcp)
                };
                match recovered {
                    Some(end) => {
                        let full = VirtualLines { archived: &self.archived_lines, screen: &self.last_screen_lines };
                        self.baseline_lines = full.slice(0, end);
                        self.invalidate_baseline_tracking();
                        start = end;
                    }
                    None => {
                        self.failed_recovery_baseline_revision = Some(self.baseline_revision);
                        self.failed_recovery_archived_count = self.archived_lines.len();
                    }
                }
            }
        }
        if start >= full_len {
            self.last_delta_start_in_full = full_len;
            return Vec::new();
        }
        let full = VirtualLines { archived: &self.archived_lines, screen: &self.last_screen_lines };
        while start < full_len && trim_hws(full.get(start)).is_empty() {
            start += 1;
        }
        self.last_delta_start_in_full = start;
        if start >= full_len {
            return Vec::new();
        }
        full.slice(start, full_len)
    }
}

pub fn longest_common_prefix(lhs: &[String], rhs: &[String]) -> usize {
    lhs.iter().zip(rhs).take_while(|(a, b)| a == b).count()
}

fn shares_top_origin(previous: &[String], current: &[String]) -> bool {
    let anchor = 3.min(previous.len().min(current.len()));
    (0..anchor).all(|i| previous[i] == current[i])
}

fn detect_scroll_up_shift(previous: &[String], current: &[String]) -> Option<usize> {
    // The bottom rows of `previous` change in place (spinners, prompts): ignore them.
    let stable = if previous.len() > 6 { previous.len() - 3 } else { previous.len() };
    let max_anchor = 3.min(stable.min(current.len()));
    if max_anchor < 2 {
        return None;
    }
    for anchor in (2..=max_anchor).rev() {
        if stable <= anchor {
            continue;
        }
        for shift in 1..=(stable - anchor) {
            if (0..anchor).all(|o| previous[shift + o] == current[o]) {
                return Some(shift);
            }
        }
    }
    None
}

/// Where the baseline ends inside `full` when the plain common prefix stops early (top lines
/// scrolled away, an earlier line redrawn): a strong anchor of the baseline's last lines found
/// again at or after `min_full_start`. Keeps earlier turns from replaying into the active card.
fn find_recovered_baseline_end(baseline: &[String], full: &VirtualLines<'_>, min_full_start: usize) -> Option<usize> {
    let mut trimmed_end = baseline.len();
    while trimmed_end > 0 && trim_hws(&baseline[trimmed_end - 1]).is_empty() {
        trimmed_end -= 1;
    }
    if trimmed_end == 0 || min_full_start >= full.len() {
        return None;
    }
    let max_tail_trim = if trimmed_end > 2 { 3.min(trimmed_end - 2) } else { 0 };

    let mut positions: HashMap<&str, Vec<usize>> = HashMap::new();
    for tail_trim in 0..=max_tail_trim {
        positions.entry(baseline[trimmed_end - tail_trim - 1].as_str()).or_default();
    }
    for k in min_full_start..full.len() {
        if let Some(list) = positions.get_mut(full.get(k)) {
            list.push(k);
        }
    }

    let window_start = trimmed_end.saturating_sub(max_tail_trim + 24);
    let window_len = trimmed_end - window_start;
    let mut substantive = vec![false; window_len];
    let mut substantive_len = vec![0usize; window_len];
    for offset in 0..window_len {
        let trimmed = trim_hws(&baseline[window_start + offset]);
        if !trimmed.is_empty() && !is_horizontal_border_line(trimmed) {
            substantive[offset] = true;
            substantive_len[offset] = trimmed.chars().count();
        }
    }

    for tail_trim in 0..=max_tail_trim {
        let anchor_end = trimmed_end - tail_trim;
        let max_anchor = 24.min(anchor_end);
        let min_anchor = if tail_trim == 0 && trimmed_end == 1 { 1 } else { 2 };
        if max_anchor < min_anchor {
            continue;
        }
        let Some(end_positions) = positions.get(baseline[anchor_end - 1].as_str()).filter(|p| !p.is_empty()) else {
            continue;
        };
        let mut sub_count = 0usize;
        let mut sub_chars = 0usize;
        for idx in (anchor_end - max_anchor)..anchor_end {
            let offset = idx - window_start;
            if substantive[offset] {
                sub_count += 1;
                sub_chars += substantive_len[offset];
            }
        }
        for anchor_len in (min_anchor..=max_anchor).rev() {
            let slice_start = anchor_end - anchor_len;
            if anchor_len < max_anchor {
                let dropped = (slice_start - 1) - window_start;
                if substantive[dropped] {
                    sub_count -= 1;
                    sub_chars -= substantive_len[dropped];
                }
            }
            let strong = (min_anchor == 1 && sub_count == 1 && sub_chars >= 24) || (sub_count >= 2 && sub_chars >= 20);
            if !strong || full.len() < anchor_len {
                continue;
            }
            let prefix = &baseline[slice_start..anchor_end - 1];
            for &k in end_positions {
                let Some(j) = (k + 1).checked_sub(anchor_len) else { continue };
                if j < min_full_start {
                    continue;
                }
                if prefix.is_empty() || full.matches(prefix, j) {
                    let mut end = j + anchor_len;
                    let mut b = anchor_end;
                    while b < baseline.len() && end < full.len() && baseline[b] == full.get(end) {
                        b += 1;
                        end += 1;
                    }
                    return Some(end);
                }
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn lines(text: &[&str]) -> Vec<String> {
        text.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn new_output_after_the_baseline_is_the_delta() {
        let mut buf = TerminalStreamBuffer::new();
        let first = lines(&["> hi", "", "  hello"]);
        buf.initialize_on_bind(&first, None, true);
        assert!(buf.ingest(&first).is_empty(), "history on bind is not replayed when suppressed");
        let next = lines(&["> hi", "", "  hello", "", "> again", "", "  more"]);
        assert_eq!(buf.ingest(&next), lines(&["> again", "", "  more"]));
    }

    #[test]
    fn a_scrolled_screen_keeps_history_and_the_delta_continues() {
        let mut buf = TerminalStreamBuffer::new();
        let screen: Vec<String> = (0..10).map(|i| format!("line {i}")).collect();
        buf.initialize_on_bind(&screen, None, true);
        buf.ingest(&screen);
        let scrolled: Vec<String> = (2..12).map(|i| format!("line {i}")).collect();
        assert_eq!(buf.ingest(&scrolled), lines(&["line 10", "line 11"]));
        assert_eq!(buf.archived_lines().len() + buf.baseline_lines().len() >= 2, true);
    }

    #[test]
    fn a_cleared_screen_resets_the_buffer() {
        let mut buf = TerminalStreamBuffer::new();
        let screen: Vec<String> = (0..10).map(|i| format!("row {i}")).collect();
        buf.initialize_on_bind(&screen, Some("om_card"), true);
        buf.segment_card_ids.push("om_card2".into());
        buf.ingest(&screen);
        let cleared = lines(&["fresh"]);
        let delta = buf.ingest(&cleared);
        assert!(buf.did_reset_on_last_ingest());
        assert!(buf.segment_card_ids.is_empty(), "several cards are dropped on a reset");
        assert_eq!(delta, lines(&["fresh"]));
    }

    #[test]
    fn sealed_cards_keep_only_a_hash_and_the_tail_keeps_its_payload() {
        let mut buf = TerminalStreamBuffer::new();
        buf.segment_card_ids = vec!["a".into(), "b".into()];
        buf.record_sent_payload("first", "a", false);
        buf.seal_card("a");
        buf.record_sent_payload("second", "b", false);
        assert!(buf.last_sent_payload_by_card_id["a"].starts_with(SHA256_PREFIX));
        assert_eq!(buf.last_sent_payload_by_card_id["b"], "second");
        buf.replace_card_id("b", "c");
        assert_eq!(buf.segment_card_ids, vec!["a".to_string(), "c".to_string()]);
        assert_eq!(buf.last_sent_payload_by_card_id["c"], "second");
    }

    #[test]
    fn an_abandoned_tail_card_is_dropped_and_an_earlier_one_sealed() {
        let mut buf = TerminalStreamBuffer::new();
        buf.segment_card_ids = vec!["a".into(), "b".into()];
        buf.record_sent_payload("one", "a", false);
        buf.abandon_card("a");
        assert!(buf.sealed_card_ids.contains("a"));
        buf.abandon_card("b");
        assert_eq!(buf.segment_card_ids, vec!["a".to_string()]);
    }

    #[test]
    fn compacting_a_sealed_prefix_moves_the_baseline_and_counts_the_cards() {
        let mut buf = TerminalStreamBuffer::new();
        let screen = lines(&["> one", "  reply one", "", "> two", "  reply two"]);
        buf.initialize_on_bind(&[], None, false);
        let delta = buf.ingest(&screen);
        assert_eq!(delta.len(), 5);
        buf.segment_card_ids = vec!["a".into(), "b".into()];
        buf.record_sent_payload("x", "a", true);
        buf.compact_sealed_prefix(1, 3, 0, &delta);
        assert_eq!(buf.compacted_segment_count(), 1);
        assert_eq!(buf.segment_card_ids, vec!["b".to_string()]);
        assert_eq!(buf.ingest(&screen), lines(&["> two", "  reply two"]));
    }

    #[test]
    fn a_redrawn_top_line_recovers_the_baseline_by_its_anchor() {
        let mut buf = TerminalStreamBuffer::new();
        let history = lines(&[
            "header v1",
            "> first question about the project layout",
            "  the answer explains the directory structure in detail",
            "  and continues with a second substantive line",
        ]);
        buf.initialize_on_bind(&history, None, true);
        buf.ingest(&history);
        let mut redrawn = history.clone();
        redrawn[0] = "header v2".into();
        redrawn.push("> second".into());
        let delta = buf.ingest(&redrawn);
        assert_eq!(delta, lines(&["> second"]), "earlier lines are not replayed");
    }
}
