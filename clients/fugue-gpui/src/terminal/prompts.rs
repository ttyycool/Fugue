//! OSC 133;A identifies the prompt row, irrespective of its text or colour.
//! Store the marker on column zero so it follows the grid's own scrolling,
//! line reflow and history eviction. It never enters the cursor template.
use super::*;
use alacritty_terminal::vte::{self, Perform};

// Alacritty 0.26 leaves the high bit unused. Fail the build if an upgrade
// allocates it to a display attribute instead of silently styling prompts.
const PROMPT: CellFlags = CellFlags::from_bits_retain(1 << 15);
const _: () = assert!(CellFlags::all().bits() & PROMPT.bits() == 0);

struct Boundary<'a> {
    prompt: bool,
    erase: Option<inline_images::Erase>,
    query: Option<queries::Command>,
    keyboard_reply: Option<String>,
    keyboard: &'a mut keyboard::protocol::State,
    reply: Option<&'a TermEventProxy>,
    inbox: Option<&'a notices::Inbox>,
    local: Option<&'a status::Local>,
}
impl Perform for Boundary<'_> {
    fn csi_dispatch(&mut self, params: &vte::Params, prefix: &[u8], ignore: bool, action: char) {
        if ignore {
            return;
        }
        self.erase = inline_images::Erase::parse(params, prefix, action);
        if self.reply.is_some() {
            self.query = queries::Command::parse(params, prefix, action);
        }
        if prefix.is_empty() {
            return;
        }
        // A remote server answers its own queries. Replaying a
        // snapshot in another window must never generate input.
        if let (Some(data), Some(_)) = (self.keyboard.csi(params, prefix, action), self.reply) {
            self.keyboard_reply = Some(data);
        }
    }

    fn osc_dispatch(&mut self, params: &[&[u8]], bell: bool) {
        if self.reply.is_some()
            && matches!(params, [b"4" | b"10" | b"11" | b"12", ..])
            && params.contains(&&b"?"[..])
        {
            self.query = Some(queries::Command::Color);
        }
        self.prompt = matches!(params, [b"133", b"A", ..]);
        if let Some(local) = self.local {
            match params {
                [b"7501", body] => local.report(body, bell),
                _ if self.prompt => local.prompt(),
                _ => (),
            }
        }
        if let Some(inbox) = self.inbox {
            if let Some(n) = notices::Notice::parse(params) {
                inbox.push(n);
            }
        }
    }
    fn esc_dispatch(&mut self, intermediates: &[u8], ignore: bool, byte: u8) {
        if byte == b'c' && !ignore && intermediates.is_empty() {
            self.erase = Some(inline_images::Erase::Reset);
            *self.keyboard = Default::default();
            if self.reply.is_some() {
                self.query = Some(queries::Command::Reset);
            }
            if let Some(local) = self.local {
                local.reset()
            }
        }
    }
    fn terminated(&self) -> bool {
        self.prompt || self.erase.is_some() || self.query.is_some() || self.keyboard_reply.is_some()
    }
}

#[derive(Default)]
pub(super) struct Processor {
    vt: vte::ansi::Processor,
    pub(super) images: inline_images::Images,
    pub(super) scanner: inline_images::Scanner,
    osc: vte::Parser,
    first_cell: Option<Line>,
    pub(super) keyboard: keyboard::protocol::State,
    pub(super) coordinates_reset: bool,
    pub(super) reply: Option<TermEventProxy>,
    // Server sessions deliver terminal.notification separately. Never replay
    // side effects from a snapshot or duplicate live server events.
    pub(super) local: Option<Arc<status::Local>>,
    pub(super) inbox: Option<Arc<notices::Inbox>>,
}
impl Processor {
    pub(super) fn new() -> Self {
        Self::default()
    }

    // VT exports omit OSC 133 marks. The server numbers rows relative to
    // the active screen, so retained history still lines up when the local
    // scrollback limit is smaller. Ignore rows no longer present.
    pub(super) fn restore_prompts(&mut self, term: &mut Term<TermEventProxy>, marks: &[i64]) {
        if term.mode().contains(TermMode::ALT_SCREEN) {
            return;
        }
        let retained = -(term.grid().history_size() as i64)..term.screen_lines() as i64;
        for &row in marks {
            if retained.contains(&row) {
                self.mark_prompt(term, Line(row as i32));
            }
        }
    }

    fn mark_prompt(&mut self, term: &mut Term<TermEventProxy>, line: Line) {
        term.grid_mut()[line][Column(0)].flags.insert(PROMPT);
        let point = term.grid().cursor.point;
        if point.line == line && point.column == Column(0) {
            self.first_cell = Some(line);
        }
    }

    // Reset parsing and negotiated modes while keeping the PTY connected.
    pub(super) fn reset(&mut self) {
        if let Some(proxy) = &self.reply {
            proxy.with_replies(|r| r.command(queries::Command::Reset));
        }
        *self = Self {
            inbox: self.inbox.take(),
            reply: self.reply.take(),
            local: self.local.take(),
            ..Self::default()
        };
    }

    pub(super) fn finish_sync(&mut self, term: &mut Term<TermEventProxy>) {
        if self.vt.sync_timeout().sync_timeout().is_some() {
            self.vt.stop_sync(term);
        }
    }

    // Stop at the exact position of each OSC, including when an OSC spans
    // multiple pipe reads or many prompts arrive in a single VT snapshot.
    pub(super) fn advance_text(&mut self, term: &mut Term<TermEventProxy>, mut bytes: &[u8]) {
        while !bytes.is_empty() {
            let mut mark = Boundary {
                prompt: false,
                erase: None,
                query: None,
                keyboard_reply: None,
                keyboard: &mut self.keyboard,
                reply: self.reply.as_ref(),
                inbox: self.inbox.as_deref(),
                local: self.local.as_deref(),
            };
            let n = self.osc.advance_until_terminated(&mut mark, bytes);
            let (mut part, rest) = bytes.split_at(n);
            bytes = rest;
            // A character replaces the entire Cell. Restore the bit after
            // writing the first column, even with split UTF-8 or leading SGR.
            while let Some(line) = self.first_cell {
                if part.is_empty() {
                    break;
                }
                self.vt.advance(term, &part[..1]);
                part = &part[1..];
                let point = term.grid().cursor.point;
                if term.mode().contains(TermMode::ALT_SCREEN) || point.line != line {
                    self.first_cell = None;
                } else if point.column != Column(0) {
                    term.grid_mut()[line][Column(0)].flags.insert(PROMPT);
                    self.first_cell = None;
                }
            }
            let old_history = term.grid().history_size();
            self.vt.advance(term, part);
            // An OSC prompt starts a new shell command boundary. Apply any
            // pending output before locating its row, not at the old cursor.
            if (mark.prompt || (mark.erase.is_some() && self.images.active()))
                && self.vt.sync_timeout().sync_timeout().is_some()
            {
                self.vt.stop_sync(term);
            }
            if let Some(erase) = mark.erase {
                // RIS and ED 3 discard the grid or retained history. ED 2
                // alone is a common TUI redraw and can keep scrollback.
                self.coordinates_reset |= matches!(erase, inline_images::Erase::Reset)
                    || (matches!(erase, inline_images::Erase::History) && old_history > 0);
                self.images.erase(erase, term, old_history);
            }
            if let Some(proxy) = mark.reply {
                proxy.finish_queries(term, mark.query);
                if let Some(data) = mark.keyboard_reply {
                    proxy.send_event(TermEvent::PtyWrite(data));
                }
            }
            if mark.prompt && !term.mode().contains(TermMode::ALT_SCREEN) {
                let line = term.grid().cursor.point.line;
                self.first_cell = None;
                self.mark_prompt(term, line);
            }
        }
    }
}

impl TerminalPane {
    // The VTE processor buffers a synchronized repaint (DEC 2026) until
    // its closing sequence. Service its deadline even if the producer goes
    // silent. Never wait on a busy PTY reader in the UI tick.
    pub(crate) fn refresh_revision(&self, now: std::time::Instant) -> u64 {
        if let Ok(mut inner) = self.inner.try_lock() {
            let TermInner {
                processor, term, ..
            } = &mut *inner;
            if processor
                .vt
                .sync_timeout()
                .sync_timeout()
                .is_some_and(|deadline| deadline <= now)
            {
                processor.vt.stop_sync(term);
                if let Some(proxy) = &processor.reply {
                    proxy.finish_queries(term, None);
                }
                inner.output_applied();
                self.dirty_rev.fetch_add(1, Ordering::Relaxed);
            }
            if inner.sample_history(now) {
                self.dirty_rev.fetch_add(1, Ordering::Relaxed);
            }
        }
        self.dirty_rev.load(Ordering::Relaxed)
    }
}

pub(super) fn destination(term: &Term<TermEventProxy>, history: History, previous: bool) -> usize {
    if term.mode().contains(TermMode::ALT_SCREEN) {
        return history.offset;
    }
    let grid = term.grid();
    let top = -(history.offset as i32);
    let first = -(history.range as i32);
    let marked = |y: &i32| grid[Line(*y)][Column(0)].flags.contains(PROMPT);
    if previous {
        (first..top)
            .rev()
            .find(marked)
            .map_or(history.range, |line| (-line) as usize)
    } else {
        ((top + 1)..0)
            .find(marked)
            .map_or(0, |line| (-line) as usize)
    }
}

#[cfg(any(test, feature = "visual-tests"))]
impl TerminalPane {
    pub(crate) fn fixture_vt_snapshot(
        &self,
        wire: &mut tokio::io::DuplexStream,
        seq: u64,
        bytes: &[u8],
        prompts: Option<Vec<i64>>,
    ) {
        self.fixture_snapshot(
            wire,
            seq,
            bytes,
            prompts,
            fugue_protocol::SnapshotFormat::Vt,
        );
    }

    pub(super) fn fixture_snapshot(
        &self,
        wire: &mut tokio::io::DuplexStream,
        seq: u64,
        bytes: &[u8],
        prompts: Option<Vec<i64>>,
        format: fugue_protocol::SnapshotFormat,
    ) {
        self.fixture_snapshot_with_tail(wire, seq, bytes, prompts, format, &[]);
    }

    fn fixture_snapshot_with_tail(
        &self,
        wire: &mut tokio::io::DuplexStream,
        seq: u64,
        bytes: &[u8],
        prompts: Option<Vec<i64>>,
        format: fugue_protocol::SnapshotFormat,
        tail: &[u8],
    ) {
        use fugue_protocol::{Frame, FrameKind, SnapshotBeginPayload, SnapshotReadyPayload};
        let (cols, rows) = {
            let inner = self.inner.lock().unwrap();
            (inner.cols, inner.rows)
        };
        let begin = SnapshotBeginPayload {
            block_id: self.block_id.clone().unwrap(),
            stream_id: 1,
            seq,
            format,
            cols,
            rows,
            total_bytes: bytes.len(),
            prompts,
        };
        let ready = SnapshotReadyPayload {
            block_id: begin.block_id.clone(),
            stream_id: 1,
            seq,
        };
        let before = self.dirty_rev.load(Ordering::Relaxed);
        crate::remote::runtime().block_on(async {
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                Frame::json(FrameKind::SnapshotBegin, 1, &begin)
                    .unwrap()
                    .write_to(&mut *wire)
                    .await
                    .unwrap();
                let chunk = if format == fugue_protocol::SnapshotFormat::VtImages {
                    37
                } else {
                    bytes.len().max(1)
                };
                for part in bytes.chunks(chunk) {
                    Frame::new(FrameKind::SnapshotChunk, 1, part.to_vec())
                        .write_to(&mut *wire)
                        .await
                        .unwrap();
                }
                if !tail.is_empty() {
                    Frame::pty_output(1, seq + 1, tail)
                        .write_to(&mut *wire)
                        .await
                        .unwrap();
                }
                Frame::json(FrameKind::SnapshotReady, 1, &ready)
                    .unwrap()
                    .write_to(&mut *wire)
                    .await
                    .unwrap();
                while self.dirty_rev.load(Ordering::Relaxed) == before {
                    tokio::task::yield_now().await;
                }
            })
            .await
            .unwrap();
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const MARK: &str = "\x1b]133;A\x07";
    fn data() -> String {
        let mut text = String::new();
        for index in 0..6 {
            text += &format!("{MARK}$ command {index}\r\n");
            for line in 0..40 {
                text += &format!("output {index}-{line}\r\n");
            }
        }
        text
    }
    #[test]
    fn resync_restores_retained_and_live_prompts_without_replaying_old_marks() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let rows = pane.history().visible;
        let data = "output\r\n".repeat(rows + 20);
        pane.fixture_vt_snapshot(
            &mut wire,
            1,
            data.as_bytes(),
            Some(vec![
                i64::MIN,
                -22,
                -16,
                -7,
                -7,
                (rows - 1) as i64,
                rows as i64,
                i64::MAX,
            ]),
        );
        for offset in [7, 16, 21] {
            pane.jump_to_prompt(true);
            assert_eq!(pane.history().offset, offset);
        }
        pane.scroll_to(0);
        pane.fixture_output(format!("$ prompt\r\n{}", "text\r\n".repeat(rows)).as_bytes());
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, 2);
        pane.fixture_vt_snapshot(&mut wire, 2, data.as_bytes(), Some(vec![-12]));
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, 12);
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, 21);
        pane.fixture_vt_snapshot(&mut wire, 3, data.as_bytes(), None);
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, 21);
        pane.expect_input(&mut wire, &[]);
    }

    #[test]
    fn resync_and_buffered_tui_redraw_publish_one_revision() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let before = pane.dirty_rev.load(Ordering::Relaxed);
        pane.fixture_snapshot_with_tail(
            &mut wire,
            4,
            b"\x1b[?1049h\x1b[?25lold\r\x1b[",
            None,
            fugue_protocol::SnapshotFormat::Vt,
            b"2Knew\x1b[?25h",
        );
        let inner = pane.inner.lock().unwrap();
        let row = &inner.term.grid()[Line(0)];
        let text: String = (0..3).map(|i| row[Column(i)].c).collect();
        assert_eq!(text, "new");
        assert!(inner.term.mode().contains(TermMode::ALT_SCREEN | TermMode::SHOW_CURSOR));
        assert_eq!(pane.dirty_rev.load(Ordering::Relaxed), before + 1);
    }

    #[test]
    fn synchronized_update_expires_once_even_without_following_output() {
        use std::time::{Duration, Instant};
        let (pane, _wire) = TerminalPane::fixture_focus();
        let first = || pane.inner.lock().unwrap().term.grid()[Line(0)][Column(0)].c;
        let start = Instant::now();
        pane.fixture_output(b"A\x1b[?2026h\rB");
        let before = pane.refresh_revision(start);
        assert_eq!(first(), 'A');
        let later = Instant::now() + Duration::from_secs(2);
        let flushed = pane.refresh_revision(later);
        assert!(flushed > before);
        assert_eq!(first(), 'B');
        assert_eq!(pane.refresh_revision(later), flushed);
        pane.fixture_output(b"\x1b[?2026l\rC\x1b[?2026h\rD\x1b[?2026l");
        assert_eq!(first(), 'D');
        let before = pane.refresh_revision(start);
        assert_eq!(pane.refresh_revision(later), before);
    }
    #[test]
    fn synchronized_output_before_prompt_uses_the_new_cursor_row() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let text = format!(
            "\x1b[?2026hone\r\ntwo\r\n{MARK}third\x1b[?2026l\r\n{}",
            "out\r\n".repeat(50)
        );
        pane.fixture_output(text.as_bytes());
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().range - pane.history().offset, 2);
    }
    #[test]
    fn previous_previous_next_and_mirror_match_macos() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(data().as_bytes());
        let other = pane.mirror();
        let range = pane.history().range;
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, range - 205);
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, range - 164);
        pane.jump_to_prompt(false);
        assert_eq!(pane.history().offset, range - 205);
        assert_eq!(other.history().offset, 0);
        pane.jump_to_prompt(false);
        assert_eq!(pane.history().offset, 0);
        other.jump_to_prompt(true);
        assert_eq!(other.history().offset, range - 205);
        assert_eq!(pane.history().offset, 0);
        pane.expect_input(&mut wire, &[]);
    }
    #[test]
    fn split_utf8_and_st_terminated_prompt_ignore_other_marks_and_tui() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let text=format!("first\r\n\x1b]133;A;cl=m\x1b\\\x1b[34m测试\x1b[0m\r\n\x1b]133;B\x07input\r\n\x1b]133;C\x07body\r\n\x1b]133;D;0\x07done\r\n\x1b[?1049h{MARK}screen\x1b[?1049l{}","line\r\n".repeat(45));
        for b in text.as_bytes() {
            pane.fixture_output(&[*b]);
        }
        pane.jump_to_prompt(true);
        let h = pane.history();
        assert_eq!(h.offset, h.range - 1);
        pane.select_cells((0, 0), (3, 0));
        assert_eq!(pane.selected_text().as_deref(), Some("测试"));
        pane.fixture_output(b"\x1b[?1049h\x1b]133;A\x07agent");
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, 0);
        pane.fixture_output(b"\x1b[?1049l");
        pane.scroll_to(0);
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, h.offset);
    }
    #[test]
    fn reflow_eviction_and_unmarked_history() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let text = format!(
            "{}\r\n{MARK}prompt\r\n{}",
            "a".repeat(93),
            "out\r\n".repeat(50)
        );
        pane.fixture_output(text.as_bytes());
        {
            let mut inner = pane.inner.lock().unwrap();
            inner.resize_grid(25, 10);
        }
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().range - pane.history().offset, 4);
        pane.scroll_to(0);
        pane.fixture_output(b"\x1b[3J");
        pane.fixture_output("data\r\n".repeat(50).as_bytes());
        pane.jump_to_prompt(true);
        assert_eq!(pane.history().offset, pane.history().range);
        pane.jump_to_prompt(false);
        assert_eq!(pane.history().offset, 0);
    }
}
