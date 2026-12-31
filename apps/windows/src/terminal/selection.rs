//! Retained grid coordinates keep gestures and copy independent of viewport motion.
use super::*;
use alacritty_terminal::grid::Grid;
use alacritty_terminal::term::cell::Cell;
type Coord = (usize, usize);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Selection {
    pub(super) first: Coord,
    pub(super) last: Coord,
    rectangle: bool,
}

impl Selection {
    pub(super) fn range(a: Coord, b: Coord, rectangle: bool) -> Self {
        let (first, last) = if (a.1, a.0) <= (b.1, b.0) {
            (a, b)
        } else {
            (b, a)
        };
        Self {
            first,
            last,
            rectangle,
        }
    }
    pub(super) fn columns(self, row: usize, grid: &Grid<Cell>) -> Option<(usize, usize)> {
        if row < self.first.1 || row > self.last.1 || row >= grid.total_lines() {
            return None;
        }
        let cols = grid.columns();
        let (l, r) = if self.rectangle {
            (self.first.0.min(self.last.0), self.first.0.max(self.last.0))
        } else {
            (
                if row == self.first.1 { self.first.0 } else { 0 },
                if row == self.last.1 {
                    self.last.0
                } else {
                    cols - 1
                },
            )
        };
        if l >= cols {
            return None;
        }
        // The edge of an Alt-drag can intersect the continuation cell of
        // a wide character in an intermediate row. Paint and copy the same
        // whole glyph without widening the other rows of the rectangle.
        let cells = &grid[Line(row as i32 - grid.history_size() as i32)];
        let mut left = l;
        let mut right = r.min(cols - 1);
        if left > 0 && cells[Column(left)].flags.contains(CellFlags::WIDE_CHAR_SPACER) {
            left -= 1;
        }
        if right + 1 < cols && cells[Column(right)].flags.contains(CellFlags::WIDE_CHAR) {
            right += 1;
        }
        Some((left, right))
    }
    fn extend(self, end: Self, rectangle: bool) -> Self {
        if rectangle {
            // A bottom-left endpoint is before the anchor horizontally,
            // even though it follows the anchor in document order. Keep
            // the actual corners so a later reflow tracks their content.
            return if (self.first.0, self.last.0) > (end.first.0, end.last.0) {
                Self::range(self.last, end.first, true)
            } else {
                Self::range(self.first, end.last, true)
            };
        }
        if (end.first.1, end.first.0) < (self.first.1, self.first.0) {
            Self::range(end.first, self.last, false)
        } else {
            Self::range(self.first, end.last, false)
        }
    }
    fn at(term: &Term<TermEventProxy>, offset: usize, cell: Coord, clicks: usize) -> Self {
        let grid = term.grid();
        let line = Line(
            (cell.1 as i32 - offset as i32).clamp(grid.topmost_line().0, grid.bottommost_line().0),
        );
        let mut p = TermPoint::new(line, Column(cell.0.min(grid.last_column().0)));
        if grid[p].flags.contains(CellFlags::WIDE_CHAR_SPACER) {
            p.column.0 = p.column.0.saturating_sub(1);
        }
        let (a, mut b) = match clicks {
            0 | 1 => (p, p),
            2 if grid[p].c.is_whitespace() => {
                let mut a = p;
                let mut b = p;
                while a.column.0 > 0
                    && grid[line][Column(a.column.0 - 1)].c.is_whitespace()
                    && !grid[line][Column(a.column.0 - 1)]
                        .flags
                        .contains(CellFlags::WIDE_CHAR_SPACER)
                {
                    a.column.0 -= 1;
                }
                while b.column < term.last_column()
                    && grid[line][Column(b.column.0 + 1)].c.is_whitespace()
                {
                    b.column.0 += 1;
                }
                (a, b)
            }
            2 if term.semantic_escape_chars().contains(grid[p].c) => (p, p),
            2 => (term.semantic_search_left(p), term.semantic_search_right(p)),
            _ => (term.line_search_left(p), term.line_search_right(p)),
        };
        if grid[b].flags.contains(CellFlags::WIDE_CHAR) && b.column < term.last_column() {
            b.column.0 += 1
        }
        let doc = |pt: TermPoint| {
            (
                pt.column.0,
                (pt.line.0 + grid.history_size() as i32) as usize,
            )
        };
        Self::range(doc(a), doc(b), false)
    }
    // On width changes a wrapped logical line may span a different number
    // of rows. Retain its index and the cell offset within that logical line.
    pub(super) fn logical(self, grid: &Grid<Cell>) -> Self {
        let convert = |(x, y): Coord| {
            let mut logical = 0;
            let mut offset = x;
            for i in 0..y.min(grid.total_lines()) {
                let row = &grid[Line(i as i32 - grid.history_size() as i32)];
                let flags = row[grid.last_column()].flags;
                if flags.contains(CellFlags::WRAPLINE) {
                    offset += grid.columns()
                        - usize::from(flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER));
                } else {
                    logical += 1;
                    offset = x;
                }
            }
            (offset, logical)
        };
        Self::range(convert(self.first), convert(self.last), self.rectangle)
    }
    // Narrowing a full grid can evict both complete lines and the first
    // wraps of a partially retained line. Measure logical lengths only on
    // that path, without collecting the terminal text.
    pub(super) fn line_lengths(grid: &Grid<Cell>) -> impl Iterator<Item = usize> + '_ {
        use alacritty_terminal::term::cell::LineLength;
        let mut prefix = 0;
        (0..grid.total_lines()).filter_map(move |i| {
            let row = &grid[Line(i as i32 - grid.history_size() as i32)];
            let flags = row[grid.last_column()].flags;
            if flags.contains(CellFlags::WRAPLINE) {
                prefix += grid.columns()
                    - usize::from(flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER));
                None
            } else {
                Some(std::mem::take(&mut prefix) + row.line_length().0)
            }
        })
    }

    pub(super) fn after_trim(mut self, (lines, cells): Coord) -> Option<Self> {
        for point in [&mut self.first, &mut self.last] {
            point.1 = point.1.checked_sub(lines)?;
            if point.1 == 0 {
                point.0 = point.0.checked_sub(cells)?;
            }
        }
        Some(self)
    }

    pub(super) fn physical(self, grid: &Grid<Cell>) -> Option<Self> {
        let convert = |(mut x, mut y): Coord| {
            for i in 0..grid.total_lines() {
                let row = &grid[Line(i as i32 - grid.history_size() as i32)];
                let flags = row[grid.last_column()].flags;
                let wrapped = flags.contains(CellFlags::WRAPLINE);
                if y > 0 {
                    if !wrapped {
                        y -= 1
                    }
                    continue;
                }
                let width = grid.columns()
                    - usize::from(flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER));
                if x < width || !wrapped {
                    return Some((x.min(grid.last_column().0), i));
                }
                x -= width;
            }
            None
        };
        Some(Self::range(
            convert(self.first)?,
            convert(self.last)?,
            self.rectangle,
        ))
    }
    fn text(self, grid: &Grid<Cell>) -> Option<String> {
        let mut result = String::new();
        for row in self.first.1..=self.last.1.min(grid.total_lines() - 1) {
            let (left, right) = self.columns(row, grid)?;
            let line = Line(row as i32 - grid.history_size() as i32);
            let cells = &grid[line];
            let mut part = String::new();
            for col in left..=right {
                let cell = &cells[Column(col)];
                if cell
                    .flags
                    .intersects(CellFlags::WIDE_CHAR_SPACER | CellFlags::LEADING_WIDE_CHAR_SPACER)
                {
                    continue;
                }
                part.push(cell.c);
                if let Some(marks) = cell.zerowidth() {
                    part.extend(marks);
                }
            }
            if !self.rectangle
                && cells[grid.last_column()]
                    .flags
                    .contains(CellFlags::WRAPLINE)
                && row != self.last.1
            {
                result.push_str(&part);
            } else {
                result.push_str(part.trim_end_matches(' '));
                if row < self.last.1 {
                    result.push('\n');
                }
            }
        }
        result.truncate(result.trim_end_matches('\n').len());
        (!result.is_empty()).then_some(result)
    }
}

/// The pointer may be stationary while the server resizes the grid or
/// rolls history. The origin follows the same grid changes as the highlight.
pub struct SelectionAnchor(Arc<Mutex<Option<Selection>>>);

impl SelectionAnchor {
    pub fn valid(&self) -> bool {
        self.0.lock().unwrap().is_some()
    }
}

impl TerminalPane {
    fn track_anchor(guard: &mut TermInner, span: Selection) -> SelectionAnchor {
        let mark = Arc::new(Mutex::new(Some(span)));
        guard.track_mark(&mark);
        SelectionAnchor(mark)
    }

    #[cfg(test)]
    pub fn selection_anchor(&self, cell: Coord, clicks: usize) -> SelectionAnchor {
        let mut guard = self.inner.lock().unwrap();
        let span = Selection::at(&guard.term, self.view_offset(&guard), cell, clicks);
        Self::track_anchor(&mut guard, span)
    }

    pub(crate) fn start_selection(
        &self,
        clicks: usize,
        cell_at: impl FnOnce(f32) -> Coord,
    ) -> SelectionAnchor {
        // Resolve the pointer and register both marks before output can
        // advance the grid. A single click clears the previous highlight.
        let mut guard = self.inner.lock().unwrap();
        let history = self.history_locked(&guard);
        let span = Selection::at(&guard.term, history.offset, cell_at(history.fraction), clicks);
        *self.selection.lock().unwrap() = (clicks > 1).then_some(span);
        if clicks > 1 {
            guard.track_mark(&self.selection);
        }
        Self::track_anchor(&mut guard, span)
    }

    pub(crate) fn extend_selection_at(
        &self,
        anchor: &SelectionAnchor,
        mut grid: TerminalCanvasMetrics,
        position: gpui::Point<Pixels>,
        clicks: usize,
        rectangle: bool,
        scroll: isize,
    ) -> bool {
        // Output can move a reader between events. Resolve relative drag
        // scrolling, the partial row and the selection against one grid.
        let mut guard = self.inner.lock().unwrap();
        if !anchor.valid() {
            return false;
        }
        if scroll != 0 {
            let target = self.view_offset(&guard).saturating_add_signed(scroll);
            guard.scroll_view(&self.selection, target);
        }
        grid.fraction = self.history_locked(&guard).fraction;
        let cell = grid.cell_at(position.x.into(), position.y.into());
        self.extend_locked(&mut guard, anchor, cell, clicks, rectangle)
    }

    #[cfg(test)]
    pub fn extend_selection(
        &self,
        anchor: &SelectionAnchor,
        cell: Coord,
        clicks: usize,
        rectangle: bool,
    ) -> bool {
        let mut guard = self.inner.lock().unwrap();
        self.extend_locked(&mut guard, anchor, cell, clicks, rectangle)
    }

    fn extend_locked(
        &self,
        guard: &mut TermInner,
        anchor: &SelectionAnchor,
        cell: Coord,
        clicks: usize,
        rectangle: bool,
    ) -> bool {
        let Some(start) = *anchor.0.lock().unwrap() else {
            return false;
        };
        let end = Selection::at(&guard.term, self.view_offset(guard), cell, clicks);
        let next = if clicks == 1 && start == end {
            None
        } else {
            Some(start.extend(end, rectangle))
        };
        *self.selection.lock().unwrap() = next;
        if next.is_some() {
            guard.track_mark(&self.selection);
        }
        true
    }

    pub fn select_all(&self) {
        let mut guard = self.inner.lock().unwrap();
        let grid = guard.term.grid();
        let mut last = grid.bottommost_line();
        while last > grid.topmost_line()
            && (0..grid.columns()).all(|x| {
                let c = &grid[last][Column(x)];
                c.c == ' ' && c.zerowidth().is_none()
            })
        {
            last.0 -= 1;
        }
        *self.selection.lock().unwrap() = Some(Selection::range(
            (0, 0),
            (
                grid.last_column().0,
                (last.0 + grid.history_size() as i32) as usize,
            ),
            false,
        ));
        guard.track_mark(&self.selection);
    }
    pub fn selected_text(&self) -> Option<String> {
        // Read the range and grid from the same output revision.
        let guard = self.inner.lock().ok()?;
        let selection = (*self.selection.lock().unwrap())?;
        selection.text(guard.term.grid())
    }

    // A retained selection may no longer paint any cells. Use the same
    // cropped rows and fractional bottom row as TerminalCanvasElement.
    pub(crate) fn selection_in_view(&self, metrics: TerminalCanvasMetrics) -> bool {
        if metrics.rows == 0 || metrics.cols == 0 {
            return false;
        }
        let guard = self.inner.lock().unwrap();
        let Some(selection) = *self.selection.lock().unwrap() else { return false };
        let grid = guard.term.grid();
        let history = self.history_locked(&guard);
        let start = grid.history_size() - history.offset + metrics.first_row;
        let limit = grid.total_lines().min(start + metrics.rows + usize::from(history.fraction > 0.));
        (start.max(selection.first.1)..limit.min(selection.last.1 + 1)).any(|row| {
            selection.columns(row, grid).is_some_and(|(left, _)| left < metrics.cols)
        })
    }

    #[cfg(any(test, feature = "visual-tests"))]
    pub fn select_cells(&self, a: Coord, b: Coord) {
        let mut guard = self.inner.lock().unwrap();
        let at = |cell| Selection::at(&guard.term, self.view_offset(&guard), cell, 1);
        *self.selection.lock().unwrap() = Some(at(a).extend(at(b), false));
        guard.track_mark(&self.selection);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture(data: &str) -> Term<TermEventProxy> {
        let mut term = Term::new(
            terminal_config(),
            &TermSize { cols: 10, rows: 5 },
            TermEventProxy {
                title: Default::default(),
                reply_tx: Default::default(),
                dirty_rev: Default::default(),
            },
        );
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, data.as_bytes());
        term
    }
    #[test]
    fn tall_copy_band_clips_both_ends_and_keeps_the_projected_gradient() {
        let area = bounds(point(px(60.), px(80.)), size(px(28.), px(420.)));
        for t in [-1., 0., 1., 2.] {
            let band = ShineBand::new(area, t, true);
            for y in 80..500 {
                band.scanline(y as f32, 60., 88., |_, _, _, _| panic!("shine outside band"));
            }
        }
        let t = 1. - 0.5f32.powf(1. / 2.2);
        let band = ShineBand::new(area, t, true);
        assert!((band.right - band.left - 36.).abs() < 0.001);
        assert!((band.span - (36. + 436. * 18f32.to_radians().tan())).abs() < 0.001);
        for y in [81., 290., 499.] {
            let mut next = 63.;
            let mut highest = 0f32;
            band.scanline(y, 63., 85., |l, r, a, b| {
                assert_eq!(l, next);
                assert!(a > 0. && b > 0.);
                highest = highest.max(a).max(b);
                next = r;
            });
            assert_eq!(next, 85.);
            if y == 290. {
                assert!((highest - 0.44 * (1. - t * 0.35)).abs() < 0.0001);
            } else {
                assert!(highest < 0.3);
            }
        }
    }

    #[test]
    fn wide_copy_sweep_respects_all_stops_and_row_gaps() {
        let area = bounds(point(px(0.), px(80.)), size(px(600.), px(14.)));
        let t = 1. - 0.5f32.powf(1. / 2.2);
        let band = ShineBand::new(area, t, false);
        let peak = 0.56 * (1. - t * 0.35);
        let mut parts = vec![];
        band.scanline(87., 0., 600., |l, r, a, b| parts.push((l, r, a, b)));
        assert_eq!(parts.len(), 4);
        assert!((parts[0].0 - 174.).abs() < 0.001);
        assert!((parts[3].1 - 426.).abs() < 0.001);
        for (part, scale) in parts.iter().zip([0.45, 1., 0.45]) {
            assert!((part.3 - peak * scale).abs() < 0.0001);
        }
        band.scanline(87., 440., 550., |_, _, _, _| panic!("lit a disjoint run"));
    }

    #[test]
    fn copy_preserves_wrapping_wide_tails_and_combining_marks() {
        let t = fixture("1234567890中文🙂e\u{301}\r\nnext");
        let line = Selection::at(&t, 0, (1, 1), 3);
        assert_eq!(line.text(t.grid()).unwrap(), "1234567890中文🙂e\u{301}");
        let tail = Selection::at(&t, 0, (1, 1), 1);
        assert_eq!(tail.text(t.grid()).unwrap(), "中");
        assert_eq!(tail.columns(1, t.grid()), Some((0, 1)));
        assert_eq!(
            line.extend(Selection::at(&t, 0, (0, 2), 3), false)
                .text(t.grid())
                .unwrap(),
            "1234567890中文🙂e\u{301}\nnext"
        );
    }
    #[test]
    fn drag_words_in_either_direction_and_rectangular_columns() {
        let t = fixture("alpha beta\r\ngamma here");
        let a = Selection::at(&t, 0, (1, 0), 2);
        let b = Selection::at(&t, 0, (8, 0), 2);
        assert_eq!(a.text(t.grid()).unwrap(), "alpha");
        assert_eq!(b.extend(a, false), a.extend(b, false));
        assert_eq!(b.extend(a, false).text(t.grid()).unwrap(), "alpha beta");
        let rect = Selection::at(&t, 0, (4, 0), 1).extend(Selection::at(&t, 0, (1, 1), 1), true);
        assert_eq!(rect.text(t.grid()).unwrap(), "lpha\namma");
        assert_eq!(rect.columns(1, t.grid()), Some((1, 4)));
    }
    #[test]
    fn reverse_rectangle_includes_wide_endpoints_and_clips_each_middle_row() {
        let t = fixture("abcd末\r\n中xyz文\r\n01234567\r\na首bcd");
        let top = Selection::at(&t, 0, (5, 0), 1);
        let bottom = Selection::at(&t, 0, (2, 3), 1);
        assert_eq!(top.extend(bottom, true), bottom.extend(top, true));
        for rect in [top.extend(bottom, true), bottom.extend(top, true)] {
            assert_eq!(rect.columns(0, t.grid()), Some((1, 5)));
            assert_eq!(rect.columns(1, t.grid()), Some((0, 6)));
            assert_eq!(rect.columns(2, t.grid()), Some((1, 5)));
            assert_eq!(rect.columns(3, t.grid()), Some((1, 5)));
            assert_eq!(rect.text(t.grid()).as_deref(), Some("bcd末\n中xyz文\n12345\n首bcd"));
        }
    }

    #[test]
    fn rectangle_ink_and_copy_agree_where_only_half_a_glyph_was_dragged() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output("12345678\r\n中xyz文\r\n01234567".as_bytes());
        let anchor = pane.start_selection(1, |_| (5, 0));
        assert!(pane.extend_selection(&anchor, (1, 2), 1, true));
        assert_eq!(pane.selected_text().as_deref(), Some("23456\n中xyz文\n12345"));
        let rows = pane.snapshot_lines(FugueTheme::default_light(), Default::default()).0;
        for (row, span) in rows.iter().zip([1..6, 0..7, 1..6]) {
            for (x, cell) in row.cells.iter().enumerate() {
                assert_eq!(cell.selected, span.contains(&x));
            }
        }
    }

    #[test]
    fn copy_feedback_tracks_cropped_columns_rows_and_partial_history() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"first\x1b[24;1H\r\n     last");
        pane.select_cells((5, 23), (8, 23));
        let mut grid = TerminalCanvasMetrics { cols: 5, rows: 24, ..Default::default() };
        assert!(!pane.selection_in_view(grid));
        grid.cols = 6;
        assert!(pane.selection_in_view(grid));
        grid.rows = 12;
        assert!(!pane.selection_in_view(grid));
        grid.first_row = 12;
        assert!(pane.selection_in_view(grid));
        pane.wheel(0.25, true, Default::default(), Default::default());
        assert!(pane.selection_in_view(grid));
        pane.scroll_to(1);
        assert!(!pane.selection_in_view(grid));
        assert_eq!(pane.selected_text().as_deref(), Some("last"));
    }

    #[test]
    fn word_survives_output_scrolling_and_width_changes() {
        let mut t = fixture("a wrapped prefix\r\n12345678 chosen");
        let mut span = Selection::at(&t, 0, (2, 3), 2);
        assert_eq!(span.text(t.grid()).as_deref(), Some("chosen"));
        let mut parser: Processor = Processor::new();
        parser.advance(&mut t, "\r\nline".repeat(20).as_bytes());
        for cols in [20, 11, 15, 10] {
            let logical = span.logical(t.grid());
            t.resize(TermSize { cols, rows: 8 });
            span = logical.physical(t.grid()).unwrap();
            assert_eq!(span.text(t.grid()).as_deref(), Some("chosen"));
        }
    }
    #[test]
    fn logical_line_drag_keeps_the_original_scrollback_anchor() {
        let t = fixture("one\r\ntwo\r\nthree\r\nfour\r\nfive\r\nsix\r\nseven");
        let anchor = Selection::at(&t, 0, (2, 0), 3);
        let start = Selection::at(&t, 2, (0, 0), 3);
        assert_eq!(
            anchor.extend(start, false).text(t.grid()).unwrap(),
            "one\ntwo\nthree"
        );
    }
}

/// Consecutive selected cells often share a fill. A missing fill retains
/// the glass underneath but still participates in the copy animation.
pub(super) struct Highlight {
    pub columns: std::ops::Range<usize>,
    pub fill: Option<Hsla>,
}

impl Highlight {
    pub(super) fn push(runs: &mut Vec<Self>, col: usize, fill: Option<Hsla>) {
        if let Some(last) = runs.last_mut().filter(|r| r.columns.end == col && r.fill == fill) {
            last.columns.end += 1;
        } else {
            runs.push(Self { columns: col..col + 1, fill });
        }
    }
}

/// Adjacent rows share corners only where the same column is selected.
pub(super) fn corners(
    rows: &[RenderedRow],
    index: usize,
    left: usize,
    right: usize,
    radius: Pixels,
) -> gpui::Corners<Pixels> {
    let exposed = |x: usize, delta: isize, side: isize| {
        let inside = x.checked_add_signed(side)
            .and_then(|col| rows[index].cells.get(col))
            .is_some_and(|c| c.selected);
        let joined = inside || index
            .checked_add_signed(delta)
            .and_then(|i| rows.get(i))
            .and_then(|r| r.cells.get(x))
            .is_some_and(|c| c.selected);
        if joined {
            px(0.)
        } else {
            radius
        }
    };
    gpui::Corners {
        top_left: exposed(left, -1, -1),
        top_right: exposed(right, -1, 1),
        bottom_left: exposed(left, 1, -1),
        bottom_right: exposed(right, 1, 1),
    }
}

#[derive(Clone, Copy)]
pub(super) struct Patch {
    pub bounds: Bounds<Pixels>,
    pub corners: gpui::Corners<Pixels>,
}

/// Project the padded rectangle onto the gradient axis, then clip the
/// result to the band rectangle and the selection like drawCopyShine.
struct ShineBand {
    left: f32,
    right: f32,
    mid_y: f32,
    slope: f32,
    span: f32,
    peak: f32,
}

impl ShineBand {
    fn new(area: Bounds<Pixels>, progress: f32, dark: bool) -> Self {
        let width = f32::from(area.size.width);
        let t = progress.clamp(0., 1.);
        let band = (width * 0.42).max(36.);
        let eased = 1. - (1. - t).powf(2.2);
        let center = f32::from(area.left()) - band + (width + band * 2.) * eased;
        let slope = 18f32.to_radians().tan();
        Self {
            left: center - band / 2.,
            right: center + band / 2.,
            mid_y: area.center().y.into(),
            slope,
            span: band + (f32::from(area.size.height) + 16.) * slope,
            peak: if dark { 0.44 } else { 0.56 } * (1. - t * 0.35),
        }
    }

    // GPUI accepts two stops. Interpolate both ends of each clipped piece.
    fn scanline(&self, y: f32, lo: f32, hi: f32, mut paint: impl FnMut(f32, f32, f32, f32)) {
        let lo = lo.max(self.left);
        let hi = hi.min(self.right);
        if hi <= lo {
            return;
        }
        let mid = (self.left + self.right) * 0.5 + (y - self.mid_y) * self.slope;
        let stops = [(-0.5, 0.), (-0.18, 0.45), (0., 1.), (0.18, 0.45), (0.5, 0.)];
        for pair in stops.windows(2) {
            let ((a, aa), (z, za)) = (pair[0], pair[1]);
            let start = mid + a * self.span;
            let end = mid + z * self.span;
            let left = lo.max(start);
            let right = hi.min(end);
            if right > left {
                let alpha = |x| self.peak * (aa + (za - aa) * ((x - start) / (end - start)));
                paint(left, right, alpha(left), alpha(right));
            }
        }
    }
}

pub(super) fn shine(patches: &[Patch], progress: f32, dark: bool, window: &mut Window) {
    let Some(area) = patches.iter().map(|s| s.bounds).reduce(|a, b| a.union(&b)) else {
        return;
    };
    let band = ShineBand::new(area, progress, dark);
    for patch in patches {
        let b = patch.bounds;
        if f32::from(b.right()) <= band.left || f32::from(b.left()) >= band.right {
            continue;
        }
        let c = patch.corners;
        let height = f32::from(b.size.height);
        for row in 0..height.ceil() as i32 {
            let y = row as f32;
            let inset = |top: Pixels, bottom: Pixels| {
                let (rad, edge) = if y + 0.5 < height / 2. {
                    (top, y + 0.5)
                } else {
                    (bottom, height - y - 0.5)
                };
                let r = f32::from(rad);
                r - (r * r - (r - edge).max(0.).powi(2)).max(0.).sqrt()
            };
            let lo = f32::from(b.left()) + inset(c.top_left, c.bottom_left);
            let hi = f32::from(b.right()) - inset(c.top_right, c.bottom_right);
            let center_y = f32::from(b.top()) + y + 0.5;
            band.scanline(center_y, lo, hi, |left, right, a, z| {
                let gradient = gpui::linear_gradient(
                    90.,
                    gpui::linear_color_stop(hsla(0., 0., 1., a), 0.),
                    gpui::linear_color_stop(hsla(0., 0., 1., z), 1.),
                );
                window.paint_quad(fill(
                    bounds(
                        point(px(left), b.top() + px(y)),
                        size(px(right - left), px((height - y).min(1.))),
                    ),
                    gradient,
                ));
            });
        }
    }
}
