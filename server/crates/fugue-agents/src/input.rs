//! What bytes written into a terminal mean for its activity (hint signals H): Ctrl+C interrupts
//! the agent, and anything the user typed acknowledges a done or an error (decision D1). A
//! terminal's own replies (cursor position, device attributes, colour reports), focus changes and
//! mouse reports are neither: a client's terminal may send them without the user doing anything.

/// What one write of input holds.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct InputFacts {
    /// Ctrl+C: a raw 0x03, or the kitty keyboard / modifyOtherKeys encoding of it.
    pub interrupt: bool,
    /// A key or a paste (Ctrl+C included).
    pub typed: bool,
}

const ESC: u8 = 0x1b;
const BEL: u8 = 0x07;

/// Classifies one write of input.
pub fn classify_input(data: &[u8]) -> InputFacts {
    let mut out = InputFacts::default();
    let mut i = 0;
    while i < data.len() {
        let b = data[i];
        if b != ESC {
            if b == 0x03 {
                out.interrupt = true;
            }
            out.typed = true;
            i += 1;
            continue;
        }
        let Some(&next) = data.get(i + 1) else {
            // A lone Esc key.
            out.typed = true;
            break;
        };
        match next {
            b'[' => {
                let start = i + 2;
                let Some(len) = data[start..].iter().position(|c| (0x40..=0x7e).contains(c)) else {
                    // An unfinished sequence: count it as a key.
                    out.typed = true;
                    break;
                };
                let params = &data[start..start + len];
                let fin = data[start + len];
                i = start + len + 1;
                match csi_kind(params, fin) {
                    Csi::Key { interrupt } => {
                        out.typed = true;
                        out.interrupt |= interrupt;
                    }
                    Csi::PasteStart => {
                        // Pasted text is typed; a 0x03 inside it is text, not Ctrl+C.
                        out.typed = true;
                        i = find(data, i, b"\x1b[201~")
                            .map(|p| p + 6)
                            .unwrap_or(data.len());
                    }
                    Csi::X10Mouse => i = (i + 3).min(data.len()),
                    Csi::Report => {}
                }
            }
            // OSC, DCS, APC, PM, SOS: strings a terminal answers queries with.
            b']' | b'P' | b'_' | b'^' | b'X' => {
                i = string_end(data, i + 2);
            }
            // SS3: F1–F4 and arrows in application mode.
            b'O' => {
                out.typed = true;
                i = (i + 3).min(data.len());
            }
            // Alt+key.
            _ => {
                out.typed = true;
                i += 2;
            }
        }
    }
    out
}

enum Csi {
    Key {
        interrupt: bool,
    },
    PasteStart,
    X10Mouse,
    /// A terminal's reply or report, a focus change or a mouse report: not typed.
    Report,
}

fn csi_kind(params: &[u8], fin: u8) -> Csi {
    let private = params.first().copied();
    match fin {
        // X10 mouse: ESC [ M followed by three raw bytes.
        b'M' if params.is_empty() => Csi::X10Mouse,
        // SGR / urxvt mouse reports.
        b'M' | b'm' if private == Some(b'<') || params.contains(&b';') => Csi::Report,
        // Focus in / out.
        b'I' | b'O' if params.is_empty() => Csi::Report,
        // Cursor position, device status, device attributes, window reports, mode reports.
        b'R' | b'n' | b'c' | b't' | b'y' => Csi::Report,
        // Kitty keyboard protocol: CSI code ; modifiers[:event] u. Its flags query reply is `?…u`.
        b'u' => {
            if private == Some(b'?') {
                return Csi::Report;
            }
            let (code, mods, event) = kitty_fields(params);
            if event == Some(3) {
                // A key release.
                return Csi::Report;
            }
            Csi::Key {
                interrupt: code == Some(99)
                    && mods.is_some_and(|m| m.saturating_sub(1) & 0b100 != 0),
            }
        }
        b'~' => {
            if params == b"200" {
                return Csi::PasteStart;
            }
            // xterm modifyOtherKeys: CSI 27 ; modifiers ; code ~
            let fields: Vec<Option<u32>> = params
                .split(|c| *c == b';')
                .map(|f| std::str::from_utf8(f).ok()?.parse().ok())
                .collect();
            let interrupt = fields.len() == 3
                && fields[0] == Some(27)
                && fields[2] == Some(99)
                && fields[1].is_some_and(|m| m >= 1 && (m - 1) & 0b100 != 0);
            Csi::Key { interrupt }
        }
        _ => Csi::Key { interrupt: false },
    }
}

/// Kitty `code[:alternates];modifiers[:event]` fields.
fn kitty_fields(params: &[u8]) -> (Option<u32>, Option<u32>, Option<u32>) {
    let text = std::str::from_utf8(params).unwrap_or("");
    let mut parts = text.split(';');
    let code = parts
        .next()
        .and_then(|c| c.split(':').next())
        .and_then(|c| c.parse().ok());
    let (mods, event) = match parts.next() {
        Some(m) => {
            let mut sub = m.split(':');
            (
                sub.next().and_then(|x| x.parse().ok()),
                sub.next().and_then(|x| x.parse().ok()),
            )
        }
        None => (None, None),
    };
    (code, mods, event)
}

/// The index after a string sequence's terminator (BEL or ESC \).
fn string_end(data: &[u8], from: usize) -> usize {
    let mut j = from;
    while j < data.len() {
        match data[j] {
            BEL => return j + 1,
            ESC if data.get(j + 1) == Some(&b'\\') => return j + 2,
            _ => j += 1,
        }
    }
    data.len()
}

fn find(data: &[u8], from: usize, needle: &[u8]) -> Option<usize> {
    data.get(from..)?
        .windows(needle.len())
        .position(|w| w == needle)
        .map(|p| p + from)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts(data: &[u8]) -> (bool, bool) {
        let f = classify_input(data);
        (f.interrupt, f.typed)
    }

    #[test]
    fn keys_and_text_are_typed() {
        assert_eq!(facts(b"hello\r"), (false, true));
        assert_eq!(facts(b"\x1b[A"), (false, true), "arrow");
        assert_eq!(facts(b"\x1bOP"), (false, true), "F1 (SS3)");
        assert_eq!(facts(b"\x1b"), (false, true), "Esc");
        assert_eq!(facts(b"\x1bb"), (false, true), "Alt+b");
        assert_eq!(facts("你好".as_bytes()), (false, true));
    }

    #[test]
    fn ctrl_c_in_every_encoding_interrupts() {
        assert_eq!(facts(b"\x03"), (true, true));
        assert_eq!(facts(b"\x1b[99;5u"), (true, true), "kitty");
        assert_eq!(facts(b"\x1b[99;5:1u"), (true, true), "kitty press");
        assert_eq!(facts(b"\x1b[99;5:3u"), (false, false), "kitty release");
        assert_eq!(facts(b"\x1b[27;5;99~"), (true, true), "modifyOtherKeys");
        assert_eq!(facts(b"\x1b[99;1u"), (false, true), "plain c");
        assert_eq!(facts(b"\x1b[100;5u"), (false, true), "Ctrl+D");
    }

    #[test]
    fn a_terminals_replies_are_not_typed() {
        assert_eq!(facts(b"\x1b[12;40R"), (false, false), "cursor position");
        assert_eq!(facts(b"\x1b[?62;22c"), (false, false), "device attributes");
        assert_eq!(facts(b"\x1b[>1;10;0c"), (false, false));
        assert_eq!(
            facts(b"\x1b]11;rgb:0000/0000/0000\x07"),
            (false, false),
            "colour report"
        );
        assert_eq!(facts(b"\x1b]10;rgb:ffff/ffff/ffff\x1b\\"), (false, false));
        assert_eq!(
            facts(b"\x1bP1+r544e\x1b\\"),
            (false, false),
            "XTGETTCAP reply"
        );
        assert_eq!(facts(b"\x1b[I\x1b[O"), (false, false), "focus");
        assert_eq!(
            facts(b"\x1b[<0;10;5M\x1b[<0;10;5m"),
            (false, false),
            "SGR mouse"
        );
        assert_eq!(facts(b"\x1b[M !!"), (false, false), "X10 mouse");
        assert_eq!(facts(b"\x1b[?1u"), (false, false), "kitty flags reply");
        assert_eq!(
            facts(b"\x1b[8;24;80t"),
            (false, false),
            "window size report"
        );
        assert_eq!(facts(b"\x1b[?2004;1$y"), (false, false), "mode report");
    }

    #[test]
    fn a_paste_is_typed_and_its_control_bytes_are_text() {
        assert_eq!(facts(b"\x1b[200~a\x03b\x1b[201~"), (false, true));
        assert_eq!(
            facts(b"\x1b[200~a\x1b[201~\x03"),
            (true, true),
            "Ctrl+C after it"
        );
    }

    #[test]
    fn a_reply_with_a_key_is_typed() {
        assert_eq!(facts(b"\x1b[12;40Rx"), (false, true));
    }
}
