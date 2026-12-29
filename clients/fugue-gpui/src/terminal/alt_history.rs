//! In-memory history for TUIs where Alacritty has no scrollback. The stream
//! owns the frames, while each mirror keeps its own query and selected result.
use super::*;
use icu_normalizer::ComposingNormalizer;
use std::collections::{HashSet, VecDeque};
use std::time::{Duration, Instant};
use unicode_segmentation::UnicodeSegmentation;

type Lines = Arc<VecDeque<Arc<str>>>;

#[derive(Default)]
pub(super) struct Recorder {
    lines: Lines,
    previous: Vec<String>,
    recent: VecDeque<Arc<str>>,
    keys: HashSet<Arc<str>>,
    due: Option<Instant>,
}

fn viewport(
    grid: &alacritty_terminal::grid::Grid<alacritty_terminal::term::cell::Cell>,
) -> Vec<String> {
    let mut lines = Vec::new();
    for r in 0..grid.screen_lines() {
        let mut line = String::new();
        for col in 0..grid.columns() {
            let c = &grid[Line(r as i32)][Column(col)];
            if c.flags
                .intersects(CellFlags::WIDE_CHAR_SPACER | CellFlags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            line.push(c.c);
            if let Some(extra) = c.zerowidth() {
                line.extend(extra);
            }
        }
        line.truncate(line.trim_end_matches([' ', '\t']).len());
        lines.push(line);
    }
    while lines.last().is_some_and(String::is_empty) {
        lines.pop();
    }
    lines
}

fn noise(line: &str) -> bool {
    !line.chars().any(|c| {
        !c.is_whitespace()
            && !matches!(c, '-'|'_'|'='|'\u{2500}'..='\u{259f}'|'\u{2800}'..='\u{28ff}')
    })
}

impl Recorder {
    pub(super) fn output(&mut self, alternate: bool) {
        if alternate {
            self.due
                .get_or_insert_with(|| Instant::now() + Duration::from_millis(300));
        } else {
            self.due = None;
            if !self.previous.is_empty() {
                for line in std::mem::take(&mut self.previous) {
                    self.append(&line);
                }
            }
        }
    }

    fn append(&mut self, line: &str) {
        let key = line.trim();
        if noise(key) || self.keys.contains(key) {
            return;
        }
        let key: Arc<str> = key.into();
        self.keys.insert(key.clone());
        self.recent.push_back(key);
        if self.recent.len() > 160 {
            self.keys.remove(&self.recent.pop_front().unwrap());
        }
        let lines = Arc::make_mut(&mut self.lines);
        if lines.len() == 8000 {
            lines.pop_front();
        }
        lines.push_back(line.into());
    }

    fn record(&mut self, current: Vec<String>) {
        if current.is_empty() || self.previous == current {
            return;
        }
        let old = std::mem::take(&mut self.previous);
        let n = old.len().min(current.len());
        let top = (0..n.min(6)).take_while(|&i| old[i] == current[i]).count();
        let bottom = (0..(n - top).min(8))
            .take_while(|&i| old[old.len() - 1 - i] == current[current.len() - 1 - i])
            .count();
        let from = &old[top..old.len() - bottom];
        let to = &current[top..current.len() - bottom];
        let overlap = (1..=from.len().min(to.len()))
            .rev()
            .find(|&k| from[from.len() - k..] == to[..k])
            .unwrap_or(0);
        if overlap != 0 {
            for line in &from[..from.len() - overlap] {
                self.append(line);
            }
        } else if !from.is_empty() {
            let visible: HashSet<_> = to.iter().collect();
            for line in from.iter().filter(|line| !visible.contains(line)) {
                self.append(line);
            }
        }
        self.previous = current;
    }

    pub(super) fn snapshot(&self) -> Lines {
        self.lines.clone()
    }
}

impl TermInner {
    // The tail is newer than the restored screen and may immediately erase
    // it. Capture the snapshot first, keeping both halves in one revision
    // and using the same parser for any split escapes or UTF-8 sequences.
    pub(super) fn finish_snapshot(&mut self, tail: &[u8]) {
        self.replace_screen();
        self.output_applied();
        self.capture_history();
        if !tail.is_empty() {
            self.processor.advance(&mut self.term, tail);
            self.output_applied();
        }
    }

    // PTY writes only arm the sample. The revision tick or an explicit
    // Find command takes the snapshot, whichever happens first.
    pub(super) fn sample_history(&mut self, now: Instant) -> bool {
        if !self.alt_history.due.is_some_and(|at| at <= now) {
            return false;
        }
        self.capture_history()
    }

    fn capture_history(&mut self) -> bool {
        self.alt_history.due = None;
        if !self.term.mode().contains(TermMode::ALT_SCREEN) {
            return false;
        }
        self.alt_history.record(viewport(self.term.grid()));
        true
    }
}

#[derive(Clone, Debug)]
pub(crate) struct Hit {
    pub text: Arc<str>,
    pub before: Option<Arc<str>>,
    pub after: Option<Arc<str>>,
    pub snippet: String,
    pub highlights: Vec<std::ops::Range<usize>>,
}
impl Hit {
    pub(crate) fn copy(&self, selected: bool) -> String {
        if !selected {
            return self.text.to_string();
        }
        [
            self.before.as_deref(),
            Some(self.text.as_ref()),
            self.after.as_deref(),
        ]
        .into_iter()
        .flatten()
        .map(str::trim)
        .collect::<Vec<_>>()
        .join("\n")
    }
    fn new(
        lines: &VecDeque<Arc<str>>,
        i: usize,
        display: &str,
        pattern: &regex::Regex,
        first: usize,
    ) -> Self {
        // Swift String indexes extended grapheme clusters. Keep joined
        // emoji and combining marks intact at both edges of the snippet.
        let mut start = 0;
        if display.graphemes(true).nth(160).is_some() {
            start = display
                .grapheme_indices(true)
                .take_while(|(offset, _)| *offset < first)
                .count()
                .saturating_sub(36);
        }
        let mut visible = display.graphemes(true).skip(start);
        let mut snippet: String = visible.by_ref().take(160).collect();
        if start != 0 {
            snippet.insert(0, '…');
        }
        if visible.next().is_some() {
            snippet.push('…');
        }
        let highlights = pattern.find_iter(&snippet).map(|m| m.range()).collect();
        // Only inspect the nearest three source lines in each direction.
        // A long gap must not pull a different turn into the copied text.
        let context = |line: &Arc<str>| {
            let trimmed = line.trim();
            (!noise(trimmed)).then(|| {
                if line.len() == trimmed.len() {
                    line.clone()
                } else {
                    Arc::from(trimmed)
                }
            })
        };
        Self {
            text: lines[i].trim().into(),
            before: lines.range(..i).rev().take(3).find_map(context),
            after: lines.range(i + 1..).take(3).find_map(context),
            snippet,
            highlights,
        }
    }
}

#[derive(Clone, Default)]
pub(crate) struct Results {
    pub hits: Arc<Vec<Hit>>,
    pub total: usize,
    pub agent: Option<String>,
    pub alternate: bool,
    pub selected: Option<usize>,
}
impl Results {
    pub(super) fn search(
        captured: Option<&Lines>,
        transcript: Option<&transcript::Transcript>,
        grid: &alacritty_terminal::grid::Grid<alacritty_terminal::term::cell::Cell>,
        query: &str,
    ) -> Self {
        let needle = query.trim_matches(['\n', '\u{b}', '\u{c}', '\r', '\u{85}', '\u{2028}', '\u{2029}']);
        if needle.is_empty()
            || (captured.is_none_or(|lines| lines.is_empty()) && transcript.is_none())
        {
            return Self::default();
        }
        let nfc = ComposingNormalizer::new_nfc();
        let Ok(pattern) = regex::RegexBuilder::new(&regex::escape(&nfc.normalize(needle)))
            .case_insensitive(true)
            .build()
        else {
            return Self::default();
        };
        let live = viewport(grid);
        let mut seen: HashSet<_> = live.iter().map(|s| nfc.normalize(s.trim())).collect();
        let mut hits = Vec::new();
        let mut total = 0;
        let mut agent = None;
        // Use one deduplication set for both sources, but keep context within
        // the original source. The first matching source names the badge.
        for (lines, name) in transcript
            .map(|log| (&log.lines, Some(&log.agent)))
            .into_iter()
            .chain(captured.map(|lines| (lines.as_ref(), None)))
        {
            for (i, line) in lines.iter().enumerate().rev() {
                // AltScreenHistorySearcher matches the source before trimming
                // indentation for display, copy and viewport deduplication.
                let raw = nfc.normalize(line);
                let Some(m) = pattern.find(&raw) else {
                    continue;
                };
                let text = raw.trim();
                if text.is_empty() || !seen.insert(std::borrow::Cow::Owned(text.to_owned())) {
                    continue;
                }
                if total == 0 {
                    agent = name.cloned();
                }
                total += 1;
                if hits.len() < 200 {
                    let first = m.start().saturating_sub(raw.len() - raw.trim_start().len());
                    hits.push(Hit::new(lines, i, text, &pattern, first));
                }
            }
        }
        Self {
            agent,
            alternate: captured.is_some(),
            hits: Arc::new(hits),
            total,
            selected: None,
        }
    }
}

impl TerminalPane {
    pub(crate) fn capture_find_history(&self) {
        let mut inner = self.inner.lock().unwrap();
        if inner.capture_history() {
            self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub(crate) fn browse_alt_history(&self) {
        if !self.accepts_input() {
            return;
        }
        let bytes = {
            let inner = self.inner.lock().unwrap();
            let mode = *inner.term.mode();
            if !mode.contains(TermMode::ALT_SCREEN) {
                return;
            }
            if mode.intersects(TermMode::MOUSE_MODE) {
                let cell = (
                    (inner.cols as usize / 2).saturating_sub(1),
                    (inner.rows as usize / 2).saturating_sub(1),
                );
                // TerminalPane.scrollAltScreen always uses eight SGR wheel
                // reports here, even for a TUI using legacy mouse tracking.
                history::mouse_bytes(TermMode::SGR_MOUSE, 64, cell, false).repeat(8)
            } else {
                b"\x1b[5~".to_vec()
            }
        };
        // Like TerminalPane.send, record activity on a successful write.
        // Browsing history must not clear the selection or reset the viewport.
        self.claim_server_grid();
        if self.send_bytes(&bytes) {
            self.note_user_input();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn frame(p: &TerminalPane, text: &str) {
        p.fixture_output(text.as_bytes());
        p.refresh_revision(Instant::now() + Duration::from_secs(1));
    }
    #[test]
    fn record_overlap_drop_chrome_and_retain_bounded_history() {
        let mut r = Recorder::default();
        for s in [
            "Agent\none\ntwo\nthree\nprompt",
            "Agent\ntwo\nthree\nfour\nprompt",
            "Agent\n─┌─┐\n⠇⠈\n===\n  one  \nprompt",
            "Agent\nend\nprompt",
        ] {
            r.record(s.lines().map(String::from).collect());
        }
        assert_eq!(
            r.lines.iter().map(|s| s.as_ref()).collect::<Vec<_>>(),
            ["one", "two", "three", "four"]
        );
        for i in 0..8001 {
            r.append(&format!("line {i}"));
        }
        assert_eq!(r.lines.len(), 8000);
        assert_eq!(r.keys.len(), 160);
        assert_eq!(&*r.lines[0], "line 1");
    }

    #[test]
    fn snapshot_invalidates_old_search_coordinates_even_on_the_same_stream() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"first match");
        for _ in 0..50 {
            pane.fixture_output(b"\r\nmore output");
        }
        let old = pane.search("first match");
        let mirror = pane.mirror();
        assert_eq!(old.screen, mirror.search_screen());
        pane.inner.lock().unwrap().finish_snapshot(b"");
        assert_ne!(old.screen, mirror.search_screen());
        pane.reveal(&old);
        assert_eq!(pane.history().offset, 0);
        pane.reveal(&pane.search("first match"));
        assert!(pane.history().offset > 0);
        assert_eq!(mirror.history().offset, 0);
    }

    #[test]
    fn reconnect_records_the_restored_screen_before_the_buffered_tail_clears_it() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1049h\x1b[Hsnapshot only");
        {
            let mut inner = pane.inner.lock().unwrap();
            inner.finish_snapshot(b"\x1b[H\x1b[2Jlive output");
            assert!(inner.alt_history.due.is_some());
        }
        pane.capture_find_history();
        let result = pane.search("snapshot only");
        assert_eq!(result.total(), 0);
        assert_eq!(result.history.total, 1);
        assert_eq!(pane.search("live output").total(), 1);
    }

    #[test]
    fn find_captures_a_short_lived_frame_before_the_next_tick() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?1049h\x1b[Hshort lived");
        let before = pane.dirty_rev.load(Ordering::Relaxed);
        pane.capture_find_history();
        assert!(pane.inner.lock().unwrap().alt_history.due.is_none());
        assert!(pane.dirty_rev.load(Ordering::Relaxed) > before);
        pane.fixture_output(b"\x1b[H\x1b[2Jnew frame");
        pane.capture_find_history();
        let s = pane.search("short lived");
        assert_eq!(s.total(), 0);
        assert_eq!(s.history.total, 1);
        assert_eq!(s.history.selected, Some(0));
    }

    #[test]
    fn leaving_clicked_history_uses_the_live_match_where_it_was_opened() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        frame(&pane, "\x1b[?1049h\x1b[HBuild A\r\nBuild B");
        frame(&pane, "\x1b[H\x1b[2JBuild C\r\nBuild D\r\nBuild E");
        let mut search = pane.search("build");
        assert_eq!((search.total(), search.history.total), (3, 2));
        for anchor in 0..3 {
            search.selected = anchor;
            search.history.selected = Some(1);
            search.step(-1);
            assert_eq!(
                (search.selected, search.history.selected),
                (anchor, Some(0))
            );
            search.step(-1);
            assert_eq!((search.selected, search.history.selected), (anchor, None));
            search.history.selected = Some(1);
            search.step(1);
            assert_eq!(
                (search.selected, search.history.selected),
                ((anchor + 1) % 3, None)
            );
        }
    }

    #[test]
    fn history_excludes_live_rows_and_wraps_across_both_sources() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        frame(
            &pane,
            "\x1b[?1049h\x1b[Hheader\r\nBuild A\r\n检查\r\nBuild B\r\nready\r\nBuild C",
        );
        frame(&pane, "\x1b[H\x1b[2JBuild C\r\nBuild D");
        let mut s = pane.search("build");
        assert_eq!((s.total(), s.history.total), (2, 2));
        assert_eq!(s.history.hits[0].copy(true), "检查\nBuild B\nready");
        assert_eq!(s.history.hits[0].copy(false), "Build B");
        assert_eq!(s.history.hits[0].highlights, [0..5]);
        for (delta, live, hist) in [
            (1, 1, None),
            (1, 1, Some(0)),
            (1, 1, Some(1)),
            (1, 0, None),
            (-1, 0, Some(1)),
            (-1, 0, Some(0)),
            (-1, 0, None),
        ] {
            s.step(delta);
            assert_eq!((s.selected, s.history.selected), (live, hist));
        }
        let mut old = pane.search("检查");
        assert_eq!(old.history.selected, Some(0));
        old.step(-1);
        assert_eq!(old.history.selected, Some(0));
        frame(&pane, "\x1b[?1049l");
        assert!(!pane.search("检查").has_results());
        frame(&pane, "\x1b[?1049h\x1b[2J\x1b[Hnew");
        assert!(pane.search("Build D").has_results());
        pane.reset_terminal();
        frame(&pane, "\x1b[?1049h\x1b[Hclean");
        assert!(!pane.search("Build D").has_results());
    }

    #[test]
    fn history_keeps_the_requested_row_and_clamps_it_as_output_changes() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let search = |lines: &[&str]| {
            let log = transcript::Transcript {
                agent: "Codex".into(),
                lines: lines.iter().map(|s| Arc::from(*s)).collect(),
            };
            pane.search_with_transcript("result", Some(&log))
        };
        let mut old = search(&["result A", "result B"]);
        old.step(1);
        assert_eq!(old.history.selected, Some(1));
        let mut next = search(&["result A", "result B", "result C"]);
        next.preserve_selection(&old);
        assert_eq!(next.history.selected, Some(1));
        assert_eq!(next.history.hits[1].text.as_ref(), "result B");
        let mut one = search(&["result C"]);
        one.preserve_selection(&next);
        assert_eq!(one.history.selected, Some(0));
        let mut empty = search(&[]);
        empty.preserve_selection(&one);
        assert_eq!(empty.history.selected, None);
    }

    #[test]
    fn history_matches_indentation_before_trimming_the_display_line() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let log = transcript::Transcript {
            agent: "Codex".into(),
            lines: ["   item one", "item two", "   ", "  ITEM three  "].map(Arc::from).into(),
        };
        let hits = pane.search_with_transcript("\u{2028}  item\r\n", Some(&log)).history;
        assert_eq!(hits.total, 2);
        assert_eq!(hits.hits[0].copy(false), "ITEM three");
        assert_eq!(hits.hits[1].snippet, "item one");
        assert!(hits.hits[1].highlights.is_empty());
        assert_eq!(pane.search_with_transcript("  ", Some(&log)).history.total, 2);
        assert!(!pane.search_with_transcript("\u{2029}", Some(&log)).has_results());
    }

    #[test]
    fn nearby_context_skips_chrome_and_stops_at_three_lines() {
        let lines = [
            "Previous topic",
            "──",
            " ⠸ ",
            "    ",
            "  matched  ",
            "===",
            "_",
            "  answer  ",
            "More",
        ]
        .map(Arc::<str>::from)
        .into_iter()
        .collect();
        let pattern = regex::Regex::new("matched").unwrap();
        let hit = Hit::new(&lines, 4, "matched", &pattern, 0);
        assert_eq!(hit.copy(true), "matched\nanswer");
        assert_eq!(hit.copy(false), "matched");
        assert_eq!(hit.after.as_deref(), Some("answer"));
        assert!(hit.before.is_none());
    }

    #[test]
    fn composed_lookup_deduplicates_sources_and_preserves_original_clipboard_text() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        frame(&pane, "\x1b[?1049h\x1b[Hlive Café");
        let mut captured = Recorder::default();
        captured.append("live Cafe\u{301}");
        captured.append("old Café");
        let transcript = transcript::Transcript {
            agent: "Codex".into(),
            lines: VecDeque::from([Arc::from("old Cafe\u{301}")]),
        };
        let guard = pane.inner.lock().unwrap();
        let hits = Results::search(
            Some(&captured.lines),
            Some(&transcript),
            guard.term.grid(),
            "CAFÉ",
        );
        assert_eq!(hits.total, 1);
        assert_eq!(hits.agent.as_deref(), Some("Codex"));
        assert_eq!(hits.hits[0].copy(true), "old Cafe\u{301}");
        let hit = &hits.hits[0];
        assert_eq!(&hit.snippet[hit.highlights[0].clone()], "Café");
    }

    #[test]
    fn snippet_never_splits_joined_emoji_or_combining_characters() {
        let raw = format!("{}needle{}", "🧑‍💻".repeat(80), "x\u{301}".repeat(150));
        let lines = VecDeque::from([Arc::from(raw.as_str())]);
        let pattern = regex::Regex::new("needle").unwrap();
        let hit = Hit::new(&lines, 0, &raw, &pattern, raw.find("needle").unwrap());
        assert_eq!(hit.snippet.graphemes(true).count(), 162);
        assert!(hit
            .snippet
            .starts_with(&format!("…{}needle", "🧑‍💻".repeat(36))));
        assert!(hit.snippet.ends_with("x\u{301}…"));
        assert_eq!(hit.copy(false), raw);
    }

    #[test]
    fn history_limits_rows_preserves_total_and_centers_unicode_snippets() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut recorder = Recorder::default();
        for i in 0..204 {
            recorder.append(&format!("item {i}"));
        }
        recorder.append(&format!(
            "{}ITEM 204 {}",
            "界".repeat(180),
            "文".repeat(140)
        ));
        let guard = pane.inner.lock().unwrap();
        let hits = Results::search(Some(&recorder.lines), None, guard.term.grid(), "item");
        assert_eq!((hits.total, hits.hits.len()), (205, 200));
        let first = &hits.hits[0];
        assert_eq!(&first.snippet[first.highlights[0].clone()], "ITEM");
        assert_eq!(first.snippet.chars().count(), 162);
    }

    #[test]
    fn browse_sends_page_up_or_eight_mouse_wheels_only_inside_tui() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.browse_alt_history();
        pane.expect_input(&mut wire, &[]);
        frame(&pane, "\x1b[?1049h\x1b[HBuild 03");
        for (mode, expected) in [
            ("", b"\x1b[5~".to_vec()),
            ("\x1b[?1000h", b"\x1b[<64;50;12M".repeat(8)),
            ("\x1b[?1006h", b"\x1b[<64;50;12M".repeat(8)),
        ] {
            let epoch = pane.input_epoch();
            if !mode.is_empty() {
                frame(&pane, mode);
            }
            pane.select_cells((0, 0), (4, 0));
            let selected = pane.selected_text().unwrap();
            pane.browse_alt_history();
            pane.expect_input(&mut wire, &[expected.as_slice()]);
            assert_eq!(pane.selected_text(), Some(selected));
            assert_eq!(pane.input_epoch(), epoch + 1);
        }
    }
}
