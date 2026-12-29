pub(super) mod protocol;
use super::{TermMode, TerminalPane};
use gpui::Keystroke;
use protocol::Action;
use serde::{Deserialize, Serialize};

#[derive(Copy, Clone, Debug, Default, Eq, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum OptionKey {
    #[default]
    Automatic,
    ComposesCharacters,
    SendsAlt,
    LeftSendsAlt,
    RightSendsAlt,
}

impl OptionKey {
    pub const ALL: [Self; 5] = [
        Self::Automatic,
        Self::ComposesCharacters,
        Self::SendsAlt,
        Self::LeftSendsAlt,
        Self::RightSendsAlt,
    ];
    pub const LABELS: [&'static str; 5] = [
        "Automatic (by keyboard layout)",
        "Composes characters",
        "Sends Alt",
        "Left sends Alt",
        "Right sends Alt",
    ];

    fn sends_alt(self, us: bool, left: bool, right: bool) -> bool {
        match self {
            Self::Automatic => us,
            Self::ComposesCharacters => false,
            Self::SendsAlt => true,
            Self::LeftSendsAlt => left,
            Self::RightSendsAlt => right,
        }
    }
}

pub(super) struct Held {
    logical: Keystroke,
    alt: bool,
    mapped: bool,
    report_release: bool,
}

impl Held {
    // TerminalInputController retains the logical key for editing bindings
    // and Option chords, even after the modifier is lifted mid-repeat.
    fn repeats_mapping(&self) -> bool {
        self.mapped || self.alt || self.logical.modifiers.alt
    }
}

impl TerminalPane {
    fn key_mode(&self) -> (protocol::Mode, bool) {
        let inner = self.inner.lock().unwrap();
        (
            inner.processor.keyboard.current(),
            inner.term.mode().contains(TermMode::APP_CURSOR),
        )
    }
    fn logical_alt(key: &Keystroke, option: OptionKey) -> bool {
        #[cfg(windows)]
        let (us, left, right) = unsafe {
            use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
                GetKeyState, GetKeyboardLayout, VK_LMENU, VK_RMENU,
            };
            (
                GetKeyboardLayout(0) as usize & 0xffff == 0x0409,
                GetKeyState(VK_LMENU as i32) < 0,
                GetKeyState(VK_RMENU as i32) < 0,
            )
        };
        #[cfg(not(windows))]
        let (us, left, right) = (true, key.modifiers.alt, false);
        // GPUI removes Ctrl+Alt from AltGr. Keep the native composition path
        // unless the user explicitly assigns this right Alt to the terminal.
        (key.modifiers.alt
            || (right && matches!(option, OptionKey::SendsAlt | OptionKey::RightSendsAlt)))
            && option.sends_alt(us, left, right)
    }
    pub fn key_down(
        &self,
        key: &Keystroke,
        option: OptionKey,
        repeat: bool,
        binding: Option<&str>,
    ) -> bool {
        let (mode, app) = self.key_mode();
        let previous = {
            let mut held = self.held_keys.lock().unwrap();
            if held.is_empty() {
                None
            } else {
                held.remove(&protocol::identity(key))
            }
        };
        let remapped_repeat = repeat && previous.as_ref().is_some_and(Held::repeats_mapping);
        let retained = previous.as_ref().filter(|_| remapped_repeat);
        let mapped = binding.and_then(configured_key);
        let (logical, alt, synthetic) = if let Some(held) = retained {
            (&held.logical, held.alt, held.mapped)
        } else if let Some(logical) = mapped.as_ref() {
            (logical, logical.modifiers.alt, true)
        } else {
            (key, Self::logical_alt(key, option), false)
        };
        let action = if repeat {
            Action::Repeat
        } else {
            Action::Press
        };
        let Some(bytes) = mode.bytes(logical, alt, app, action, synthetic) else {
            return false;
        };
        // An encoded key belongs to the terminal even on queue rejection:
        // do not fall through to a second text event. Only a delivered
        // press owns a release. A failed repeat must preserve that owner.
        if !self.write_input(&bytes) {
            if let Some(held) = previous.filter(|_| repeat) {
                self.held_keys.lock().unwrap().insert(protocol::identity(key), held);
            }
            return true;
        }
        // Legacy shells need repeats too. Only schedule a release for an
        // event the application actually requested, never for a legacy key
        // held across the activation of the keyboard protocol.
        if mode.events() || synthetic || alt || logical.modifiers.alt {
            let held = previous.filter(|_| remapped_repeat).unwrap_or_else(|| Held {
                logical: mapped.unwrap_or_else(|| key.clone()),
                alt,
                mapped: synthetic,
                report_release: mode.events(),
            });
            self.held_keys
                .lock()
                .unwrap()
                .insert(protocol::identity(key), held);
        }
        true
    }
    pub fn clear_held_keys(&self) {
        self.held_keys.lock().unwrap().clear();
    }

    pub fn key_up(&self, key: &Keystroke, option: OptionKey) -> bool {
        let held = {
            let mut keys = self.held_keys.lock().unwrap();
            if keys.is_empty() {
                return false;
            }
            keys.remove(&protocol::identity(key))
        };
        let Some(held) = held.filter(|h| h.report_release) else {
            return false;
        };
        let (mode, app) = self.key_mode();
        // As in TerminalInputController.keyUp, only Option chords and
        // remapped bindings keep their original modifiers. Ordinary keys
        // reflect the actual release, including Shift on punctuation.
        let (logical, alt) = if held.repeats_mapping() {
            (&held.logical, held.alt)
        } else {
            (key, Self::logical_alt(key, option))
        };
        let Some(bytes) = mode.bytes(logical, alt, app, Action::Release, held.mapped) else {
            return false;
        };
        // A release is a protocol report. Do not jump out of scrollback
        // or discard a selection made while the key was held.
        self.send_bytes(&bytes)
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn fixture_cols(&self) -> u16 {
        self.inner.lock().unwrap().cols
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub fn fixture_rows(&self) -> u16 {
        self.inner.lock().unwrap().rows
    }
}

/// Named terminal keys in fugue.bind(..., "pane.send_key", { key = ... }).
/// These are logical terminal events. Alt does not depend on the keyboard
/// layout and the result must bypass all workspace shortcuts.
pub(crate) fn configured_key(name: &str) -> Option<Keystroke> {
    let lower = name.to_ascii_lowercase();
    let mut parts = lower.split('+');
    let last = parts.next_back()?;
    let mut modifiers = gpui::Modifiers::default();
    for modifier in parts {
        match modifier {
            "shift" => modifiers.shift = true,
            "ctrl" | "control" | "cmd" | "command" | "super" => modifiers.control = true,
            "alt" | "opt" | "option" => modifiers.alt = true,
            _ => return None,
        }
    }
    let key = match last {
        "return" => "enter",
        "esc" => "escape",
        "page-up" => "pageup",
        "page-down" => "pagedown",
        "enter" | "tab" | "escape" | "backspace" | "delete" | "space" | "up" | "down" | "left"
        | "right" | "home" | "end" | "pageup" | "pagedown" | "insert" | "f1" | "f2" | "f3"
        | "f4" | "f5" | "f6" | "f7" | "f8" | "f9" | "f10" | "f11" | "f12" => last,
        _ if last.len() == 1
            && (last.as_bytes()[0].is_ascii_alphanumeric() || "-=[];',./\\\x60".contains(last)) =>
        {
            last
        }
        _ => return None,
    };
    Some(Keystroke {
        key: key.into(),
        modifiers,
        key_char: None,
    })
}
fn configured_bytes(key: &Keystroke, app_cursor: bool) -> Option<Vec<u8>> {
    encode(key, key.modifiers.alt, app_cursor).or_else(|| {
        // A synthetic event never generates WM_CHAR. Supply printable bytes here.
        if key.modifiers.control || key.modifiers.alt {
            return None;
        }
        if key.key == "space" {
            return Some(vec![b' ']);
        }
        if key.key.len() != 1 {
            return None;
        }
        Some(if key.modifiers.shift {
            key.key.to_ascii_uppercase().into_bytes()
        } else {
            key.key.as_bytes().to_owned()
        })
    })
}
// Wheel gestures on the alternate screen synthesize presses only. Use
// the mode captured under the same grid lock as the scroll decision.
pub(super) fn wheel_arrow(mode: protocol::Mode, app: bool, up: bool) -> Vec<u8> {
    let key = configured_key(if up { "up" } else { "down" }).unwrap();
    mode.bytes(&key, false, app, Action::Press, true).unwrap()
}

impl TerminalPane {
    pub fn send_configured_key(&self, name: &str) -> bool {
        let Some(key) = configured_key(name) else {
            return false;
        };
        if !self.accepts_input() {
            return false;
        }
        // A configured key is a complete stroke. No physical key-up follows
        // it, so encode both edges under one mode and enqueue them together.
        let (mode, app) = self.key_mode();
        let Some(mut bytes) = mode.bytes(&key, key.modifiers.alt, app, Action::Press, true) else {
            return false;
        };
        if let Some(up) = mode.bytes(&key, key.modifiers.alt, app, Action::Release, true) {
            bytes.extend(up);
        }
        self.write_input_if_current(&bytes, None)
    }
}

#[test]
fn refused_press_has_no_release_and_refused_repeat_keeps_the_original_press() {
    let (pane, mut wire) = TerminalPane::fixture_focus();
    pane.fixture_output(b"\x1b[>15u");
    let left = configured_key("left").unwrap();
    let option = OptionKey::Automatic;
    let rejected = |repeat| {
        let backend = pane.backend.lock().unwrap().take();
        let before = pane.input_epoch();
        assert!(pane.key_down(&left, option, repeat, Some("ctrl+a")));
        assert_eq!(pane.input_epoch(), before);
        *pane.backend.lock().unwrap() = backend;
    };
    rejected(false);
    assert!(!pane.key_up(&left, option));
    pane.expect_input(&mut wire, &[]);
    assert!(pane.key_down(&left, option, false, Some("ctrl+a")));
    rejected(true);
    assert!(pane.key_up(&left, option));
    assert!(!pane.key_up(&left, option));
    pane.expect_input(&mut wire, &[b"\x1b[97;5u", b"\x1b[97;5:3u"]);
}

#[test]
fn rejected_configured_key_preserves_selection_and_history() {
    let (pane, _wire) = TerminalPane::fixture_focus();
    pane.fixture_output("one line\r\n".repeat(50).as_bytes());
    pane.scroll_to(4);
    pane.select_cells((0, 1), (2, 1));
    let epoch = pane.input_epoch();
    pane.backend.lock().unwrap().take();
    assert!(!pane.send_configured_key("ctrl+u"));
    assert_eq!(pane.input_epoch(), epoch);
    assert_eq!(pane.history().offset, 4);
    assert_eq!(pane.selected_text().as_deref(), Some("one"));
}

#[test]
fn configured_terminal_keys_use_cursor_mode_and_never_generate_two_text_events() {
    for (key, expected) in [
        ("ctrl+u", b"\x15".as_slice()),
        ("alt+b", b"\x1bb"),
        ("shift+tab", b"\x1b[Z"),
        ("shift+m", b"M"),
        ("space", b" "),
        ("return", b"\r"),
        ("page-down", b"\x1b[6~"),
        ("f5", b"\x1b[15~"),
        ("down", b"\x1bOB"),
    ] {
        assert_eq!(
            configured_bytes(&configured_key(key).unwrap(), true).unwrap(),
            expected,
            "{key}"
        );
    }
    assert_eq!(
        configured_bytes(&configured_key("up").unwrap(), false).unwrap(),
        b"\x1b[A"
    );
    for key in ["", "ctrl+", "not+a", "shift+foo", "ctrl+g>h", "f13"] {
        assert!(configured_key(key).is_none());
    }
}

fn encode(k: &Keystroke, alt: bool, application_cursor: bool) -> Option<Vec<u8>> {
    let m = k.modifiers;
    let key = k.key.as_str();
    if m.platform || (m.alt && matches!(key, "f4" | "space" | "tab")) {
        return None;
    }
    let code = 1 + u8::from(m.shift) + 2 * u8::from(alt) + 4 * u8::from(m.control);
    let csi = |n: u8, suffix: char, ss3: bool| {
        if code != 1 {
            format!("\x1b[{n};{code}{suffix}")
        } else if ss3 {
            format!("\x1bO{suffix}")
        } else if suffix == '~' {
            format!("\x1b[{n}~")
        } else {
            format!("\x1b[{suffix}")
        }
    };
    let sequence = match key {
        "up" | "down" | "right" | "left" | "home" | "end" => {
            let suffix = match key {
                "up" => 'A',
                "down" => 'B',
                "right" => 'C',
                "left" => 'D',
                "home" => 'H',
                _ => 'F',
            };
            csi(1, suffix, application_cursor)
        }
        "f1" | "f2" | "f3" | "f4" => csi(1, (b'P' + key.as_bytes()[1] - b'1') as char, true),
        "insert" | "delete" | "pageup" | "pagedown" | "f5" | "f6" | "f7" | "f8" | "f9" | "f10"
        | "f11" | "f12" => {
            let number = match key {
                "insert" => 2,
                "delete" => 3,
                "pageup" => 5,
                "pagedown" => 6,
                "f5" => 15,
                "f6" => 17,
                "f7" => 18,
                "f8" => 19,
                "f9" => 20,
                "f10" => 21,
                "f11" => 23,
                _ => 24,
            };
            csi(number, '~', false)
        }
        "tab" if m.shift && !m.control => "\x1b[Z".to_owned(),
        _ => {
            let mut bytes = Vec::new();
            if alt {
                bytes.push(0x1b);
            }
            match key {
                "enter" | "return" => bytes.push(b'\r'),
                "backspace" => bytes.push(if m.control { 8 } else { 127 }),
                "tab" => bytes.push(b'\t'),
                "escape" => bytes.push(27),
                "space" if m.control => bytes.push(0),
                "space" if alt || m.alt => bytes.push(b' '),
                _ if m.control && key.len() == 1 && (!m.alt || alt) => {
                    let ch = key.as_bytes()[0].to_ascii_lowercase();
                    bytes.push(match ch {
                        b'a'..=b'z' => ch - 96,
                        b'@' | b'2' | b' ' => 0,
                        b'[' | b'3' => 27,
                        b'\\' | b'4' => 28,
                        b']' | b'5' => 29,
                        b'^' | b'6' => 30,
                        b'_' | b'-' | b'7' => 31,
                        b'?' | b'8' => 127,
                        _ => return None,
                    });
                }
                _ if alt || m.alt => {
                    if let Some(ch) = k.key_char.as_deref().filter(|s| !s.is_empty()) {
                        bytes.extend_from_slice(ch.as_bytes());
                    } else if key.chars().count() == 1 && alt {
                        if m.shift {
                            bytes.extend_from_slice(key.to_uppercase().as_bytes());
                        } else {
                            bytes.extend_from_slice(key.as_bytes());
                        }
                    } else {
                        return None;
                    }
                }
                // GPUI delivers text, dead keys and IME commits through the input
                // handler. Encoding printable keys here too would duplicate them.
                _ => return None,
            }
            return Some(bytes);
        }
    };
    Some(sequence.into_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn option_layout_and_physical_sides() {
        for (mode, expected) in OptionKey::ALL.into_iter().zip([
            [true, false, false],
            [false; 3],
            [true; 3],
            [true, true, false],
            [false, false, true],
        ]) {
            assert_eq!(
                [
                    mode.sends_alt(true, true, false),
                    mode.sends_alt(false, true, false),
                    mode.sends_alt(false, false, true)
                ],
                expected
            );
            assert_eq!(
                serde_json::from_str::<OptionKey>(&serde_json::to_string(&mode).unwrap()).unwrap(),
                mode
            );
        }
    }
    #[test]
    fn alt_text_controls_and_ime_are_mutually_exclusive() {
        let mut k = Keystroke::parse("alt-e").unwrap();
        assert_eq!(encode(&k, true, false).unwrap(), b"\x1be");
        k.key_char = Some("é".into());
        assert_eq!(encode(&k, false, false).unwrap(), "é".as_bytes());
        k.modifiers.alt = false;
        assert!(encode(&k, false, false).is_none());
        assert_eq!(
            encode(&Keystroke::parse("ctrl-alt-a").unwrap(), true, false).unwrap(),
            [27, 1]
        );
        assert!(encode(&Keystroke::parse("alt-f4").unwrap(), true, false).is_none());
    }
    #[test]
    fn cursor_mode_and_xterm_modifiers() {
        for (key, app, expected) in [
            ("up", true, "\x1bOA"),
            ("left", false, "\x1b[D"),
            ("ctrl-left", true, "\x1b[1;5D"),
            ("alt-shift-down", false, "\x1b[1;4B"),
            ("shift-f3", false, "\x1b[1;2R"),
            ("ctrl-delete", false, "\x1b[3;5~"),
            ("f12", false, "\x1b[24~"),
            ("shift-tab", false, "\x1b[Z"),
        ] {
            let k = Keystroke::parse(key).unwrap();
            assert_eq!(
                encode(&k, k.modifiers.alt, app).unwrap(),
                expected.as_bytes()
            );
        }
    }
}
