//! Clipboard bytes follow the same DEC 2004 and control-byte handling as
//! tc_terminal_paste / ghostty_paste_encode. Never split a bracket pair.
use super::*;
const OPEN: &[u8] = b"\x1b[200~";
const CLOSE: &str = "\x1b[201~";
use super::local_input::MAX_INPUT;

fn encode(text: &str, bracketed: bool) -> Option<Vec<u8>> {
    let count = text.len()
        + if bracketed {
            OPEN.len() + CLOSE.len()
        } else {
            0
        };
    if text.is_empty() || count > MAX_INPUT {
        return None;
    }
    let mut out = Vec::with_capacity(count);
    if bracketed {
        out.extend_from_slice(OPEN)
    }
    out.extend(text.bytes().map(|byte| match byte {
        b'\n' if !bracketed => b'\r',
        0 | 3..=5 | 8 | 15 | 17..=19 | 21..=23 | 26..=28 | 127 => b' ',
        _ => byte,
    }));
    if bracketed {
        out.extend_from_slice(CLOSE.as_bytes())
    }
    Some(out)
}

fn warn(text: &str, bracketed: bool) -> bool {
    text.contains(CLOSE) || (!bracketed && text.contains(['\r', '\n']))
}

impl TerminalPane {
    pub(crate) fn bracketed(&self) -> bool {
        self.inner
            .lock()
            .unwrap()
            .term
            .mode()
            .contains(TermMode::BRACKETED_PASTE)
    }
    pub fn paste_needs_confirmation(&self, text: &str) -> bool {
        warn(text, self.bracketed())
    }
    pub fn paste(&self, text: &str, approved: bool) -> bool {
        self.paste_if_current(text, approved, None)
    }

    pub(crate) fn paste_if_current(&self, text: &str, approved: bool, epoch: Option<u64>) -> bool {
        // A program may have changed its mode while the sheet was up.
        let bracketed = self.bracketed();
        if !approved && warn(text, bracketed) {
            return false;
        }
        let Some(bytes) = encode(text, bracketed) else {
            return false;
        };
        self.write_input_if_current(&bytes, epoch)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn oversized_remote_commit_leaves_stream_ready_and_does_not_advance_input() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output("hello\r\n".repeat(50).as_bytes());
        pane.scroll_to(4);
        pane.select_cells((0, 1), (4, 1));
        let text = "x".repeat(MAX_INPUT + 1);
        assert!(!pane.paste(&text, true));
        assert_eq!(pane.selected_text().as_deref(), Some("hello"));
        assert_eq!(pane.history().offset, 4);
        assert!(!pane.write_input(text.as_bytes()));
        assert_eq!(pane.input_epoch(), 0);
        assert!(pane.selected_text().is_none());
        assert_eq!(pane.history().offset, 0);
        assert!(pane.write_input("继续".as_bytes()));
        pane.expect_input(&mut wire, &["继续".as_bytes()]);
        assert_eq!(pane.input_epoch(), 1);
    }

    #[test]
    fn unicode_and_control_bytes_match_the_native_encoder() {
        assert_eq!(
            encode("中文🙂\nsecond", true).unwrap(),
            "\x1b[200~中文🙂\nsecond\x1b[201~".as_bytes()
        );
        assert_eq!(encode("a\tb\nc\r", false).unwrap(), b"a\tb\rc\r");
        assert_eq!(
            encode("\x1b[201~\x03\x08\x7f", true).unwrap(),
            b"\x1b[200~ [201~   \x1b[201~"
        );
        assert!(!warn("plain", false));
        assert!(warn("\r", false) && warn("a\nb", false));
        assert!(!warn("\na", true));
        assert!(warn("abc\x1b[201~", true));
    }
    #[test]
    fn reject_empty_or_oversized_paste_whole() {
        assert!(encode("", true).is_none());
        assert!(encode(&"a".repeat(MAX_INPUT - 11), true).is_none());
        assert_eq!(
            encode(&"a".repeat(MAX_INPUT - 12), true).unwrap().len(),
            MAX_INPUT
        );
    }
}
