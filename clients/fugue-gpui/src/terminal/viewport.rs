//! Alacritty advances the grid's display_offset when rows enter scrollback.
//! Each reader keeps its own distance from that native anchor. A live view
//! has no entry and stays at zero. We don't have to count newlines (which
//! would miss soft wraps, CSI scrolls and synchronized repaints).
use super::*;
use std::sync::Weak;

// Each window has one selection slot. Its exit animation shares the slot,
// so the same identity also keeps the exiting pane at the row it displayed.
type View = Mutex<Option<Selection>>;

struct Reader {
    view: Weak<View>,
    extra: usize,
}

#[derive(Default)]
pub(super) struct Readers {
    views: Vec<Reader>,
    // Selections (including drag origins) can belong to a live window. They
    // follow document rows, independently of whether that window scrolls.
    marks: Vec<Weak<View>>,
    anchored: bool,
    alternate: bool,
    // Absolute row of the native anchor at the last scroll or resize.
    row: usize,
}

impl TermInner {
    pub(super) fn offset(&self, view: &Arc<View>) -> usize {
        let grid = self.term.grid();
        let base = grid.display_offset();
        if base == 0 {
            return 0;
        }
        self.readers
            .views
            .iter()
            .find(|r| r.view.as_ptr() == Arc::as_ptr(view))
            .map_or(0, |r| (base + r.extra).min(grid.history_size()))
    }

    pub(super) fn track_mark(&mut self, mark: &Arc<View>) {
        let marks = &mut self.readers.marks;
        if marks.iter().any(|weak| weak.as_ptr() == Arc::as_ptr(mark)) {
            return;
        }
        marks.retain(|weak| weak.strong_count() != 0);
        marks.push(Arc::downgrade(mark));
        if !self.readers.anchored && !self.term.mode().contains(TermMode::ALT_SCREEN) {
            self.anchor_readers();
        }
    }

    fn clear_marks(&mut self) {
        for mark in self
            .readers
            .marks
            .drain(..)
            .filter_map(|weak| weak.upgrade())
        {
            *mark.lock().unwrap() = None;
        }
    }

    pub(super) fn scroll_view(&mut self, view: &Arc<View>, offset: usize) {
        // The alternate screen temporarily swaps out the entire primary
        // grid, including its native display offset.
        if self.term.mode().contains(TermMode::ALT_SCREEN) {
            return;
        }
        let grid = self.term.grid();
        let range = grid.history_size();
        let base = grid.display_offset();
        let target = offset.min(range);
        self.readers.marks.retain(|weak| {
            weak.upgrade()
                .is_some_and(|mark| mark.lock().unwrap().is_some())
        });
        let readers = &mut self.readers.views;
        if base == 0 {
            // RIS, ED 3 and a fresh server snapshot clear the anchor.
            readers.clear();
        }
        if readers.is_empty() && target == 0 && !self.readers.anchored {
            return;
        }
        readers.retain_mut(|r| {
            if r.view.strong_count() == 0 || r.view.as_ptr() == Arc::as_ptr(view) {
                return false;
            }
            r.extra = (base + r.extra).min(range);
            true
        });
        if target > 0 {
            readers.push(Reader {
                view: Arc::downgrade(view),
                extra: target,
            });
        }
        self.anchor_readers();
    }

    // During scroll and resize the entries temporarily hold absolute distances
    // to the bottom. Normalize them together before releasing the grid lock.
    fn anchor_readers(&mut self) {
        // Leave room for Alacritty to count evictions even when a reader
        // is pinned at the oldest retained row.
        self.readers.anchored = self.term.grid().history_size() > 0
            && (!self.readers.views.is_empty()
                || !self.readers.marks.is_empty()
                || self.processor.images.primary());
        let base = usize::from(self.readers.anchored);
        self.readers.row = self.term.grid().history_size().saturating_sub(base);
        for r in &mut self.readers.views {
            r.extra -= base;
        }
        let old = self.term.grid().display_offset();
        if old != base {
            self.term
                .scroll_display(Scroll::Delta(base as i32 - old as i32));
        }
    }

    // Called after applying PTY bytes, including a sync frame released on
    // timeout. Ordinary appends leave the document row unchanged. Only
    // eviction or clearing history requires visiting the scrollback readers.
    pub(super) fn output_applied(&mut self) {
        let alternate = self.term.mode().contains(TermMode::ALT_SCREEN);
        self.alt_history.output(alternate);
        if std::mem::take(&mut self.processor.coordinates_reset)
            || alternate != self.readers.alternate
        {
            self.replace_screen();
        }
        if alternate != self.readers.alternate {
            self.clear_marks();
            self.readers.alternate = alternate;
        }
        if alternate {
            return;
        }
        if self.readers.views.is_empty()
            && self.readers.marks.is_empty()
            && !self.processor.images.primary()
        {
            if self.readers.anchored {
                self.anchor_readers();
            }
            return;
        }
        let grid = self.term.grid();
        let base = grid.display_offset();
        if base == 0 {
            if self.readers.anchored {
                self.clear_readers();
            } else if grid.history_size() > 0 {
                // The selection was made before the first row scrolled off.
                self.anchor_readers();
            }
            return;
        }
        let dropped = self
            .readers
            .row
            .saturating_sub(grid.history_size().saturating_sub(base));
        if dropped > 0 {
            self.trim_views(dropped);
        }
    }

    pub(super) fn clear_readers(&mut self) {
        self.clear_marks();
        self.readers = Readers::default();
    }

    pub(super) fn trim_views(&mut self, dropped: usize) {
        self.processor.images.trim(dropped);
        let grid = self.term.grid();
        let base = grid.display_offset();
        let range = grid.history_size();
        self.readers.marks.retain(|weak| {
            let Some(mark) = weak.upgrade() else {
                return false;
            };
            let mut selected = mark.lock().unwrap();
            let Some(span) = selected.as_mut() else {
                return false;
            };
            if span.first.1 < dropped {
                *selected = None;
                return false;
            }
            span.first.1 -= dropped;
            span.last.1 -= dropped;
            true
        });
        self.readers.views.retain_mut(|reader| {
            if reader.view.strong_count() == 0 {
                return false;
            }
            reader.extra = (reader.extra + base).min(range);
            reader.extra > 0
        });
        self.anchor_readers();
    }

    pub(super) fn resize_viewports(&mut self, size: TermSize) {
        if self.term.mode().contains(TermMode::ALT_SCREEN)
            || (self.readers.views.is_empty()
                && self.readers.marks.is_empty()
                && !self.processor.images.primary())
        {
            self.term.resize(size);
            return;
        }
        let grid = self.term.grid();
        let base = grid.display_offset();
        let wrap = grid.columns() != size.cols;
        self.readers
            .views
            .retain(|r| base > 0 && r.view.strong_count() > 0);
        // Height changes move the bottom by a different amount for each
        // reader near live output. Save document rows before clamping.
        let rows = self
            .readers
            .views
            .iter()
            .map(|r| {
                let top = grid.history_size().saturating_sub(base + r.extra);
                let row = Selection::range((0, top), (0, top), false);
                if wrap {
                    row.logical(grid)
                } else {
                    row
                }
            })
            .collect::<Vec<_>>();
        // Convert each mark once, including the lead window and any mirrors
        // following live output. Presentation copies share the same slot.
        let mut marks = Vec::new();
        self.readers.marks.retain(|weak| {
            let Some(mark) = weak.upgrade() else {
                return false;
            };
            let Some(span) = *mark.lock().unwrap() else {
                return false;
            };
            if wrap {
                marks.push((mark, span.logical(grid)));
            }
            true
        });
        // Image anchors use the same logical line and wrapped-cell offset as
        // selections. Keep the hidden portion of a partially evicted image.
        let pictures = &mut self.processor.images;
        let anchors: Vec<_> = pictures
            .placements
            .iter()
            .filter(|p| wrap && !p.alternate && p.row >= 0)
            .map(|p| {
                let point = (p.col, p.row as usize);
                Selection::range(point, point, false).logical(grid)
            })
            .collect();
        // Skip scanning the buffer if even fully occupied rows with a
        // wide-cell wrap spacer would fit within the configured history.
        let max_rows = grid
            .total_lines()
            .saturating_mul(grid.columns().div_ceil(size.cols.saturating_sub(1).max(1)));
        let can_trim = size.cols < grid.columns() && max_rows > self.history_capacity + size.rows;
        let lengths = (can_trim && (!rows.is_empty() || !marks.is_empty() || !anchors.is_empty()))
            .then(|| Selection::line_lengths(grid).collect::<Vec<_>>());
        self.term.resize(size);
        let grid = self.term.grid();
        let trim = lengths.map_or((0, 0), |old| {
            let mut current = Selection::line_lengths(grid);
            let Some(first) = current.next() else {
                return (old.len(), 0);
            };
            let lost = old.len().saturating_sub(1 + current.count());
            let cells = old.get(lost).copied().unwrap_or(0).saturating_sub(first);
            (lost, cells)
        });
        if wrap && !anchors.is_empty() {
            let mut anchors = anchors.into_iter();
            pictures.placements.retain_mut(|p| {
                if p.alternate || p.row < 0 {
                    return true;
                }
                let Some(point) = anchors
                    .next()
                    .and_then(|s| s.after_trim(trim))
                    .and_then(|s| s.physical(grid))
                else {
                    return false;
                };
                p.col = point.first.0;
                p.row = point.first.1 as i32;
                true
            });
            pictures.collect();
        }
        for (mark, span) in marks {
            *mark.lock().unwrap() = span.after_trim(trim).and_then(|s| s.physical(grid));
        }
        for (reader, row) in self.readers.views.iter_mut().zip(rows) {
            let top = if wrap {
                row.after_trim(trim)
                    .and_then(|s| s.physical(grid))
                    .map_or(0, |s| s.first.1)
            } else {
                row.first.1
            };
            reader.extra = grid.history_size().saturating_sub(top);
        }
        self.readers.views.retain(|r| r.extra > 0);
        self.anchor_readers();
    }
}

impl TerminalPane {
    pub(super) fn view_offset(&self, inner: &TermInner) -> usize {
        inner.offset(&self.selection)
    }
}
