//! A terminal owns keyboard focus only while it is the effective input target.
//! Mirrors share one PTY, so a late blur must not undo another view's focus.
use super::*;

#[derive(Default)]
pub struct TerminalFocus(Option<Arc<TerminalPane>>);

impl TerminalFocus {
    pub fn owns(&self, pane: &Arc<TerminalPane>) -> bool {
        self.0.as_ref().is_some_and(|p| Arc::ptr_eq(p, pane))
    }

    pub(crate) fn active(&self) -> bool {
        self.0.is_some()
    }

    #[cfg(any(test, feature = "visual-tests"))]
    pub(crate) fn sync_blink(
        &self,
        clock: &mut cursor::Blink,
        ms: u16,
        now: std::time::Instant,
    ) -> bool {
        self.sync_view_blink(clock, ms, now, None)
    }

    pub(crate) fn sync_view_blink(
        &self,
        clock: &mut cursor::Blink,
        ms: u16,
        now: std::time::Instant,
        viewport: Option<TerminalCanvasMetrics>,
    ) -> bool {
        if let Some(pane) = self.0.as_ref().filter(|_| ms != 0) {
            let inner = pane.inner.lock().unwrap();
            let offset = pane.view_offset(&inner);
            // A live VT cursor can be outside the local viewport. Park
            // immediately, including during the one-frame repaint grace.
            if viewport.is_none_or(|mut grid| {
                grid.project_cursor(&inner, offset);
                grid.cursor_in_view()
            }) {
                return clock.sync_vt(ms, &inner.term, offset, now);
            }
        }
        clock.park();
        false
    }

    pub fn update(&mut self, next: Option<Arc<TerminalPane>>) -> bool {
        if next.as_ref().map_or(self.0.is_none(), |p| self.owns(p)) {
            return false;
        }
        if let Some(old) = self.0.take() {
            old.focus_changed(false);
        }
        if let Some(pane) = &next {
            pane.focus_changed(true);
        }
        self.0 = next;
        true
    }
}

impl Drop for TerminalFocus {
    fn drop(&mut self) {
        self.update(None);
    }
}

impl TerminalPane {
    fn focus_changed(&self, gained: bool) {
        if gained {
            self.claim_server_grid();
        } else {
            self.clear_held_keys();
        }
        let report = {
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            if gained {
                inner.focused_views += 1;
            } else {
                inner.focused_views -= 1;
            }
            inner.focused_views == usize::from(gained)
                && inner.term.mode().contains(TermMode::FOCUS_IN_OUT)
        };
        // Focus reports are not typing. In particular they must not clear
        // an existing selection, jump to the prompt, or reset the wheel.
        if report && self.send_bytes(if gained { b"\x1b[I" } else { b"\x1b[O" }) && gained {
            self.cursor_activity
                .lock()
                .unwrap()
                .settle(std::time::Duration::from_millis(350));
        }
    }
}

#[cfg(any(test, feature = "visual-tests"))]
impl TerminalPane {
    pub(crate) fn fixture_focus() -> (Arc<Self>, tokio::io::DuplexStream) {
        let (client, wire) = tokio::io::duplex(65536);
        let (client, _) = FugueClient::from_async_stream(client, None, None);
        let block = serde_json::from_value(serde_json::json!({
            "block_id":"block:focus", "window_id":"window:test", "session_id":"session:test",
            "title":"", "program_name":"Codex", "cwd":"~", "cols":100, "rows":24,
            "cell_width":0, "cell_height":0, "pid":0, "foreground_group":0,
            "starting":false, "output_seq":0
        })).unwrap();
        let pane = Self::attach_server_block(client, &block).unwrap();
        (pane, wire)
    }
    #[cfg(feature = "visual-tests")]
    pub(crate) fn fixture_confirm_size(&self) {
        // The in-memory peer has no server event loop to acknowledge BlockMeta.
        let mut inner = self.inner.lock().unwrap();
        let size = inner.sizes.confirm_fixture_size();
        inner.resize_grid(size.cols, size.rows);
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }
    #[cfg(feature = "visual-tests")]
    pub(crate) fn fixture_grid_claim_pending(&self) -> bool {
        self.inner.lock().unwrap().sizes.pending_size().is_some()
    }
    pub(crate) fn fixture_peer_size(&self, cols: u16, rows: u16) {
        let mut inner = self.inner.lock().unwrap();
        inner.sizes.reported(test_grid(cols, rows));
        inner.resize_grid(cols, rows);
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }
    pub(crate) fn fixture_output(&self, bytes: &[u8]) {
        let mut inner = self.inner.lock().unwrap();
        let TermInner {
            term, processor, ..
        } = &mut *inner;
        processor.advance(term, bytes);
        inner.output_applied();
        self.dirty_rev.fetch_add(1, Ordering::Relaxed);
    }

    // Read actual PTY input frames up to a sentinel, including duplicates.
    #[track_caller]
    pub(crate) fn expect_input(&self, wire: &mut tokio::io::DuplexStream, expected: &[&[u8]]) {
        assert_eq!(self.take_inputs(wire), expected);
    }

    pub(crate) fn take_inputs(&self, wire: &mut tokio::io::DuplexStream) -> Vec<Vec<u8>> {
        use fugue_protocol::{Frame, FrameKind};
        assert!(self.send_bytes(b"end"));
        let mut inputs = Vec::new();
        crate::remote::runtime().block_on(async {
            loop {
                let frame = tokio::time::timeout(
                    std::time::Duration::from_secs(2),
                    Frame::read_from(&mut *wire),
                )
                .await
                .unwrap()
                .unwrap()
                .unwrap();
                if frame.kind != FrameKind::PtyInput {
                    continue;
                }
                assert_eq!(frame.stream_id, 1);
                if frame.payload.as_ref() == b"end" {
                    break;
                }
                inputs.push(frame.payload.to_vec());
            }
        });
        inputs
    }
}

#[test]
fn dec_focus_mode_is_opt_in_and_preserves_selection_history_and_mirrors() {
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let mut first = TerminalFocus::default();
    let mut second = TerminalFocus::default();
    first.update(Some(pane.clone()));
    first.update(None);
    pane.expect_input(&mut wire, &[]);
    pane.fixture_output(b"\x1b[?1004h");
    pane.fixture_output("one line\r\n".repeat(50).as_bytes());
    pane.scroll_to(4);
    pane.select_cells((0, 1), (2, 1));
    assert_eq!(pane.selected_text().as_deref(), Some("one"));
    assert!(first.update(Some(pane.clone())));
    assert!(!first.update(Some(pane.clone())));
    second.update(Some(pane.mirror()));
    first.update(None);
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    drop(second);
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    assert_eq!(pane.history().offset, 4);
    assert_eq!(pane.selected_text().as_deref(), Some("one"));
    first.update(Some(pane.clone()));
    pane.fixture_output(b"\x1b[?1004l");
    first.update(None);
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
}

#[test]
fn cursor_on_trailing_half_covers_both_columns() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output("xy界\x1b[1;4H".as_bytes());
    let (rows, cell, ..) = pane.snapshot_lines(FugueTheme::default_light(), Default::default());
    assert_eq!(cell, (2, 0));
    assert!(rows[0].cells[2].wide);
}
