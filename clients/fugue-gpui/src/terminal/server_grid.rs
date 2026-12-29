//! The PTY is shared. Apply remote sizes in stream order, but only send our
//! own dimensions on a new layout or a real desktop interaction.
use super::*;
use std::collections::VecDeque;

type Size = fugue_protocol::PtySizePayload;

// TerminalView.viewDidUnhide restores the desktop grid for each newly
// visible split, even when another pane has keyboard focus. Keep this
// per workspace, independent of the shared PTY and any retiring cards.
#[derive(Default)]
pub(crate) struct PresentedGrids {
    panes: HashMap<Uuid, (std::sync::Weak<TerminalPane>, bool)>,
}

impl PresentedGrids {
    pub(crate) fn begin_frame(&mut self) {
        self.panes.retain(|_, (_, visible)| std::mem::take(visible));
    }

    pub(crate) fn hide(&mut self) {
        self.panes.clear();
    }

    pub(crate) fn reveal(&mut self, pane: &Arc<TerminalPane>, deferred: bool) -> bool {
        if pane.block_id.is_none() {
            return false;
        }
        if let Some((previous, visible)) = self.panes.get_mut(&pane.id) {
            if std::ptr::eq(previous.as_ptr(), Arc::as_ptr(pane)) {
                *visible = true;
                return false;
            }
        }
        // Preserve an existing presentation through a live resize. A new
        // view must wait for its own measured grid, never the old tab's.
        if deferred {
            return false;
        }
        self.panes.insert(pane.id, (Arc::downgrade(pane), true));
        true
    }
}

#[derive(Default)]
pub(super) struct Sizes {
    desktop: Option<Size>,
    pending: VecDeque<Size>,
    peer: bool,
    received_snapshot: bool,
}

impl Sizes {
    pub(super) fn local_changed(&mut self, size: Size) -> bool {
        self.desktop.replace(size) != Some(size)
    }

    fn request(&mut self, size: Size) {
        self.desktop = Some(size);
        // Older servers never send size acknowledgements.
        if self.pending.len() == 32 {
            self.pending.pop_front();
        }
        self.pending.push_back(size);
    }

    pub(super) fn snapshot(&mut self, grid: (u16, u16)) {
        // The initial snapshot predates any layout request from this
        // subscription. A recovery snapshot replaces missed BlockMeta frames,
        // including acknowledgements the server skipped for a lagging reader.
        if self.received_snapshot {
            self.pending.clear();
            // VT snapshots contain rows and columns only.
            self.peer = self.desktop.is_some_and(|own| (own.cols, own.rows) != grid);
        }
        self.received_snapshot = true;
    }

    pub(super) fn reported(&mut self, size: Size) {
        if let Some(i) = self.pending.iter().position(|s| *s == size) {
            self.pending.drain(..=i);
        }
        if self.pending.is_empty() {
            self.peer = self.desktop.is_some_and(|own| own != size);
        }
    }

    pub(super) fn pending_size(&self) -> Option<(u16, u16)> {
        self.pending.back().map(|s| (s.cols, s.rows))
    }

    pub(super) fn peer_controls(&self) -> bool {
        self.peer
    }

    fn needed(&self, measured: Option<Size>, interaction: bool) -> Option<Size> {
        match measured {
            Some(size) if Some(size) != self.desktop => Some(size),
            _ if interaction && self.peer && self.pending.is_empty() => self.desktop,
            _ => None,
        }
    }

    #[cfg(feature = "visual-tests")]
    pub(super) fn confirm_fixture_size(&mut self) -> Size {
        // A zoom and unzoom can enqueue A, B, A before the synthetic
        // server replies. One A acknowledges only the first request.
        let desktop = self.desktop.expect("the window requested a terminal size");
        while let Some(&size) = self.pending.front() {
            self.reported(size);
        }
        self.reported(desktop);
        desktop
    }
}

impl TerminalPane {
    /// Reclaim the last measured size before forwarding user input. A paint,
    /// passive pointer motion or VT response must never start a resize loop.
    pub(crate) fn claim_server_grid(&self) {
        if self.block_id.is_some() && !self.exit.finished() {
            self.request_server_grid(None, true);
        }
    }

    pub(super) fn remember_server_grid(&self, size: Size) {
        *self.view_grid.lock().unwrap() = Some(size);
    }

    pub(super) fn request_server_grid(&self, layout: Option<Size>, interaction: bool) {
        // Activation and the first keystroke can precede layout. Use this
        // window's measurement even if a different mirror last sent a size.
        let preferred = if let Some(size) = layout {
            self.remember_server_grid(size);
            Some(size)
        } else {
            *self.view_grid.lock().unwrap()
        };

        // Serialize the non-blocking enqueue and registration with BlockMeta
        // delivery so a fast acknowledgement cannot beat its request.
        let mut inner = self.inner.lock().unwrap();
        let Some(size) = inner.sizes.needed(preferred, interaction) else {
            return;
        };
        let sent = match self.backend.lock().unwrap().as_ref() {
            Some(Backend::Server {
                client, block_id, ..
            }) => client.send_pty_resize(block_id, size),
            _ => false,
        };
        if sent {
            let reflow = (inner.cols, inner.rows) != (size.cols, size.rows);
            inner.sizes.request(size);
            if !reflow {
                return;
            }
            drop(inner);
            self.cursor_activity
                .lock()
                .unwrap()
                .settle(std::time::Duration::from_millis(300));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::{Frame, FrameKind, PtyResizePayload};

    #[cfg(feature = "visual-tests")]
    #[test]
    fn fixture_acknowledges_repeated_desktop_sizes_before_the_next_peer_resize() {
        let mut sizes = Sizes::default();
        let full = test_grid(140, 46);
        for size in [full, test_grid(70, 46), full] {
            sizes.request(size);
        }
        assert_eq!(sizes.confirm_fixture_size(), full);
        assert_eq!(sizes.pending_size(), None);
        sizes.reported(test_grid(148, 58));
        assert!(sizes.peer_controls());
        assert_eq!(sizes.needed(None, true), Some(full));
    }

    #[test]
    fn large_grids_and_fractional_dpi_use_the_backing_pixel_cell() {
        assert_eq!(
            measured_grid(611.9, 213.2, (7.2, 15.2), 1.25),
            Size {
                cols: 611,
                rows: 213,
                cell_width: 9,
                cell_height: 19
            }
        );
        assert_eq!(
            measured_grid(8., 2., (10., 17.), 1.5),
            Size {
                cols: 8,
                rows: 2,
                cell_width: 15,
                cell_height: 26
            }
        );
        assert_eq!(
            measured_grid(0., 0., (0., 0.), 1.),
            Size {
                cols: 2,
                rows: 2,
                cell_width: 1,
                cell_height: 1
            }
        );
    }

    #[test]
    fn dpi_changes_are_acknowledged_separately_without_reflow_or_feedback() {
        let mut sizes = Sizes::default();
        let a = measured_grid(92., 32., (7., 14.), 1.);
        let b = measured_grid(92., 32., (7., 14.), 2.);
        sizes.request(a);
        assert_eq!(sizes.needed(Some(b), false), Some(b));
        sizes.request(b);
        sizes.reported(a);
        assert_eq!(sizes.pending, [b]);
        sizes.reported(b);
        assert!(sizes.pending.is_empty());
        assert_eq!(sizes.needed(Some(b), true), None);
        sizes.reported(a);
        assert!(sizes.peer_controls());
        assert_eq!(sizes.needed(Some(b), false), None);
        assert_eq!(sizes.needed(None, true), Some(b));
        assert_eq!(sizes.pending_size(), None);
        let mut local = Sizes::default();
        assert!(local.local_changed(a));
        assert!(!local.local_changed(a));
        assert!(local.local_changed(b));
    }

    #[test]
    fn earlier_reports_and_peer_interleaving_do_not_trigger_feedback() {
        let mut sizes = Sizes::default();
        sizes.request(test_grid(80, 25));
        sizes.request(test_grid(102, 40));
        sizes.reported(test_grid(80, 25));
        sizes.reported(test_grid(200, 70));
        assert_eq!(sizes.needed(None, true), None);
        sizes.reported(test_grid(102, 40));
        assert!(!sizes.peer_controls());
        sizes.reported(test_grid(200, 70));
        assert!(sizes.peer_controls());
        assert_eq!(sizes.needed(Some(test_grid(102, 40)), false), None);
        assert_eq!(sizes.needed(None, true), Some(test_grid(102, 40)));
        sizes.reported(test_grid(102, 40));
        assert!(!sizes.peer_controls());
    }

    #[test]
    fn latest_ack_can_coalesce_old_sizes_and_legacy_queue_is_bounded() {
        let mut sizes = Sizes::default();
        for cols in 80..200 {
            sizes.request(test_grid(cols, 26));
        }
        assert_eq!(sizes.pending.len(), 32);
        sizes.reported(test_grid(199, 26));
        assert!(sizes.pending.is_empty());
        sizes.reported(test_grid(90, 60));
        assert_eq!(
            sizes.needed(Some(test_grid(104, 28)), false),
            Some(test_grid(104, 28))
        );
        sizes.request(test_grid(104, 28));
        assert_eq!(sizes.needed(None, true), None);
        sizes.reported(test_grid(104, 28));
        assert_eq!(sizes.needed(None, true), None);
    }

    #[test]
    fn recovery_snapshot_replaces_dropped_resize_notifications_but_initial_does_not() {
        use fugue_protocol::{SnapshotBeginPayload, SnapshotFormat, SnapshotReadyPayload};
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.resize(120, 36);
        crate::remote::runtime().block_on(async {
            for (seq, cols, rows) in [(5, 88, 24), (7, 96, 48), (11, 120, 36)] {
                let begin = SnapshotBeginPayload {
                    block_id: "block:focus".into(),
                    stream_id: 1,
                    seq,
                    format: SnapshotFormat::Vt,
                    cols,
                    rows,
                    total_bytes: 3,
                    prompts: None,
                };
                let ready = SnapshotReadyPayload {
                    block_id: begin.block_id.clone(),
                    stream_id: 1,
                    seq,
                };
                for frame in [
                    Frame::json(FrameKind::SnapshotBegin, 1, &begin).unwrap(),
                    Frame::new(FrameKind::SnapshotChunk, 1, b"new".to_vec()),
                    Frame::json(FrameKind::SnapshotReady, 1, &ready).unwrap(),
                ] {
                    frame.write_to(&mut wire).await.unwrap();
                }
                tokio::time::timeout(std::time::Duration::from_secs(2), async {
                    loop {
                        {
                            let inner = pane.inner.lock().unwrap();
                            if (inner.cols, inner.rows) == (cols, rows) {
                                break;
                            }
                        }
                        tokio::task::yield_now().await;
                    }
                })
                .await
                .unwrap();
                let inner = pane.inner.lock().unwrap();
                assert_eq!(inner.sizes.peer_controls(), seq == 7);
                assert_eq!(inner.sizes.pending.is_empty(), seq != 5);
                if seq == 7 {
                    assert_eq!(inner.sizes.needed(None, true), Some(test_grid(120, 36)));
                    drop(inner);
                    pane.write_input(b"x");
                }
            }
        });
    }

    #[test]
    fn first_key_targets_the_receiving_windows_grid_before_it_repaints() {
        let (source, mut wire) = TerminalPane::fixture_focus();
        let mirror = source.mirror();
        source.resize(120, 36);
        source
            .inner
            .lock()
            .unwrap()
            .sizes
            .reported(test_grid(120, 36));
        mirror.resize(96, 48);
        source
            .inner
            .lock()
            .unwrap()
            .sizes
            .reported(test_grid(96, 48));

        // Input can arrive on activation before GPUI lays out that window again.
        source.write_input(b"x");
        source.resize(120, 36);
        mirror.write_input(b"y");
        mirror.resize(96, 48);
        crate::remote::runtime().block_on(async {
            let frames = [
                (FrameKind::SubscribeBlock, None),
                (FrameKind::PtyResize, Some(test_grid(120, 36))),
                (FrameKind::PtyResize, Some(test_grid(96, 48))),
                (FrameKind::PtyResize, Some(test_grid(120, 36))),
                (FrameKind::PtyInput, None),
                (FrameKind::PtyResize, Some(test_grid(96, 48))),
                (FrameKind::PtyInput, None),
            ];
            for (kind, size) in frames {
                let f = tokio::time::timeout(
                    std::time::Duration::from_secs(2),
                    Frame::read_from(&mut wire),
                )
                .await
                .unwrap()
                .unwrap()
                .unwrap();
                assert_eq!(f.kind, kind);
                if let Some(size) = size {
                    let resize: PtyResizePayload = serde_json::from_slice(&f.payload).unwrap();
                    assert_eq!((resize.cols, resize.rows), (size.cols, size.rows));
                    assert_eq!(
                        (resize.cell_width, resize.cell_height),
                        (size.cell_width, size.cell_height)
                    );
                }
            }
        });
    }

    #[test]
    fn activating_a_passively_resized_mirror_skips_the_previous_windows_size() {
        let (source, _wire) = peer_sized();
        let mirror = source.mirror();
        mirror.remember_server_grid(test_grid(84, 30));
        mirror.remember_server_grid(test_grid(88, 34));
        assert!(source.inner.lock().unwrap().sizes.pending.is_empty());
        let mut focus = TerminalFocus::default();
        assert!(focus.update(Some(mirror.clone())));
        mirror.write_input(b"a");
        mirror.resize(88, 34);
        assert_eq!(
            source.inner.lock().unwrap().sizes.pending,
            [test_grid(88, 34)]
        );
        assert!(focus.update(Some(source.clone())));
        source.write_input(b"b");
        assert_eq!(
            source.inner.lock().unwrap().sizes.pending,
            [test_grid(88, 34), test_grid(120, 36)]
        );
    }

    fn peer_sized() -> (Arc<TerminalPane>, tokio::io::DuplexStream) {
        let (pane, wire) = TerminalPane::fixture_focus();
        pane.resize(120, 36);
        {
            let mut inner = pane.inner.lock().unwrap();
            inner.sizes.reported(test_grid(120, 36));
            inner.sizes.reported(test_grid(96, 48));
        }
        (pane, wire)
    }

    #[test]
    fn restoring_a_split_reclaims_only_the_newly_visible_peer_grid() {
        let (left, mut a) = peer_sized();
        let (right, mut b) = peer_sized();
        let mut shown = PresentedGrids::default();
        let size = test_grid(120, 36);
        let frame = |shown: &mut PresentedGrids, split: bool, deferred: bool| {
            shown.begin_frame();
            for pane in [&left, &right].into_iter().take(if split { 2 } else { 1 }) {
                let revealed = shown.reveal(pane, deferred);
                if !deferred {
                    pane.resize_measured(size, revealed);
                }
            }
        };
        frame(&mut shown, true, false);
        for pane in [&left, &right] {
            let mut inner = pane.inner.lock().unwrap();
            assert_eq!(inner.sizes.pending, [size]);
            inner.sizes.reported(size);
            inner.sizes.reported(test_grid(74, 29));
        }
        // An ordinary repaint, then zoom and a deferred unzoom. The left
        // side has remained visible throughout and must not fight the peer.
        frame(&mut shown, true, false);
        frame(&mut shown, false, false);
        frame(&mut shown, true, true);
        for pane in [&left, &right] {
            assert!(pane.inner.lock().unwrap().sizes.pending.is_empty());
        }
        frame(&mut shown, true, false);
        frame(&mut shown, true, false);
        assert!(left.inner.lock().unwrap().sizes.pending.is_empty());
        assert_eq!(right.inner.lock().unwrap().sizes.pending, [size]);
        // Displaying the sibling must not send a key or DEC focus report.
        left.expect_input(&mut a, &[]);
        right.expect_input(&mut b, &[]);
    }

    #[test]
    fn hidden_or_replaced_view_reclaims_its_own_measurement_once() {
        let (source, _wire) = peer_sized();
        let mirror = source.mirror();
        let mut shown = PresentedGrids::default();
        assert!(shown.reveal(&source, false));
        assert!(!shown.reveal(&source, false));
        shown.begin_frame();
        assert!(!shown.reveal(&source, true));
        shown.begin_frame();
        assert!(!shown.reveal(&source, false));
        // A mirror has the same pane id but a different desktop viewport.
        assert!(shown.reveal(&mirror, false));
        let size = test_grid(87, 31);
        mirror.resize_measured(size, true);
        assert_eq!(source.inner.lock().unwrap().sizes.pending, [size]);
        shown.hide();
        assert!(!shown.reveal(&mirror, true));
        shown.begin_frame();
        assert!(shown.reveal(&mirror, false));
        mirror.resize_measured(size, true);
        assert_eq!(source.inner.lock().unwrap().sizes.pending, [size]);
    }

    #[test]
    fn focus_wheel_and_confirmed_paste_claim_once_but_passive_events_do_not() {
        let (pane, _wire) = peer_sized();
        let mut focus = TerminalFocus::default();
        let claim = || {
            let mut inner = pane.inner.lock().unwrap();
            assert_eq!(inner.sizes.pending, [test_grid(120, 36)]);
            inner.sizes.reported(test_grid(120, 36));
            inner.sizes.reported(test_grid(96, 48));
        };
        assert!(focus.update(Some(pane.clone())));
        claim();
        assert!(!focus.update(Some(pane.clone())));
        assert!(focus.update(None));
        pane.wheel(0., false, Default::default(), Default::default());
        pane.write_input(b"");
        assert!(!pane.paste("one\ntwo", false));
        assert!(pane.inner.lock().unwrap().sizes.pending.is_empty());
        pane.wheel(1., false, Default::default(), Default::default());
        claim();
        assert!(pane.paste("one\ntwo", true));
        claim();
    }

    #[test]
    fn only_first_desktop_input_queues_a_resize_and_it_precedes_input() {
        let (pane, mut wire) = peer_sized();
        let mirror = pane.mirror();
        for _ in 0..5 {
            pane.resize(120, 36);
        }
        assert!(pane.inner.lock().unwrap().sizes.pending.is_empty());
        mirror.write_input(b"x");
        pane.write_input(b"y");
        crate::remote::runtime().block_on(async {
            for expected in [
                FrameKind::SubscribeBlock,
                FrameKind::PtyResize,
                FrameKind::PtyResize,
                FrameKind::PtyInput,
                FrameKind::PtyInput,
            ] {
                let f = tokio::time::timeout(
                    std::time::Duration::from_secs(2),
                    Frame::read_from(&mut wire),
                )
                .await
                .unwrap()
                .unwrap()
                .unwrap();
                assert_eq!(f.kind, expected);
                if f.kind == FrameKind::PtyResize {
                    let r: PtyResizePayload = serde_json::from_slice(&f.payload).unwrap();
                    assert_eq!((r.cols, r.rows), (120, 36));
                }
            }
        });
    }
}
