//! Act only on a queue that the foreground agent still advertises.
//! Never synthesize a second copy of the prompt or submit a nonempty box.
use super::*;

pub(crate) fn claude_hint(screen: &str) -> bool {
    let flat = screen.split_whitespace().collect::<Vec<_>>().join(" ");
    flat.contains("Press up to edit queued messages") || flat.contains("Enter to send them now")
}
pub(crate) fn cursor_first(screen: &str, text: &str) -> bool {
    let Some(items) = fugue_conversations::dual_track::cursor_queued_messages_on_screen(screen) else {
        return false;
    };
    if items.first().map(String::as_str) != Some(text) {
        return false;
    }
    let mut inside = false;
    let mut send = false;
    for line in screen
        .lines()
        .rev()
        .take(45)
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
    {
        let line = line.trim();
        if line.starts_with('┌') && line.to_lowercase().contains("follow-ups") {
            inside = true;
            send = false;
        }
        if line.starts_with('└') {
            inside = false;
        }
        if inside
            && ["send now", "interrupt and send", "steer"]
                .iter()
                .any(|a| line.contains(&format!("enter {a} · ↑ select/edit")))
        {
            send = true;
        }
    }
    send
}

impl TerminalPane {
    pub(crate) fn press_queue(&self, agent: &Agent, epoch: u64, text: &str, edit: bool) -> bool {
        if self.agent().as_ref() != Some(agent)
            || !self.accepts_input()
            || self.input_epoch() != epoch
        {
            return false;
        }
        let frame = self.agents_frame(false);
        if dialog::waiting(&agent.program, &frame.text) {
            return false;
        }
        match commands::cli(&agent.program) {
            "cursor" if !edit && cursor_first(&frame.text, text) => {}
            "claude"
                if claude_hint(&frame.text)
                    && side::Panel::parse(&frame).is_none()
                    && self.empty_agent_box(agent) => {}
            _ => return false,
        }
        self.agent().as_ref() == Some(agent)
            && self.agents_input(epoch, if edit { b"\x1b[A" } else { b"\r" })
    }
    // A recalled Claude draft can contain several messages. Only delete what
    // we just recalled, with the caret at its end, and verify the redraw.
    pub(crate) fn retrieve_queue(&self, agent: &Agent, epoch: u64, text: &str) -> bool {
        if commands::cli(&agent.program) != "claude" || text.is_empty() {
            return false;
        }
        let same = |e| {
            self.agent().as_ref() == Some(agent) && self.accepts_input() && self.input_epoch() == e
        };
        let mut sent = false;
        for _ in 0..50 {
            std::thread::sleep(Duration::from_millis(40));
            let expected = epoch.wrapping_add(u64::from(sent));
            if !same(expected) {
                return false;
            }
            let frame = self.agents_frame(false);
            if dialog::waiting(&agent.program, &frame.text) || side::Panel::parse(&frame).is_some()
            {
                return false;
            }
            if claude_hint(&frame.text) {
                continue;
            }
            if sent {
                if self.empty_agent_box(agent) {
                    return same(expected);
                }
            } else if let Some(n) = self.recalled_len(text) {
                if !same(expected) || !self.agents_input(expected, &vec![127; n]) {
                    return false;
                }
                sent = true;
            }
        }
        false
    }
    fn recalled_len(&self, text: &str) -> Option<usize> {
        use unicode_segmentation::UnicodeSegmentation;
        let inner = self.inner.try_lock().ok()?;
        let grid = inner.term.grid();
        let cursor = grid.cursor.point;
        let row = cursor.line.0;
        let cols = inner.cols as usize;
        if row < 1 || row + 1 >= inner.rows as i32 || cursor.column.0 >= cols {
            return None;
        }
        let at = |r, c| &grid[TermPoint::new(Line(r), Column(c))];
        let rule = |r| {
            (0..cols).all(|c| matches!(at(r, c).c, '─' | ' '))
                && (0..cols).filter(|&c| at(r, c).c == '─').count() >= 10
        };
        let top = (1.max(row - 23)..=row)
            .rev()
            .find(|&r| matches!(at(r, 0).c, '❯' | '›') && at(r, 1).c == ' ' && rule(r - 1))?;
        if !rule(row + 1) {
            return None;
        }
        let mut body = String::new();
        for r in top..=row {
            let mut line = String::new();
            for c in (if r == top { 2 } else { 0 })..cols {
                let cell = at(r, c);
                if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER) {
                    continue;
                }
                if cell.flags.intersects(CellFlags::DIM | CellFlags::HIDDEN)
                    || cell.zerowidth().is_some()
                {
                    return None;
                }
                if r == row && c >= cursor.column.0 {
                    if cell.c != ' ' {
                        return None;
                    }
                } else {
                    line.push(cell.c);
                }
            }
            if r != top && !at(r - 1, cols - 1).flags.contains(CellFlags::WRAPLINE) {
                body.push('\n');
            }
            body.push_str(line.trim_end());
        }
        if body != text || body.trim().is_empty() {
            return None;
        }
        let count = body.graphemes(true).count();
        (count <= 4096).then_some(count)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn queue_hint_and_cursor_head_are_specific() {
        assert!(claude_hint("Press up to edit\nqueued messages"));
        assert!(!claude_hint("Press up to edit"));
        let screen="┌ follow-ups ┐\n│ ○ first │\n│ ○ second │\n│ enter send now · ↑ select/edit · esc cancel │\n└──┘";
        assert!(cursor_first(screen, "first"));
        assert!(!cursor_first(screen, "second"));
        assert!(!cursor_first(
            &screen.replace("enter send now · ↑ select/edit", "↑ to edit"),
            "first"
        ));
    }
    #[test]
    fn recall_requires_exact_text_caret_and_empty_remainder() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(
            "\x1b[2J\x1b[H───────────────\r\n❯ first\r\n───────────────\x1b[2;8H".as_bytes(),
        );
        assert_eq!(pane.recalled_len("first"), Some(5));
        assert_eq!(pane.recalled_len("other"), None);
        pane.fixture_output(b"\x1b[2;5H");
        assert_eq!(pane.recalled_len("fi"), None);
        assert_eq!(pane.recalled_len("first"), None);
        assert!(!pane.press_queue(&pane.agent().unwrap(), pane.input_epoch(), "first", false));
        pane.expect_input(&mut wire, &[]);
    }
}
