use super::*;

#[derive(Clone, Copy, Debug, Default)]
pub struct History {
    /// Rows before the bottom viewport, and distance above it.
    pub range: usize,
    pub offset: usize,
    pub visible: usize,
    pub fraction: f32,
}
impl History {
    pub fn position(self) -> f32 {
        if self.range == 0 {
            return 1.;
        }
        ((self.range - self.offset) as f32 + self.fraction) / self.range as f32
    }
    pub fn page(self, up: bool) -> usize {
        let step = self.visible.saturating_sub(1).max(1);
        if up {
            self.offset.saturating_add(step).min(self.range)
        } else {
            self.offset.saturating_sub(step)
        }
    }
}

#[derive(Clone, Copy, Default, PartialEq)]
enum Mode {
    #[default]
    Lines,
    Smooth,
    Mouse,
    Arrows,
}

#[derive(Default)]
pub(super) struct Wheel {
    mode: Mode,
    fraction: f64,
    remainder: f64,
}
impl Wheel {
    fn advance(&mut self, mode: Mode, current: History, lines: f64) -> i32 {
        if mode != self.mode {
            *self = Self {
                mode,
                ..Default::default()
            };
        }
        if !lines.is_finite() {
            return 0;
        }
        if mode == Mode::Smooth {
            let target =
                (current.offset as f64 - self.fraction + lines).clamp(0., current.range as f64);
            let resolved = if (target - target.round()).abs() < 0.000001 {
                target.round()
            } else {
                target
            };
            self.fraction = resolved.ceil() - resolved;
            resolved.ceil() as i32 - current.offset as i32
        } else {
            self.remainder += lines;
            let whole = self.remainder.trunc();
            self.remainder -= whole;
            whole as i32
        }
    }
}

fn program_scroll(mode: TermMode) -> Option<Mode> {
    if mode.intersects(TermMode::MOUSE_MODE) {
        Some(Mode::Mouse)
    } else if mode.contains(TermMode::ALT_SCREEN | TermMode::ALTERNATE_SCROLL) {
        Some(Mode::Arrows)
    } else {
        None
    }
}

fn wheel_bytes(
    mode: TermMode,
    keyboard: keyboard::protocol::Mode,
    up: bool,
    (x, y): (usize, usize),
    ctrl: bool,
    alt: bool,
) -> Vec<u8> {
    if !mode.intersects(TermMode::MOUSE_MODE) {
        return keyboard::wheel_arrow(keyboard, mode.contains(TermMode::APP_CURSOR), up);
    }
    let button = 64 + u8::from(!up) + u8::from(ctrl) * 16 + u8::from(alt) * 8;
    mouse_bytes(mode, button, (x, y), false)
}

pub(super) fn mouse_bytes(
    mode: TermMode,
    button: u8,
    (x, y): (usize, usize),
    release: bool,
) -> Vec<u8> {
    if mode.contains(TermMode::SGR_MOUSE) {
        let suffix = if release { 'm' } else { 'M' };
        return format!("\x1b[<{button};{};{}{suffix}", x + 1, y + 1).into_bytes();
    }
    let button = if release { (button & !3) | 3 } else { button };
    let utf8 = mode.contains(TermMode::UTF8_MOUSE);
    if x.max(y) >= if utf8 { 2015 } else { 223 } {
        return vec![];
    }
    let mut data = vec![27, b'[', b'M', button + 32];
    for v in [x, y] {
        if utf8 {
            data.extend_from_slice(
                char::from_u32((v + 33) as u32)
                    .unwrap()
                    .encode_utf8(&mut [0; 4])
                    .as_bytes(),
            );
        } else {
            data.push((v + 33) as u8);
        }
    }
    data
}

impl TerminalPane {
    pub(super) fn clear_fraction(&self) {
        self.wheel.lock().unwrap().fraction = 0.;
    }
    pub fn reset_wheel(&self) {
        *self.wheel.lock().unwrap() = Wheel::default();
    }
    pub(super) fn history_locked(&self, inner: &TermInner) -> History {
        let term = &inner.term;
        let range = term.grid().history_size();
        let offset = self.view_offset(inner);
        History {
            range,
            offset,
            visible: term.screen_lines(),
            // A reset, replacement snapshot or program takeover can remove
            // the anchor without a wheel event. Drop its fractional offset
            // before a subsequent gesture can reuse it.
            fraction: if offset == 0 || program_scroll(*term.mode()).is_some() {
                self.clear_fraction();
                0.
            } else {
                self.wheel.lock().unwrap().fraction as f32
            },
        }
    }
    pub fn history(&self) -> History {
        self.history_locked(&self.inner.lock().unwrap())
    }
    /// Composition is local until committed. Reveal the live cursor without
    /// sending marked text or changing a mirror's selection and scroll position.
    pub(crate) fn begin_preedit(&self) {
        self.clear_held_keys();
        self.claim_server_grid();
        // VK_PROCESSKEY bypasses ordinary key-down. Acknowledge activity and
        // wake the cursor immediately, even if the user cancels composition.
        self.after_input();
    }

    // Windows may ask for the candidate rectangle before the first repaint
    // following a scroll or redraw. Reuse the canvas origin and cell size,
    // but compute the cursor from the current VT and this view's offset.
    pub(crate) fn ime_grid(&self, mut grid: TerminalCanvasMetrics) -> TerminalCanvasMetrics {
        let inner = self.inner.lock().unwrap();
        grid.project_cursor(&inner, self.view_offset(&inner));
        grid.fraction = self.history_locked(&inner).fraction;
        grid
    }

    pub fn jump_to_prompt(&self, previous: bool) {
        let mut inner = self.inner.lock().unwrap();
        let history = self.history_locked(&inner);
        let target = prompts::destination(&inner.term, history, previous);
        self.reset_wheel();
        inner.scroll_view(&self.selection, target);
    }
    pub fn scroll_to(&self, offset: usize) {
        let mut inner = self.inner.lock().unwrap();
        self.reset_wheel();
        inner.scroll_view(&self.selection, offset);
    }
    pub fn wheel(
        &self,
        lines: f64,
        smooth: bool,
        at: mouse::MouseLocation,
        modifiers: gpui::Modifiers,
    ) {
        if lines.is_finite() && lines != 0. {
            self.claim_server_grid();
        }
        let mut inner = self.inner.lock().unwrap();
        let flags = *inner.term.mode();
        let mode = match program_scroll(flags) {
            // Shift bypasses the application's mouse reports, but history
            // stays row-aligned while the program owns scrolling.
            Some(_) if modifiers.shift => Mode::Lines,
            Some(program) => program,
            None if smooth => Mode::Smooth,
            None => Mode::Lines,
        };
        let current = self.history_locked(&inner);
        let delta = self.wheel.lock().unwrap().advance(mode, current, lines);
        if delta == 0 {
            return;
        }
        if matches!(mode, Mode::Mouse | Mode::Arrows) {
            let cell = inner.mouse_cell(at);
            let keyboard = inner.processor.keyboard.current();
            drop(inner);
            let bytes = wheel_bytes(
                flags,
                keyboard,
                delta > 0,
                cell,
                modifiers.control,
                modifiers.alt,
            );
            self.send_bytes(&bytes.repeat(delta.unsigned_abs().min(100) as usize));
        } else {
            inner.scroll_view(
                &self.selection,
                current.offset.saturating_add_signed(delta as isize),
            );
        }
    }
    pub(super) fn configure_history(&self, mib: usize, cols: usize) {
        // Alacritty stores rows, whereas the preference is in MiB. Account
        // for the allocated cells at this width, leaving the live grid intact.
        let rows = mib.clamp(4, 512) * 1024 * 1024
            / (cols.max(1) * std::mem::size_of::<alacritty_terminal::term::cell::Cell>());
        let mut inner = self.inner.lock().unwrap();
        if inner.term.mode().contains(TermMode::ALT_SCREEN) || inner.history_capacity == rows {
            return;
        }
        inner.history_capacity = rows;
        let grid = inner.term.grid_mut();
        let before = grid.history_size();
        grid.update_history(rows);
        let dropped = before - grid.history_size();
        if dropped > 0 {
            self.reset_wheel();
            inner.trim_views(dropped);
            self.dirty_rev.fetch_add(1, Ordering::Relaxed);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scroller_fraction_clamps_and_does_not_accumulate_at_edges() {
        let mut wheel = Wheel::default();
        let mut h = History {
            range: 100,
            visible: 20,
            ..Default::default()
        };
        for delta in [0.1; 10] {
            let d = wheel.advance(Mode::Smooth, h, delta);
            h.offset = h.offset.saturating_add_signed(d as isize);
        }
        assert_eq!(h.offset, 1);
        assert_eq!(wheel.fraction, 0.);
        assert_eq!(wheel.advance(Mode::Smooth, h, -0.75), 0);
        assert_eq!(wheel.fraction, 0.75);
        assert_eq!(wheel.advance(Mode::Smooth, h, -3.), -1);
        assert_eq!(wheel.fraction, 0.);
        assert_eq!(wheel.advance(Mode::Smooth, h, 300.), 99);
        assert_eq!(wheel.advance(Mode::Smooth, h, f64::NAN), 0);
    }
    #[test]
    fn discrete_wheel_preserves_remainder_until_mode_switch() {
        let mut wheel = Wheel::default();
        let h = History::default();
        for expected in [0, 0, 0, 1, 0] {
            assert_eq!(wheel.advance(Mode::Lines, h, 0.25), expected);
        }
        assert_eq!(wheel.advance(Mode::Mouse, h, 0.75), 0);
        assert_eq!(wheel.advance(Mode::Mouse, h, -1.75), -1);
    }
    #[test]
    fn wheel_reports_sgr_legacy_and_alternate_application_keys() {
        let mouse = TermMode::MOUSE_REPORT_CLICK;
        assert_eq!(
            wheel_bytes(
                mouse | TermMode::SGR_MOUSE,
                Default::default(),
                true,
                (9, 0),
                false,
                false
            ),
            b"\x1b[<64;10;1M"
        );
        assert_eq!(
            wheel_bytes(mouse, Default::default(), false, (0, 1), false, false),
            b"\x1b[Ma!\""
        );
        assert_eq!(
            wheel_bytes(
                TermMode::APP_CURSOR,
                Default::default(),
                false,
                (0, 0),
                false,
                false
            ),
            b"\x1bOB"
        );
        assert_eq!(
            wheel_bytes(
                TermMode::ALT_SCREEN,
                Default::default(),
                true,
                (0, 0),
                false,
                false
            ),
            b"\x1b[A"
        );
    }

    #[test]
    fn wheel_arrows_follow_the_active_tui_keyboard_and_mouse_protocol() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let wheel = |n| pane.wheel(n, true, Default::default(), Default::default());
        pane.fixture_output(b"\x1b[?1049h\x1b[?1007h\x1b[?1h");
        wheel(1.);
        pane.expect_input(&mut wire, &[b"\x1bOA"]);
        pane.fixture_output(b"\x1b[>3u");
        wheel(0.75);
        pane.expect_input(&mut wire, &[]);
        wheel(1.25);
        wheel(-1.);
        pane.expect_input(&mut wire, &[b"\x1b[1;1:1A\x1b[1;1:1A", b"\x1b[1;1:1B"]);
        pane.fixture_output(b"\x1b[?1000h\x1b[?1006h");
        wheel(1.);
        pane.expect_input(&mut wire, &[b"\x1b[<64;1;1M"]);
        pane.fixture_output(b"\x1b[?1000l\x1b[<u");
        wheel(-1.);
        pane.expect_input(&mut wire, &[b"\x1bOB"]);
        pane.fixture_output(b"\x1b[?1007l");
        wheel(-1.);
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn starting_ime_reveals_only_the_composing_reader_without_typing() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(&b"row\r\n".repeat(100));
        let peer = pane.mirror();
        peer.scroll_to(21);
        pane.wheel(12.25, true, Default::default(), Default::default());
        assert_eq!(pane.history().fraction, 0.75);
        pane.select_all();
        peer.select_all();
        let selected = peer.selected_text().unwrap();
        assert!(pane.selected_text().is_some());
        let before = pane.input_epoch();
        pane.alerts.restored();
        pane.begin_preedit();
        assert!(!pane.alerts.restored.load(Ordering::Relaxed));
        assert!(pane.selected_text().is_none());
        assert_eq!(peer.selected_text().unwrap(), selected);
        assert!(pane.input_epoch() > before);
        assert_eq!(pane.history().offset, 0);
        assert_eq!(pane.history().fraction, 0.);
        assert_eq!(peer.history().offset, 21);
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn program_scroll_uses_whole_rows_even_during_shift_override() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"sample\r\n".repeat(90).as_slice());
        let wheel = |n, shift| {
            pane.wheel(
                n,
                true,
                Default::default(),
                gpui::Modifiers {
                    shift,
                    ..Default::default()
                },
            )
        };
        wheel(0.25, false);
        assert_eq!(pane.history().fraction, 0.75);
        pane.fixture_output(b"\x1b[?1000h");
        assert_eq!(pane.history().fraction, 0.);
        let offset = pane.history().offset;
        for _ in 0..3 {
            wheel(0.25, true);
            assert_eq!(pane.history().offset, offset);
            assert_eq!(pane.history().fraction, 0.);
        }
        wheel(0.25, true);
        assert_eq!(pane.history().offset, offset + 1);
        pane.expect_input(&mut wire, &[]);
        pane.fixture_output(b"\x1b[?1000l");
        wheel(0.25, false);
        assert_eq!(pane.history().fraction, 0.75);
    }

    #[test]
    fn discarded_history_cannot_consume_the_next_small_scroll() {
        let (pane, _) = TerminalPane::fixture_focus();
        pane.fixture_output(&b"line\r\n".repeat(80));
        let step = || pane.wheel(0.25, true, Default::default(), Default::default());
        step();
        assert_eq!(pane.history().fraction, 0.75);
        pane.fixture_output(b"\x1b[3J");
        assert_eq!(pane.history().offset, 0);
        pane.fixture_output(&b"next\r\n".repeat(80));
        step();
        assert_eq!(pane.history().offset, 1);
        assert_eq!(pane.history().fraction, 0.75);
    }

    #[test]
    fn buffer_shrink_keeps_live_rows_and_mirrored_scroll_is_independent() {
        let proxy = TermEventProxy {
            title: Default::default(),
            reply_tx: Default::default(),
            dirty_rev: Default::default(),
        };
        let mut term = Term::new(terminal_config(), &TermSize { cols: 100, rows: 6 }, proxy);
        let mut processor: Processor = Processor::new();
        for row in 0..4500 {
            processor.advance(&mut term, format!("line-{row:04}\r\n").as_bytes());
        }
        let pane = TerminalPane {
            id: Uuid::new_v4(),
            block_id: None,
            remote_host_name: None,
            homes: Default::default(),
            reports: Default::default(),
            activity: Default::default(),
            label: Default::default(),
            cwd: Default::default(),
            title: Default::default(),
            program_name: Default::default(),
            exit: Default::default(),
            dirty_rev: Default::default(),
            local_status: None,
            alerts: Default::default(),
            notices: Default::default(),
            input_epoch: Default::default(),
            cursor_activity: Default::default(),
            backend: Default::default(),
            view_grid: Default::default(),
            held_keys: Default::default(),
            wheel: Default::default(),
            selection: Default::default(),
            inner: Arc::new(Mutex::new(TermInner {
                screen_id: Uuid::new_v4(),
                document_id: Uuid::new_v4(),
                focused_views: 0,
                history_capacity: 0,
                alt_history: Default::default(),
                sizes: Default::default(),
                readers: Default::default(),
                term,
                processor,
                cols: 100,
                rows: 6,
            })),
        };

        let other = pane.mirror();
        pane.select_cells((0, 0), (8, 0));
        let selected = pane.selected_text().unwrap();
        let before = pane.history();
        assert!(before.range >= 4494);
        other.scroll_to(120);
        assert_eq!(other.history().offset, 120);
        assert_eq!(pane.history().offset, 0);
        pane.scroll_to(usize::MAX);
        assert_eq!(pane.history().offset, before.range);
        assert_eq!(other.history().offset, 120);
        pane.configure_history(8, 100);
        let after = pane.history();
        assert_eq!(after.visible, 6);
        assert_eq!(
            after.range,
            8 * 1024 * 1024 / (100 * std::mem::size_of::<alacritty_terminal::term::cell::Cell>())
        );
        assert_eq!(after.offset, after.range);
        assert_eq!(pane.selected_text().as_deref(), Some(selected.as_str()));
        assert_eq!(pane.search("line-4499").total(), 1);
        assert_eq!(pane.search("line-0000").total(), 0);
        pane.scroll_to(0);
        pane.wheel(0.25, true, Default::default(), Default::default());
        assert_eq!(pane.history().fraction, 0.75);
        let rows = pane
            .snapshot_with_search(FugueTheme::default_light(), Default::default(), None, true, None)
            .0;
        assert_eq!(rows.len(), 7);
        assert!(!pane.paste("refused", true));
        assert_eq!(pane.history().fraction, 0.75);
        assert_eq!(pane.selected_text().as_deref(), Some(selected.as_str()));
        let epoch = pane.input_epoch();
        assert!(!pane.write_input(b"z"));
        assert_eq!(pane.input_epoch(), epoch);
        assert!(pane.selected_text().is_none());
        assert_eq!(pane.history().offset, 0);
        assert_eq!(pane.history().fraction, 0.);
    }
}
