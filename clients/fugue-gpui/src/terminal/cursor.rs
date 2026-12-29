//! Per-window blink timing and the cursor supplied by this VT frame.
use super::*;
use std::time::{Duration, Instant};

// A DEC alternate screen has its own cursor even at the same grid cell.
// Use the same identity for repaint grace and the blink clock.
type LiveCell = ((usize, usize), bool);

// PTYs can split a TUI repaint between DECTCEM hide and show. At the
// same live cell, allow one more paint for the show to arrive. Never
// substitute a cursor for a blink-off phase, history, IME or a moved cell.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Repaint {
    previous: Option<(LiveCell, Frame)>,
}

impl Repaint {
    pub(super) fn present(
        &mut self,
        cell: LiveCell,
        frame: Option<Frame>,
        eligible: bool,
    ) -> (Option<Frame>, bool) {
        let previous = self.previous.take();
        if eligible {
            if let Some(current) = frame {
                self.previous = Some((cell, current));
            } else if let Some((old, cached)) = previous {
                if cell == old {
                    return (Some(cached), true);
                }
            }
        }
        (frame, false)
    }
}

#[derive(Clone, Copy, Debug)]
pub(crate) struct Frame {
    pub style: VtCursor,
    pub color: Hsla,
    // Compare PTY cells when deciding whether to animate. Scrolling can
    // move the painted rectangle without the application moving its cursor.
    pub cell: (usize, usize),
}

/// Both the renderer and the IME anchor to the start of a wide character.
pub(super) fn grid_cell(term: &Term<TermEventProxy>) -> (usize, usize) {
    let grid = term.grid();
    let point = grid.cursor.point;
    let tail = grid[point].flags.contains(CellFlags::WIDE_CHAR_SPACER);
    (
        point.column.0.saturating_sub(usize::from(tail)),
        point.line.0.max(0) as usize,
    )
}

pub(super) fn visible(term: &Term<TermEventProxy>, offset: usize) -> Option<VtCursor> {
    let style = term.cursor_style();
    // A TUI can park its cursor above the final row. A history view
    // retains it until the row leaves the viewport, excluding overscan.
    let row = term.grid().cursor.point.line.0.max(0) as usize;
    (row.saturating_add(offset) < term.screen_lines()
        && term.mode().contains(TermMode::SHOW_CURSOR)
        && style.shape != CursorShape::Hidden)
        .then_some(style)
}

impl Frame {
    pub(super) fn read(
        term: &Term<TermEventProxy>,
        offset: usize,
        cell: (usize, usize),
        theme: &FugueTheme,
    ) -> Option<Self> {
        let style = visible(term, offset)?;
        // OSC 12 is scoped to the application. OSC 112 restores the theme
        // of each viewing window independently, including live mirrors.
        let color = term.colors()[NamedColor::Cursor].map_or(theme.cursor, |rgb| {
            resolve_ansi_color(AnsiColor::Spec(rgb), theme, true)
        });
        Some(Self { style, color, cell })
    }
}

#[derive(Default)]
pub(crate) struct Blink {
    interval: Option<Duration>,
    next: Option<Instant>,
    hidden: bool,
    last_live: Option<LiveCell>,
}

impl Blink {
    pub fn hidden(&self) -> bool {
        self.hidden
    }

    // Match Repaint's one-frame grace even during the dark phase. A split
    // DECTCEM pair must neither reveal the cursor nor restart its deadline.
    pub(super) fn sync_vt(
        &mut self,
        ms: u16,
        term: &Term<TermEventProxy>,
        offset: usize,
        now: Instant,
    ) -> bool {
        let blinking = visible(term, offset).is_some_and(|style| style.blinking);
        let live =
            (offset == 0).then(|| (grid_cell(term), term.mode().contains(TermMode::ALT_SCREEN)));
        let previous = self.last_live.take();
        if ms != 0
            && self
                .interval
                .is_some_and(|interval| interval == Self::period(ms))
            && previous.is_some()
            && previous == live
            && !term.mode().contains(TermMode::SHOW_CURSOR)
            && term.cursor_style().blinking
            && term.cursor_style().shape != CursorShape::Hidden
        {
            return true;
        }
        self.sync(ms, blinking, now);
        if blinking && ms != 0 {
            self.last_live = live;
        }
        false
    }

    fn period(ms: u16) -> Duration {
        Duration::from_millis(ms.into()).max(Duration::from_secs_f64(1. / 120.))
    }

    pub fn sync(&mut self, ms: u16, eligible: bool, now: Instant) {
        self.last_live = None;
        let interval = (eligible && ms != 0).then(|| Self::period(ms));
        if interval != self.interval {
            self.interval = interval;
            self.restart(now);
        }
    }

    // A preedit may start and finish between two renders. Discard both
    // the old deadline and the split-repaint grace as soon as it starts.
    pub(crate) fn park(&mut self) {
        *self = Self::default();
    }

    pub fn restart(&mut self, now: Instant) {
        self.last_live = None;
        self.hidden = false;
        self.next = self.interval.map(|interval| now + interval);
    }

    // The terminal revision poll can sleep up to 16ms. Only shorten it for
    // an upcoming blink. A long pause must not replay missed transitions.
    pub fn tick(&mut self, now: Instant) -> bool {
        let (Some(next), Some(interval)) = (self.next, self.interval) else {
            return false;
        };
        if now < next {
            return false;
        }
        self.hidden = !self.hidden;
        // Keep normal scheduling jitter from accumulating, but don't flash
        // the newly painted phase for only a frame after a long UI stall.
        let tolerance = interval / 10;
        self.next = Some(if now - next > tolerance { now } else { next } + interval);
        true
    }

    pub fn poll_delay(&self, now: Instant) -> Duration {
        let normal = Duration::from_millis(16);
        self.next.map_or(normal, |next| {
            next.saturating_duration_since(now)
                .clamp(Duration::from_millis(1), normal)
        })
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn armed(&self) -> bool {
        self.next.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn program_color_survives_shape_and_theme_changes_until_reset() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let sample = |theme: &FugueTheme| pane.snapshot_lines(theme, Default::default()).2;
        let light = FugueTheme::default_light();
        let dark = FugueTheme::default_dark();
        assert_eq!(sample(light).unwrap().color, light.cursor);
        pane.fixture_output(b"\x1b]12;#12abef\x07\x1b[2 q");
        let expected: Hsla = rgb(0x12abef).into();
        assert_eq!(sample(light).unwrap().color, expected);
        assert_eq!(sample(dark).unwrap().color, expected);
        pane.fixture_output(b"\x1b[?25l");
        assert!(sample(light).is_none());
        pane.fixture_output(b"\x1b[?25h\x1b[5 q");
        assert_eq!(sample(dark).unwrap().color, expected);
        pane.fixture_output(b"\x1b]112\x1b\\");
        assert_eq!(sample(light).unwrap().color, light.cursor);
        assert_eq!(sample(dark).unwrap().color, dark.cursor);
    }

    #[test]
    fn split_repaints_bridge_one_paint_only_at_the_live_cell() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let sample = || {
            pane.snapshot_lines(FugueTheme::default_light(), Default::default())
                .2
        };
        let mut paint = Repaint::default();
        let cell = ((3, 4), false);
        for (next, live, bridge) in [
            (cell, true, true),
            (((4, 4), false), true, false),
            (((3, 5), false), true, false),
            (((3, 4), true), true, false),
            (cell, false, false),
        ] {
            pane.fixture_output(b"\x1b[?25h");
            assert!(paint.present(cell, sample(), true).0.is_some());
            pane.fixture_output(b"\x1b[?25l");
            let (shown, redraw) = paint.present(next, sample(), live);
            assert_eq!((shown.is_some(), redraw), (bridge, bridge));
            assert!(paint.present(next, sample(), live).0.is_none());
        }
    }

    #[test]
    fn alternate_screen_hide_does_not_reuse_the_shell_cursor_at_the_same_cell() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let sample = || {
            let mut paint = PaintData::default();
            let (_, cell, frame, ..) = pane.snapshot_with_search(
                FugueTheme::default_light(), Default::default(), None, false, Some(&mut paint),
            );
            ((cell, paint.alternate_screen), frame, paint.live)
        };
        let mut cache = Repaint::default();
        pane.fixture_output(b"\x1b[3;8H\x1b[?25h\x1b[6 q");
        let (shell, frame, live) = sample();
        assert_eq!(shell, ((7, 2), false));
        assert!(cache.present(shell, frame, live).0.is_some());
        pane.fixture_output(b"\x1b[?1049h\x1b[3;8H\x1b[?25l");
        let (tui, frame, live) = sample();
        assert_eq!(tui, ((7, 2), true));
        let (shown, redraw) = cache.present(tui, frame, live);
        assert!(shown.is_none() && !redraw);
        pane.fixture_output(b"\x1b[?25h\x1b[4 q");
        let (tui, frame, live) = sample();
        assert!(cache.present(tui, frame, live).0.is_some());
        pane.fixture_output(b"\x1b[?1049l\x1b[3;8H\x1b[?25l");
        let (restored, frame, live) = sample();
        assert_eq!(restored, shell);
        let (shown, redraw) = cache.present(restored, frame, live);
        assert!(shown.is_none() && !redraw);
    }

    fn blinking(focus: &TerminalFocus) -> bool {
        let mut clock = Blink::default();
        focus.sync_blink(&mut clock, 500, Instant::now());
        clock.next.is_some()
    }

    #[test]
    fn split_hide_show_keeps_both_phases_and_the_original_deadline() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut focus = TerminalFocus::default();
        focus.update(Some(pane.clone()));
        let mut clock = Blink::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        for (time, hidden) in [(0, false), (500, true)] {
            pane.fixture_output(b"[1 q[?25h");
            assert!(!focus.sync_blink(&mut clock, 500, at(time)));
            for dt in [50, 150, 250, 350, 450] {
                pane.fixture_output(b"[?25l");
                assert!(focus.sync_blink(&mut clock, 500, at(time + dt)));
                assert_eq!(clock.hidden(), hidden);
                pane.fixture_output(b"[?25h");
                assert!(!focus.sync_blink(&mut clock, 500, at(time + dt + 10)));
                assert_eq!(clock.hidden(), hidden);
            }
            assert!(!clock.tick(at(time + 499)));
            assert!(clock.tick(at(time + 500)));
            assert_ne!(clock.hidden(), hidden);
        }
    }

    #[test]
    fn grace_ends_on_second_paint_motion_mode_change_input_or_blur() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut focus = TerminalFocus::default();
        focus.update(Some(pane.clone()));
        let mut clock = Blink::default();
        let now = Instant::now();
        for (seq, grace) in [
            ("[?25l", true),
            ("[?25l[C", false),
            ("[?25l[2 q", false),
        ] {
            pane.fixture_output(b"[1 q[?25h");
            focus.sync_blink(&mut clock, 500, now);
            pane.fixture_output(seq.as_bytes());
            assert_eq!(focus.sync_blink(&mut clock, 500, now), grace);
            assert!(!focus.sync_blink(&mut clock, 500, now));
            assert!(clock.next.is_none());
        }
        for reset in 0..3 {
            pane.fixture_output(b"[1 q[?25h");
            focus.sync_blink(&mut clock, 500, now);
            pane.fixture_output(b"[?25l");
            match reset {
                0 => clock.restart(now),
                1 => {
                    focus.sync_blink(&mut clock, 0, now);
                }
                _ => {
                    focus.update(None);
                }
            }
            assert!(!focus.sync_blink(&mut clock, 500, now));
            assert!(clock.next.is_none());
        }
    }

    #[test]
    fn cropped_peer_cursor_parks_and_reappears_with_a_full_visible_interval() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let mut focus = TerminalFocus::default();
        focus.update(Some(pane.clone()));
        pane.resize(80, 24);
        pane.fixture_peer_size(80, 24);
        pane.fixture_peer_size(120, 36);
        let grid = TerminalCanvasMetrics { cols: 80, rows: 24, ..Default::default() };
        let mut clock = Blink::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        let sync = |clock: &mut Blink, ms| {
            assert!(!focus.sync_view_blink(clock, 500, at(ms), Some(grid)));
        };
        // With a pinned bottom edge the first visible row is VT row 13.
        pane.fixture_output(b"\x1b[?25h\x1b[5 q\x1b[13;80H");
        sync(&mut clock, 0);
        assert!(pane.ime_grid(grid).cursor_in_view());
        assert!(clock.tick(at(500)) && clock.hidden());
        pane.fixture_output(b"\x1b[12;80H");
        sync(&mut clock, 520);
        assert!(!pane.ime_grid(grid).cursor_in_view());
        assert!(!clock.hidden() && clock.next.is_none());
        pane.fixture_output(b"\x1b[13;81H");
        sync(&mut clock, 610);
        assert!(!pane.ime_grid(grid).cursor_in_view());
        assert!(clock.next.is_none());
        pane.fixture_output(b"\x1b[13;80H");
        sync(&mut clock, 900);
        assert!(pane.ime_grid(grid).cursor_in_view());
        assert!(!clock.hidden() && !clock.tick(at(1399)));
        assert!(clock.tick(at(1400)) && clock.hidden());
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn visible_blinking_cursor_requires_live_vt_and_blink_mode() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut focus = super::super::focus::TerminalFocus::default();
        assert!(!blinking(&focus));
        focus.update(Some(pane.clone()));
        for (seq, expected) in [
            ("\x1b[1 q", true),
            ("\x1b[?25l", false),
            ("\x1b[?25h", true),
            ("\x1b[2 q", false),
            ("\x1b[?12h", true),
            ("\x1b[?12l", false),
            ("\x1b[5 q", true),
        ] {
            pane.fixture_output(seq.as_bytes());
            assert_eq!(blinking(&focus), expected, "{seq:?}");
        }
        let inner = pane.inner.lock().unwrap();
        assert!(visible(&inner.term, 1).is_some());
        assert!(visible(&inner.term, inner.term.screen_lines()).is_none());
    }

    #[test]
    fn history_tracks_the_cursor_until_its_row_leaves_each_view() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mirror = pane.mirror();
        pane.fixture_output(&b"history\r\n".repeat(100));
        pane.fixture_output(b"\x1b[2J\x1b[3;8H\x1b[?25h\x1b[1 q");
        let mut focus = super::super::focus::TerminalFocus::default();
        focus.update(Some(mirror.clone()));
        let rows = pane.history().visible;
        for offset in [0, 1, rows - 3, rows - 2, rows, 1, 0] {
            mirror.scroll_to(offset);
            let (_, pos, frame, ..) =
                mirror.snapshot_lines(FugueTheme::default_light(), Default::default());
            assert_eq!(pos, (7, 2 + offset));
            assert_eq!(frame.is_some(), pos.1 < rows);
            assert_eq!(blinking(&focus), frame.is_some());
            if let Some(frame) = frame {
                assert_eq!(frame.cell, (7, 2));
            }
            assert_eq!(pane.history().offset, 0);
        }
        mirror.scroll_to(1);
        pane.fixture_output(b"\x1b[?25l");
        assert!(!blinking(&focus));
        pane.fixture_output(b"\x1b[?25h\x1b[2 q");
        assert!(!blinking(&focus));
        assert!(mirror
            .snapshot_lines(FugueTheme::default_light(), Default::default())
            .2
            .is_some());
    }

    #[test]
    fn wide_tail_matches_the_ime_anchor_while_reading_history() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        pane.fixture_output(&b"row\r\n".repeat(60));
        pane.fixture_output("\x1b[3;8H界\x1b[3;9H".as_bytes());
        pane.scroll_to(1);
        let (_, pos, frame, ..) =
            pane.snapshot_lines(FugueTheme::default_light(), Default::default());
        assert_eq!(pos, (7, 3));
        assert_eq!(frame.unwrap().cell, (7, 2));
    }

    #[test]
    fn composition_parks_immediately_even_if_cancelled_before_the_next_frame() {
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        for phase in [0, 1] {
            let mut clock = Blink::default();
            clock.sync(500, true, start);
            if phase == 1 {
                assert!(clock.tick(at(500)) && clock.hidden());
            }
            clock.last_live = Some(((4, 7), false));
            clock.park();
            assert!(!clock.hidden() && clock.last_live.is_none());
            assert!(!clock.tick(at(1000)));
            clock.restart(at(1001));
            assert!(clock.next.is_none());
            clock.sync(500, true, at(1010));
            assert!(!clock.tick(at(1509)) && !clock.hidden());
            assert!(clock.tick(at(1510)) && clock.hidden());
        }
    }

    #[test]
    fn redraws_do_not_restart_blink_and_resuming_starts_visible() {
        let mut blink = Blink::default();
        let start = Instant::now();
        let at = |ms| start + Duration::from_millis(ms);
        blink.sync(500, true, start);
        blink.sync(500, true, at(490));
        assert!(!blink.tick(at(499)));
        assert!(blink.tick(at(500)) && blink.hidden());
        blink.sync(500, false, at(510));
        assert!(!blink.hidden() && !blink.tick(at(2500)));
        blink.sync(500, true, at(2500));
        assert!(!blink.tick(at(2999)));
        assert!(blink.tick(at(3000)));
        blink.restart(at(3010));
        assert!(!blink.hidden() && !blink.tick(at(3509)));
        assert!(blink.tick(at(3510)));
        blink.sync(0, true, at(3520));
        assert!(!blink.hidden() && !blink.tick(at(6000)));
    }

    #[test]
    fn late_frames_do_not_compress_the_next_phase_or_accumulate_jitter() {
        for ms in [250u16, 500, 750, 650] {
            let mut blink = Blink::default();
            let start = Instant::now();
            let interval = Duration::from_millis(ms.into());
            let jitter = Duration::from_millis(8);
            blink.sync(ms, true, start);
            assert!(blink.tick(start + interval + jitter));
            assert!(blink.tick(start + 2 * interval));
            let late = start + 4 * interval - jitter;
            assert!(blink.tick(late) && blink.hidden());
            assert!(!blink.tick(late + interval - jitter));
            assert!(blink.tick(late + interval) && !blink.hidden());
        }
    }

    #[test]
    fn custom_intervals_use_the_macos_floor_without_replaying_stalls() {
        let mut blink = Blink::default();
        let start = Instant::now();
        blink.sync(1, true, start);
        assert_eq!(blink.poll_delay(start), Duration::from_secs_f64(1. / 120.));
        assert!(blink.tick(start + Duration::from_millis(10)));
        assert!(blink.tick(start + Duration::from_secs(1)));
        assert!(!blink.tick(start + Duration::from_secs(1)));
        blink.sync(650, true, start);
        assert_eq!(blink.poll_delay(start), Duration::from_millis(16));
        assert_eq!(
            blink.poll_delay(start + Duration::from_millis(645)),
            Duration::from_millis(5)
        );
    }

    #[test]
    fn normal_blink_is_default_but_explicit_off_is_preserved() {
        use crate::config::FuguePreferences;
        assert_eq!(FuguePreferences::default().blink_ms, 500);
        let prefs: FuguePreferences = serde_json::from_str(r#"{"blink_ms":0}"#).unwrap();
        assert_eq!(prefs.blink_ms, 0);
    }
}
