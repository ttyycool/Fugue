use super::*;

fn first_row(p: &TerminalPane) -> String {
    let (rows, ..) = p.snapshot_lines(FugueTheme::default_light(), Default::default());
    rows[0]
        .cells
        .iter()
        .map(|c| c.ch)
        .collect::<String>()
        .trim_end()
        .to_owned()
}

fn lines(p: &TerminalPane, start: usize, count: usize) {
    let text = (start..start + count)
        .map(|i| format!("log-{i:04} https://example.test/{i}\r\n"))
        .collect::<String>();
    p.fixture_output(text.as_bytes());
}

#[test]
fn drag_uses_the_current_partial_row_before_paint_and_preserves_it_during_autoscroll() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    lines(&pane, 0, 100);
    let peer = pane.mirror();
    let row = first_row(&pane);
    // The last paint is still at the live edge. A quarter-line scroll
    // places the same row under the midpoint of the first cell.
    let grid = TerminalCanvasMetrics {
        cell_w: 10., line_h: 20., cols: 80, rows: 24,
        ..Default::default()
    };
    let point = gpui::point(px(75.), px(10.));
    pane.wheel(0.25, true, Default::default(), Default::default());
    let initial = |fraction| TerminalCanvasMetrics { fraction, ..grid }.cell_at(5., 10.);
    pane.start_selection(3, initial);
    assert_eq!(pane.selected_text().as_deref(), Some(row.as_str()));
    let anchor = pane.start_selection(1, initial);
    assert!(pane.selected_text().is_none());
    assert!(pane.extend_selection_at(&anchor, grid, point, 1, false, 0));
    assert_eq!(pane.selected_text().as_deref(), Some(&row[..8]));
    lines(&pane, 100, 3);
    let before = pane.history().offset;
    assert!(pane.extend_selection_at(&anchor, grid, point, 1, false, 2));
    assert_eq!(pane.history().offset, before + 2);
    assert_eq!(pane.history().fraction, 0.75);
    assert!(pane.extend_selection_at(&anchor, grid, point, 1, false, -100));
    assert_eq!(pane.history().offset, 0);
    assert_eq!(pane.history().fraction, 0.);
    assert_eq!(peer.history().offset, 0);
    assert!(peer.selected_text().is_none());
}

#[test]
fn output_preserves_each_reader_and_input_resumes_only_that_view() {
    let (source, mut wire) = TerminalPane::fixture_focus();
    let one = source.mirror();
    let two = one.mirror();
    lines(&source, 0, 100);
    one.scroll_to(12);
    two.scroll_to(30);
    let a = first_row(&one);
    let b = first_row(&two);
    assert_ne!(a, b);
    let link = one.link_at((14, 0)).unwrap();
    lines(&source, 100, 15);
    assert_eq!(first_row(&one), a);
    assert_eq!(first_row(&two), b);
    assert_eq!(one.link_at((14, 0)).unwrap(), link);
    one.select_cells((0, 0), (7, 0));
    assert_eq!(one.selected_text().unwrap(), &a[..8]);
    assert_eq!(source.history().offset, 0);
    one.write_input(b"resume");
    source.expect_input(&mut wire, &[b"resume"]);
    assert_eq!(one.history().offset, 0);
    assert_eq!(first_row(&one), first_row(&source));
    assert_eq!(first_row(&two), b);
    source.scroll_to(4);
    let live = first_row(&source);
    lines(&source, 115, 4);
    assert_eq!(first_row(&source), live);
    assert_eq!(first_row(&two), b);
    assert_eq!(one.history().offset, 0);
}

#[test]
fn full_scrollback_eviction_pins_oldest_and_keeps_other_readers() {
    let (source, _wire) = TerminalPane::fixture_focus();
    source
        .inner
        .lock()
        .unwrap()
        .term
        .grid_mut()
        .update_history(40);
    lines(&source, 0, 100);
    let one = source.mirror();
    let two = one.mirror();
    one.scroll_to(10);
    two.scroll_to(39);
    let first = first_row(&one);
    one.select_cells((0, 0), (7, 0));
    two.select_cells((0, 0), (7, 0));
    lines(&source, 100, 8);
    assert_eq!(one.selected_text().as_deref(), Some(&first[..8]));
    assert!(
        two.selected_text().is_none(),
        "the selected row left the buffer"
    );
    assert_eq!(source.history().range, 40);
    assert_eq!(one.history().offset, 18);
    assert_eq!(first_row(&one), first);
    assert_eq!(two.history().offset, 40);
    assert_eq!(source.history().offset, 0);
    one.scroll_to(0);
    assert_eq!(two.history().offset, 40);
    lines(&source, 108, 45);
    assert_eq!(two.history().offset, 40);
    assert_ne!(first_row(&two), first);
}

#[test]
fn search_alt_screen_clear_and_refill_do_not_restore_stale_offsets() {
    let (p, _wire) = TerminalPane::fixture_focus();
    let reader = p.mirror();
    lines(&p, 0, 70);
    p.scroll_to(11);
    reader.scroll_to(25);
    let top = first_row(&p);
    reader.reveal(&reader.search("log-0003"));
    let found = first_row(&reader);
    assert!(found.starts_with("log-0003"));
    assert_eq!(first_row(&p), top);
    p.fixture_output(b"\x1b[?1049h\x1b[Happ");
    assert_eq!(reader.history().offset, 0);
    p.fixture_output(b"\x1b[?1049l");
    lines(&p, 70, 3);
    assert_eq!(first_row(&reader), found);
    assert_eq!(first_row(&p), top);
    p.fixture_output(b"\x1b[3J");
    lines(&p, 73, 80);
    assert_eq!(reader.history().offset, 0);
    p.scroll_to(9);
    assert_eq!(reader.history().offset, 0);
    assert_eq!(p.presentation_view().history().offset, 9);
    assert_eq!(reader.presentation_view().history().offset, 0);
}

#[test]
fn taller_shared_grid_preserves_other_reader_when_nearest_reaches_bottom() {
    let (p, _wire) = TerminalPane::fixture_focus();
    let reader = p.mirror();
    lines(&p, 0, 100);
    p.scroll_to(2);
    reader.scroll_to(30);
    let first = first_row(&reader);
    p.inner.lock().unwrap().resize_grid(100, 35);
    assert_eq!(p.history().offset, 0);
    assert_eq!(first_row(&reader), first);
    assert_eq!(reader.history().offset, 19);
}

#[test]
fn eviction_moves_a_reader_selection_only_when_output_becomes_visible() {
    let (p, _wire) = TerminalPane::fixture_focus();
    p.inner.lock().unwrap().term.grid_mut().update_history(40);
    lines(&p, 0, 100);
    let reader = p.mirror();
    reader.scroll_to(40);
    reader.select_cells((0, 4), (7, 4));
    let expected = reader.selected_text().unwrap();
    p.fixture_output(b"\x1b[?2026h");
    lines(&p, 100, 3);
    assert_eq!(reader.selected_text(), Some(expected.clone()));
    p.refresh_revision(std::time::Instant::now() + std::time::Duration::from_secs(1));
    assert_eq!(reader.selected_text(), Some(expected));
    lines(&p, 103, 3);
    assert!(reader.selected_text().is_none());
}

#[test]
fn mirror_reflow_preserves_the_selected_logical_text() {
    let (p, _wire) = TerminalPane::fixture_focus();
    lines(&p, 0, 80);
    let reader = p.mirror();
    reader.scroll_to(28);
    let first = first_row(&reader);
    reader.select_cells((0, 0), (7, 0));
    p.inner.lock().unwrap().resize_grid(24, 24);
    assert!(first_row(&reader).starts_with(&first[..8]));
    assert_eq!(reader.selected_text().as_deref(), Some(&first[..8]));
    assert_eq!(p.history().offset, 0);
}

#[test]
fn independent_live_selections_and_drag_origin_survive_grid_reflow() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output(b"0123456789 abcdefghij 0123456789 abcdefghij\r\none\r\n");
    pane.fixture_output("0123456789 abcdefghij 0123456789 界面e\u{301} ready\r\nlast".as_bytes());
    let mirror = pane.mirror();
    pane.select_cells((0, 1), (2, 1));
    mirror.select_cells((33, 2), (37, 2));
    let anchor = mirror.selection_anchor((33, 2), 1);
    let departing = mirror.presentation_view();
    for cols in [24, 48, 32, 100] {
        pane.inner.lock().unwrap().resize_grid(cols, 24);
        assert_eq!(pane.selected_text().as_deref(), Some("one"));
        assert_eq!(mirror.selected_text().as_deref(), Some("界面e\u{301}"));
        assert_eq!(departing.selected_text(), mirror.selected_text());
        assert_eq!((pane.history().offset, mirror.history().offset), (0, 0));
    }
    assert!(mirror.extend_selection(&anchor, (43, 2), 1, false));
    assert_eq!(
        mirror.selected_text().as_deref(),
        Some("界面e\u{301} ready")
    );
}

#[test]
fn evicting_history_tracks_live_mirrors_and_retires_a_deleted_drag() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.inner
        .lock()
        .unwrap()
        .term
        .grid_mut()
        .update_history(40);
    lines(&pane, 0, 100);
    let mirror = pane.mirror();
    let anchor = mirror.selection_anchor((0, 3), 1);
    assert!(mirror.extend_selection(&anchor, (7, 3), 1, false));
    let selected = mirror.selected_text().unwrap();
    lines(&pane, 100, 3);
    assert_eq!(mirror.history().offset, 0);
    assert_eq!(mirror.selected_text().as_deref(), Some(selected.as_str()));
    assert!(mirror.extend_selection(&anchor, (7, 0), 1, false));
    assert_eq!(mirror.selected_text().unwrap(), selected);
    lines(&pane, 103, 26);
    lines(&pane, 129, 16);
    assert!(!anchor.valid());
    assert!(!mirror.extend_selection(&anchor, (7, 1), 1, false));
    assert!(mirror.selected_text().is_none());
}

#[test]
fn full_buffer_narrowing_preserves_surviving_lines_and_drops_evicted_ones() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.inner
        .lock()
        .unwrap()
        .term
        .grid_mut()
        .update_history(40);
    lines(&pane, 0, 100);
    let old = pane.mirror();
    old.scroll_to(40);
    old.select_cells((0, 0), (7, 0));
    let mirror = pane.mirror();
    mirror.select_cells((0, 12), (7, 12));
    let expected = mirror.selected_text().unwrap();
    let pinned = pane.mirror();
    pinned.scroll_to(4);
    let top = first_row(&pinned);
    pane.inner.lock().unwrap().resize_grid(21, 24);
    assert_eq!(mirror.selected_text().unwrap(), expected);
    assert!(old.selected_text().is_none());
    assert_eq!(old.history().offset, 40);
    assert!(first_row(&pinned).starts_with(&top[..8]));
    assert_eq!(mirror.history().offset, 0);
}

#[test]
fn a_selection_cannot_leak_into_another_screen_or_a_reset_grid() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    let mirror = pane.mirror();
    pane.fixture_output(b"shell");
    let anchor = mirror.selection_anchor((0, 0), 1);
    mirror.select_cells((0, 0), (4, 0));
    pane.fixture_output(b"\x1b[?1049h\x1b[Hagent");
    assert!(!anchor.valid());
    assert!(mirror.selected_text().is_none());
    mirror.select_cells((0, 0), (4, 0));
    assert_eq!(mirror.selected_text().as_deref(), Some("agent"));
    pane.fixture_output(b"\x1b[?1049l");
    assert!(mirror.selected_text().is_none());
    mirror.select_all();
    assert_eq!(mirror.selected_text().as_deref(), Some("shell"));
    pane.reset_terminal();
    assert!(mirror.selected_text().is_none());
}
