use super::*;
use alacritty_terminal::grid::Grid;
use alacritty_terminal::term::cell::Cell;
use std::ops::RangeInclusive;
use unicode_segmentation::UnicodeSegmentation;

/// Keep document coordinates, independent of the viewport and user selection.
/// Spans are sorted in reading order. Match numbers start at the newest one.
#[derive(Clone, Default)]
pub struct Search {
    pub(crate) screen: Uuid,
    spans: Arc<Vec<RangeInclusive<TermPoint>>>,
    pub selected: usize,
    pub(crate) history: alt_history::Results,
    pub revision: u64,
    pub failed: bool,
}

impl TerminalPane {
    pub(crate) fn search_grid(&self) -> (Uuid, Uuid) {
        let inner = self.inner.lock().unwrap();
        (inner.screen_id, inner.document_id)
    }

    pub(crate) fn search_screen(&self) -> Uuid {
        self.search_grid().0
    }

    pub fn search(&self, query: &str) -> Search {
        self.search_with_transcript(query, None)
    }

    pub(crate) fn search_with_transcript(
        &self,
        query: &str,
        transcript: Option<&transcript::Transcript>,
    ) -> Search {
        if query.is_empty() {
            return Search::default();
        }
        let (grid, screen, rev, captured) = {
            let inner = self.inner.lock().unwrap();
            (
                inner.term.grid().clone(),
                inner.screen_id,
                self.dirty_rev.load(Ordering::Relaxed),
                inner
                    .term
                    .mode()
                    .contains(TermMode::ALT_SCREEN)
                    .then(|| inner.alt_history.snapshot()),
            )
        };
        let mut search = Search::scan(&grid, query, rev);
        search.screen = screen;
        if captured.is_some() || (search.total() == 0 && transcript.is_some()) {
            search.history =
                alt_history::Results::search(captured.as_ref(), transcript, &grid, query);
            if search.total() == 0 && !search.history.hits.is_empty() {
                search.history.selected = Some(0);
            }
        }
        search
    }

    pub fn reveal(&self, search: &Search) {
        let Some(span) = search.active() else { return };
        self.reset_wheel();
        let mut guard = self.inner.lock().unwrap();
        if search.screen != guard.screen_id {
            return;
        }
        let offset = self.view_offset(&guard) as i32;
        let term = &mut guard.term;
        if span.start().line < term.topmost_line() || span.end().line > term.bottommost_line() {
            return;
        }
        // Ask Alacritty to reveal the match from this view, then restore
        // the shared anchor before moving just the requesting reader.
        let original = term.grid().display_offset() as i32;
        term.scroll_display(Scroll::Delta(offset - original));
        term.scroll_to_point(*span.end());
        term.scroll_to_point(*span.start());
        let next = term.grid().display_offset() as i32;
        term.scroll_display(Scroll::Delta(original - next));
        guard.scroll_view(&self.selection, next as usize);
    }
}

impl Search {
    pub(crate) fn empty_on(screen: Uuid) -> Self {
        Self { screen, ..Self::default() }
    }

    fn scan(grid: &Grid<Cell>, query: &str, revision: u64) -> Self {
        let nfc = icu_normalizer::ComposingNormalizer::new_nfc();
        let Ok(pattern) = regex::RegexBuilder::new(&regex::escape(&nfc.normalize(query)))
            .case_insensitive(true)
            .build()
        else {
            return Self {
                failed: true,
                revision,
                ..Default::default()
            };
        };
        let mut spans = Vec::new();
        let mut text = String::new();
        let mut cells = Vec::new();
        for row in grid.topmost_line().0..=grid.bottommost_line().0 {
            let line = Line(row);
            let mut len = grid.columns();
            let wrapped = grid[line][grid.last_column()]
                .flags
                .contains(CellFlags::WRAPLINE);
            if !wrapped {
                while len > 0 {
                    let c = &grid[line][Column(len - 1)];
                    if c.c != ' '
                        || c.zerowidth().is_some()
                        || c.flags.contains(CellFlags::WIDE_CHAR_SPACER)
                    {
                        break;
                    }
                    len -= 1;
                }
            }
            for col in 0..len {
                let p = TermPoint::new(line, Column(col));
                let c = &grid[p];
                if c.flags
                    .intersects(CellFlags::WIDE_CHAR_SPACER | CellFlags::LEADING_WIDE_CHAR_SPACER)
                {
                    continue;
                }
                // Map each UTF-8 byte back to the cell that owns the grapheme.
                text.push(c.c);
                if let Some(extra) = c.zerowidth() {
                    text.extend(extra);
                }
                cells.resize(text.len(), p);
            }
            if wrapped && line != grid.bottommost_line() {
                continue;
            }
            let display = nfc.normalize(&text);
            // Normalization changes byte offsets. Only build an extra map
            // for changed rows and keep each grapheme's full cell range.
            let mut mapped = Vec::new();
            if let std::borrow::Cow::Owned(_) = &display {
                for ((offset, raw), composed) in
                    text.grapheme_indices(true).zip(display.graphemes(true))
                {
                    mapped.resize(
                        mapped.len() + composed.len(),
                        (cells[offset], cells[offset + raw.len() - 1]),
                    );
                }
            }
            for m in pattern.find_iter(&display) {
                let (start, mut end) = if mapped.is_empty() {
                    (cells[m.start()], cells[m.end() - 1])
                } else {
                    (mapped[m.start()].0, mapped[m.end() - 1].1)
                };
                if grid[end].flags.contains(CellFlags::WIDE_CHAR) && end.column < grid.last_column()
                {
                    end.column.0 += 1
                }
                spans.push(start..=end);
            }
            text.clear();
            cells.clear();
        }
        Self {
            spans: Arc::new(spans),
            revision,
            ..Default::default()
        }
    }
    pub fn total(&self) -> usize {
        self.spans.len()
    }
    fn active(&self) -> Option<&RangeInclusive<TermPoint>> {
        self.spans.iter().rev().nth(self.selected)
    }
    pub fn has_results(&self) -> bool {
        self.total() != 0 || self.history.total != 0
    }
    pub fn preserve_selection(&mut self, old: &Self) {
        self.selected = old.selected.min(self.total().saturating_sub(1));
        // TerminalPane.recomputeHistoryMatchesIfNeeded retains the visible
        // ordinal when output adds new results at the top of the list.
        if let Some(i) = old.history.selected {
            self.select_history_row(i);
        }
    }
    pub(crate) fn select_history_row(&mut self, index: usize) {
        self.history.selected = self.history.hits.len().checked_sub(1).map(|last| index.min(last));
    }
    pub fn step(&mut self, step: i8) {
        // TerminalPane.moveSearch keeps the live selection while navigating
        // history. A row click can enter history from *any* live match.
        let live = self.total();
        let count = live + self.history.hits.len();
        if count == 0 {
            return;
        }
        let index = self.history.selected.map_or(self.selected, |i| live + i);
        let next = (index as isize + step as isize).rem_euclid(count as isize) as usize;
        if next < live {
            self.selected = if self.history.selected.take().is_some() {
                // Back out to that match, or advance it once past the oldest
                // history row. Sequential forward navigation still wraps to 0.
                (self.selected + usize::from(step > 0)) % live
            } else {
                next
            };
        } else {
            self.history.selected = Some(next - live);
        }
    }
    pub(super) fn paint(&self, rows: &mut [RenderedRow], offset: i32, theme: &crate::theme::ThemeColors) {
        let first = self
            .spans
            .partition_point(|span| span.end().line.0 < -offset);
        let active = self.active();
        for span in &self.spans[first..] {
            let y = span.start().line.0 + offset;
            if y >= rows.len() as i32 {
                break;
            }
            let last = span.end().line.0 + offset;
            let bg = match (theme.dark, Some(span) == active) {
                (false, true) => 0xe7b471,
                (false, false) => 0xf5e4ab,
                (true, true) => 0x805d39,
                (true, false) => 0x635635,
            };
            for r in y.max(0)..=last.min(rows.len() as i32 - 1) {
                let cells = &mut rows[r as usize].cells;
                let start = if r == y { span.start().column.0 } else { 0 };
                let end = if r == last {
                    span.end().column.0 + 1
                } else {
                    cells.len()
                };
                for cell in cells.iter_mut().take(end).skip(start) {
                    cell.fg = theme.foreground;
                    cell.search_bg = Some(rgb(bg).into());
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn terminal(data: &str) -> Term<TermEventProxy> {
        let proxy = TermEventProxy {
            title: Default::default(),
            reply_tx: Default::default(),
            dirty_rev: Default::default(),
        };
        let mut term = Term::new(terminal_config(), &TermSize { cols: 8, rows: 5 }, proxy);
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, data.as_bytes());
        term
    }

    fn highlighted(pane: &TerminalPane, search: &Search) -> usize {
        let (rows, ..) = pane.snapshot_with_search(
            FugueTheme::default_light(), Default::default(), Some(search), false, None,
        );
        rows.iter().flat_map(|row| &row.cells).filter(|c| c.search_bg.is_some()).count()
    }

    #[test]
    fn rendering_before_find_refresh_cannot_apply_old_cells_after_reflow() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_peer_size(64, 13);
        pane.fixture_output(format!("{}needle", "a".repeat(120)).as_bytes());
        let mut result = pane.search("needle");
        assert_eq!(highlighted(&pane, &result), 6);
        for columns in [60, 64, 60, 64] {
            pane.fixture_peer_size(columns, 13);
            assert_eq!(highlighted(&pane, &result), 0);
            result = pane.search("needle");
            pane.reveal(&result);
            assert_eq!(result.total(), 1);
            assert_eq!(highlighted(&pane, &result), 6);
            pane.fixture_peer_size(columns, 13);
            assert_eq!(highlighted(&pane, &result), 6);
        }
    }

    #[test]
    fn full_screen_tui_and_shell_never_share_live_highlights() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"shell");
        let shell = pane.search("shell");
        pane.fixture_output(b"\x1b[?1049h\x1b[Hagent");
        assert_eq!(highlighted(&pane, &shell), 0);
        let tui = pane.search("agent");
        assert_eq!(highlighted(&pane, &tui), 5);
        pane.fixture_output(b"\x1b[?1049l");
        assert_eq!(highlighted(&pane, &tui), 0);
        let restored = pane.search("shell");
        assert_eq!(highlighted(&pane, &restored), 5);
        pane.fixture_output(b"\x1bcother");
        assert_eq!(highlighted(&pane, &restored), 0);
    }

    #[test]
    fn clearing_retained_history_prevents_navigation_to_a_different_line() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"old line\r\n");
        pane.fixture_output(&b"new line\r\n".repeat(32));
        let search = pane.search("old line");
        assert!(pane.history().range > 0);
        pane.fixture_output(b"\x1b[3J");
        pane.fixture_output(&b"after reset\r\n".repeat(32));
        assert_ne!(pane.search_screen(), search.screen);
        pane.reveal(&search);
        assert_eq!(pane.history().offset, 0);
    }

    #[test]
    fn find_literal_from_newest_and_wrap_in_both_directions() {
        let term = terminal("A.X\r\none\r\ntwo\r\nthree\r\nfour\r\nabx a.x");
        let mut search = Search::scan(term.grid(), "a.X", 3);
        assert_eq!(search.total(), 2);
        assert_eq!(search.active().unwrap().start().line, Line(4));
        search.step(1);
        assert_eq!(search.active().unwrap().start().line, Line(-1));
        search.step(1);
        assert_eq!(search.selected, 0);
        search.step(-1);
        assert_eq!(search.selected, 1);
        assert_eq!(Search::scan(term.grid(), "onetwo", 0).total(), 0);
    }
    #[test]
    fn canonical_matches_preserve_cell_coordinates_on_both_sides_of_a_wrap() {
        let term = terminal("123Cafe\u{301}好é!");
        let search = Search::scan(term.grid(), "É", 1);
        assert_eq!(search.total(), 2);
        assert_eq!(search.active().unwrap().start().column, Column(2));
        let mut search = Search::scan(term.grid(), "e\u{301}好", 1);
        assert_eq!(search.total(), 1);
        let span = search.active().unwrap();
        assert_eq!(*span.start(), TermPoint::new(Line(0), Column(6)));
        assert_eq!(*span.end(), TermPoint::new(Line(1), Column(1)));
        search.step(-1);
        assert_eq!(search.selected, 0);
    }

    #[test]
    fn find_wrapped_graphemes_and_both_halves_of_wide_cells() {
        let mut term = terminal("xxxx中文🙂e\u{301}end");
        let query = "中文🙂e\u{301}";
        let search = Search::scan(term.grid(), query, 0);
        let span = search.active().unwrap();
        assert_eq!(*span.start(), TermPoint::new(Line(0), Column(4)));
        assert_eq!(*span.end(), TermPoint::new(Line(1), Column(2)));
        assert_eq!(
            Search::scan(term.grid(), "文", 0)
                .active()
                .unwrap()
                .end()
                .column,
            Column(7)
        );
        term.resize(TermSize { cols: 20, rows: 5 });
        let search = Search::scan(term.grid(), query, 1);
        assert_eq!(search.total(), 1);
        assert_eq!(search.active().unwrap().end().column, Column(10));
    }
    #[test]
    fn find_repaints_both_themes_and_clips_old_results() {
        let term = terminal("a a\r\none\r\ntwo\r\nthree\r\nfour\r\na");
        let search = Search::scan(term.grid(), "a", 3);
        for (theme, on, off) in [
            (FugueTheme::default_light(), 0xe7b471, 0xf5e4ab),
            (FugueTheme::default_dark(), 0x805d39, 0x635635),
        ] {
            let cell = RenderedCell {
                ch: 'a',
                fg: theme.secondary,
                bg: None,
                bold: false,
                italic: false,
                underline: false,
                strikeout: false,
                wide: false,
                wide_spacer: false,
                selected: false,
                search_bg: None,
            };
            let mut rows = [RenderedRow {
                highlights: vec![],
                clusters: vec![],
                cells: vec![cell; 3],
            }];
            search.paint(&mut rows, 1, theme);
            assert_eq!(rows[0].cells[0].search_bg, Some(rgb(off).into()));
            assert_eq!(rows[0].cells[1].search_bg, None);
            assert_eq!(rows[0].cells[2].fg, theme.foreground);
            search.paint(&mut rows, -4, theme);
            assert_eq!(rows[0].cells[0].search_bg, Some(rgb(on).into()));
        }
    }
}
