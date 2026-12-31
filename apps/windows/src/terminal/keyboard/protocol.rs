//! Input modes negotiated on the PTY. The existing VT observer sees snapshots,
//! split reads and OSC strings in exactly the same order as the display.
use super::*;
use alacritty_terminal::vte::Params;

const EVENTS: u8 = 2;
const ALTERNATES: u8 = 4;
const ALL: u8 = 8;
const TEXT: u8 = 16;

#[derive(Default, Clone, Copy)]
pub(crate) struct Mode {
    flags: u8,
    modify: bool,
    no_alt_prefix: bool,
}

#[derive(Default)]
pub(crate) struct State {
    // Ghostty keeps eight flag slots per screen, independent of the
    // xterm resource setting and the legacy Alt escape preference.
    flags: [[u8; 8]; 2],
    screen: usize,
    modify: bool,
    no_alt_prefix: bool,
}
impl State {
    pub(crate) fn current(&self) -> Mode {
        Mode {
            flags: self.flags[self.screen][0],
            modify: self.modify,
            no_alt_prefix: self.no_alt_prefix,
        }
    }

    pub(crate) fn csi(&mut self, params: &Params, prefix: &[u8], action: char) -> Option<String> {
        let mut args = params.iter().map(|p| p[0]);
        let first = args.next().unwrap_or(0);
        let second = args.next().unwrap_or(0);
        let flags = &mut self.flags[self.screen];
        let bits = (first & 31) as u8;
        match (prefix, action) {
            (b">", 'u') => {
                flags.rotate_right(1);
                flags[0] = bits;
            }
            (b"<", 'u') => {
                let n = (first.max(1) as usize).min(flags.len());
                flags[..n].fill(0);
                flags.rotate_left(n);
            }
            (b"=", 'u') => match second {
                0 | 1 => flags[0] = bits,
                2 => flags[0] |= bits,
                3 => flags[0] &= !bits,
                _ => {}
            },
            (b"?", 'u') if first == 0 => return Some(format!("\x1b[?{}u", flags[0])),
            (b">", 'm') if first == 4 => self.modify = second == 2,
            (b">", 'n') if first == 4 => self.modify = false,
            (b"?", 'h' | 'l') => {
                for p in params.iter() {
                    match p[0] {
                        47 | 1047 | 1049 => self.screen = usize::from(action == 'h'),
                        1036 => self.no_alt_prefix = action == 'l',
                        _ => {}
                    }
                }
            }
            _ => {}
        }
        None
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Action {
    Press,
    Repeat,
    Release,
}

fn shifted(c: char) -> char {
    const BASE: &str = "`1234567890-=[]\\;',./";
    const SHIFT: &str = "~!@#$%^&*()_+{}|:\"<>?";
    BASE.find(c)
        .map_or_else(|| c.to_ascii_uppercase(), |i| SHIFT.as_bytes()[i] as char)
}

// GPUI turns Shift+2 into "@" and removes Shift for shortcut matching.
// Reconstruct the base character using the active layout for CSI-u.
fn base(key: &str, shift: &mut bool) -> Option<char> {
    if key == "space" {
        return Some(' ');
    }
    let mut chars = key.chars();
    let c = chars.next()?;
    if chars.next().is_some() || c.is_control() {
        return None;
    }
    #[cfg(windows)]
    if !*shift && !c.is_alphanumeric() && c.len_utf16() == 1 {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
            MapVirtualKeyW, VkKeyScanW, MAPVK_VK_TO_CHAR,
        };
        let vk = unsafe { VkKeyScanW(c as u16) };
        if vk >> 8 == 1 {
            let mapped = unsafe { MapVirtualKeyW((vk & 255) as u32, MAPVK_VK_TO_CHAR) };
            if let Some(raw) = char::from_u32(mapped & 0xffff).filter(|v| !v.is_control()) {
                *shift = true;
                return Some(raw.to_ascii_lowercase());
            }
        }
    }
    Some(c.to_lowercase().next().unwrap_or(c))
}

pub(super) fn identity(k: &Keystroke) -> String {
    let mut shift = k.modifiers.shift;
    base(&k.key, &mut shift).map_or_else(|| k.key.clone(), |c| c.to_string())
}

// Kitty's second alternate identifies the physical US-layout position,
// independent of the character produced by the active input language.
#[cfg(windows)]
fn physical_key(c: char) -> Option<char> {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        MapVirtualKeyW, VkKeyScanW, MAPVK_VK_TO_VSC,
    };
    if c.len_utf16() != 1 {
        return None;
    }
    let vk = unsafe { VkKeyScanW(c as u16) };
    if vk < 0 || vk >> 8 != 0 {
        return None;
    }
    let scan = unsafe { MapVirtualKeyW(vk as u32, MAPVK_VK_TO_VSC) } as usize;
    Some(match scan {
        2..=13 => b"1234567890-="[scan - 2],
        16..=27 => b"qwertyuiop[]"[scan - 16],
        30..=41 => b"asdfghjkl;'`"[scan - 30],
        43..=53 => b"\\zxcvbnm,./"[scan - 43],
        _ => return None,
    } as char)
}

fn alternates(
    out: &mut String,
    key: char,
    shifted: bool,
    text: Option<char>,
    physical: Option<char>,
) {
    let alternate = text.filter(|c| shifted && *c != key);
    if let Some(c) = alternate {
        out.push_str(&format!(":{}", c as u32));
    }
    if let Some(c) = physical.filter(|c| *c != key && Some(*c) != text) {
        if alternate.is_none() {
            out.push(':');
        }
        out.push_str(&format!(":{}", c as u32));
    }
}

fn functional(key: &str) -> Option<(u32, char)> {
    Some(match key {
        "enter" | "return" => (13, 'u'),
        "escape" => (27, 'u'),
        "tab" => (9, 'u'),
        "backspace" => (127, 'u'),
        "insert" => (2, '~'),
        "delete" => (3, '~'),
        "pageup" => (5, '~'),
        "pagedown" => (6, '~'),
        "up" => (1, 'A'),
        "down" => (1, 'B'),
        "right" => (1, 'C'),
        "left" => (1, 'D'),
        "home" => (1, 'H'),
        "end" => (1, 'F'),
        "f1" => (1, 'P'),
        "f2" => (1, 'Q'),
        "f3" => (13, '~'),
        "f4" => (1, 'S'),
        _ => match key.strip_prefix('f')?.parse::<u32>().ok()? {
            n @ 5..=12 => ([15, 17, 18, 19, 20, 21, 23, 24][(n - 5) as usize], '~'),
            n @ 13..=24 => (57376 + n - 13, 'u'),
            _ => return None,
        },
    })
}

impl Mode {
    pub(super) fn events(self) -> bool {
        self.flags & EVENTS != 0
    }

    pub(super) fn bytes(
        self,
        k: &Keystroke,
        alt: bool,
        app: bool,
        action: Action,
        synthetic: bool,
    ) -> Option<Vec<u8>> {
        let key = k.key.as_str();
        let m = k.modifiers;
        if m.platform || (!synthetic && m.alt && matches!(key, "f4" | "space" | "tab")) {
            return None;
        }
        let release = action == Action::Release;
        let all = self.flags & ALL != 0;
        let basic = matches!(key, "tab" | "enter" | "return" | "backspace");
        if release && (!self.events() || (!all && basic)) {
            return None;
        }
        let mut shift = m.shift;
        let base = base(key, &mut shift);
        let mods = 1 + u8::from(shift) + 2 * u8::from(alt) + 4 * u8::from(m.control);
        let text = k
            .key_char
            .as_deref()
            .filter(|t| !t.is_empty() && !t.chars().any(char::is_control));
        let printable = text
            .and_then(|s| s.chars().next())
            .or_else(|| base.map(|c| if shift { shifted(c) } else { c }));
        let legacy = || {
            if synthetic {
                configured_bytes(k, app)
            } else {
                encode(k, alt, app)
            }
        };
        if self.flags == 0 {
            if mods > 1 {
                let code = match key {
                    "enter" | "return" if self.modify || mods != 3 => Some(13),
                    "tab" if self.modify || mods > 3 => Some(9),
                    "backspace" if self.modify && mods != 5 => Some(127),
                    "escape" if mods != 3 => Some(27),
                    _ if self.modify => printable
                        .filter(|&c| mods > 2 || c == ' ' || ('@'..='\x7f').contains(&c))
                        .map(u32::from),
                    _ => None,
                };
                if let Some(code) = code {
                    return Some(format!("\x1b[27;{mods};{code}~").into_bytes());
                }
            }
            let mut bytes = legacy()?;
            if self.no_alt_prefix && alt && base.is_some() && bytes.first() == Some(&27) {
                bytes.remove(0);
            }
            return Some(bytes);
        }
        if !all && !release {
            if basic && mods == 1 {
                return legacy();
            }
            if base.is_some() && !m.control && !alt {
                // Leave ordinary printable keys, dead keys and text composition
                // to the GPUI input handler unless a matching release is due.
                if !synthetic && !self.events() && !m.alt {
                    return None;
                }
                if let Some(text) = text {
                    return Some(text.as_bytes().to_vec());
                }
                if !synthetic && key != "space" {
                    return None;
                }
                return Some(printable?.to_string().into_bytes());
            }
        }

        let (code, suffix) = functional(key).or_else(|| base.map(|c| (c as u32, 'u')))?;
        let event = if self.events() {
            match action {
                Action::Press => 1,
                Action::Repeat => 2,
                Action::Release => 3,
            }
        } else {
            0
        };
        let mut out = String::from("\x1b[");
        if !matches!(suffix, 'u' | '~') {
            if event > 0 {
                out.push_str(&format!("1;{mods}:{event}"))
            } else if mods > 1 {
                out.push_str(&format!("1;{mods}"))
            }
        } else {
            out.push_str(&code.to_string());
            if let Some(key) = base.filter(|_| self.flags & ALTERNATES != 0) {
                #[cfg(windows)]
                let physical = if synthetic || text.is_some_and(|s| s.chars().count() > 1) {
                    None
                } else {
                    physical_key(key)
                };
                #[cfg(not(windows))]
                let physical = None;
                alternates(
                    &mut out,
                    key,
                    shift,
                    if release { None } else { printable },
                    physical,
                );
            }
            if event > 1 {
                out.push_str(&format!(";{mods}:{event}"))
            } else if mods > 1 {
                out.push_str(&format!(";{mods}"))
            }
            if self.flags & TEXT != 0 && !release && !m.control && !alt && base.is_some() {
                let chars = if let Some(s) = text {
                    s.to_string()
                } else {
                    printable?.to_string()
                };
                if event <= 1 && mods == 1 {
                    out.push(';');
                }
                out.push(';');
                out.push_str(
                    &chars
                        .chars()
                        .map(|c| (c as u32).to_string())
                        .collect::<Vec<_>>()
                        .join(":"),
                );
            }
        }
        out.push(suffix);
        Some(out.into_bytes())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::terminal::{TermEventProxy, TerminalFocus};
    use std::sync::{Arc, Mutex};
    use Action::*;

    fn input(flags: u8, name: &str, text: &str, action: Action) -> Option<String> {
        let mut k = configured_key(name).unwrap();
        k.key_char = Some(text.into());
        Mode {
            flags,
            ..Default::default()
        }
        .bytes(&k, k.modifiers.alt, false, action, false)
        .map(|b| String::from_utf8(b).unwrap())
    }

    #[test]
    fn alternate_keys_distinguish_layout_letters_from_physical_keys() {
        let mut out = String::from("\x1b[1092");
        alternates(&mut out, 'ф', false, Some('ф'), Some('a'));
        assert_eq!(out, "\x1b[1092::97");
        out.clear();
        alternates(&mut out, 'ф', true, Some('Ф'), Some('a'));
        assert_eq!(out, ":1060:97");
        out.clear();
        alternates(&mut out, 'a', true, Some('A'), Some('a'));
        assert_eq!(out, ":65");
    }

    #[test]
    fn shifted_text_and_event_types_match_ghostty() {
        for (flags, action, expected) in [
            (7, Press, "A"),
            (7, Repeat, "A"),
            (7, Release, "\x1b[97;2:3u"),
            (15, Press, "\x1b[97:65;2u"),
            (15, Repeat, "\x1b[97:65;2:2u"),
            (15, Release, "\x1b[97;2:3u"),
            (31, Press, "\x1b[97:65;2;65u"),
        ] {
            assert_eq!(input(flags, "shift+a", "A", action).unwrap(), expected);
        }
        assert_eq!(input(31, "a", "a", Press).unwrap(), "\x1b[97;;97u");
        assert_eq!(input(15, "shift+1", "!", Press).unwrap(), "\x1b[49:33;2u");
        assert!(input(0, "shift+a", "A", Release).is_none());
        assert!(input(3, "enter", "\r", Release).is_none());
        assert!(input(3, "tab", "\t", Release).is_none());
        assert_eq!(input(15, "enter", "\r", Release).unwrap(), "\x1b[13;1:3u");
    }
    #[test]
    fn application_modifiers_preserve_ordinary_text_delivery() {
        for (name, s) in [
            ("shift+2", "@"),
            ("shift+;", ":"),
            ("shift+/", "?"),
            ("shift+a", "A"),
        ] {
            // GPUI passes unconsumed printable events on to WM_CHAR.
            assert_eq!(input(1, name, s, Press), None);
        }
        for (flags, k, text, expected) in [
            (1, "shift+enter", "\r", "\x1b[13;2u"),
            (1, "enter", "\r", "\r"),
            (0, "shift+enter", "\r", "\x1b[27;2;13~"),
            (0, "enter", "\r", "\r"),
            (1, "ctrl+shift+2", "@", "\x1b[50;6u"),
            (1, "alt+shift+2", "@", "\x1b[50;4u"),
            (8, "shift+2", "@", "\x1b[50;2u"),
            (1, "ctrl+[", "[", "\x1b[91;5u"),
            (1, "ctrl+i", "i", "\x1b[105;5u"),
            (1, "f3", "", "\x1b[13~"),
            (3, "down", "", "\x1b[1;1:1B"),
            (1, "home", "", "\x1b[H"),
            (0, "ctrl+[", "[", "\x1b"),
            (0, "ctrl+i", "i", "\t"),
        ] {
            assert_eq!(input(flags, k, text, Press).unwrap(), expected, "{k}");
        }
        let mut composed = configured_key("alt+2").unwrap();
        composed.key_char = Some("™".into());
        assert_eq!(
            Mode {
                flags: 1,
                ..Default::default()
            }
            .bytes(&composed, false, false, Press, false)
            .unwrap(),
            "™".as_bytes()
        );
    }

    #[test]
    fn split_negotiation_and_queries_follow_the_active_screen() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[?u");
        pane.expect_input(&mut wire, &[]);
        let replies = Arc::new(Mutex::new(Vec::new()));
        let record = replies.clone();
        pane.inner.lock().unwrap().processor.reply = Some(TermEventProxy {
            title: Default::default(),
            dirty_rev: Default::default(),
            reply_tx: Arc::new(Mutex::new(Some(crate::terminal::queries::Replies::recording(move |b: &[u8]| {
                record.lock().unwrap().extend_from_slice(b)
            })))),
        });
        for b in b"\x1b[>1u\x1b[=6;2u\x1b[?u\x1b[=2;3u\x1b[?1049h\x1b[?u\x1b[>15u\x1b[?u\x1b[?1049l\x1b[?u\x1b[<u\x1b[?u" {
            pane.fixture_output(&[*b]);
        }
        assert_eq!(
            &*replies.lock().unwrap(),
            b"\x1b[?7u\x1b[?0u\x1b[?15u\x1b[?5u\x1b[?0u"
        );
        pane.fixture_output(&b"\x1b[>3u".repeat(128));
        pane.fixture_output(b"\x1b[<7u");
        assert_eq!(pane.key_mode().0.flags, 3);
        pane.fixture_output(b"\x1b[<200u");
        assert_eq!(pane.key_mode().0.flags, 0);
        pane.fixture_output(b"\x1b[=31u\x1b[>4;2m\x1bc");
        assert_eq!(pane.key_mode().0.flags, 0);
        assert!(!pane.key_mode().0.modify);
        pane.fixture_output(b"\x1b[>15u");
        assert!(pane.key_down(
            &configured_key("ctrl+i").unwrap(),
            OptionKey::SendsAlt,
            false,
            None
        ));
        pane.reset_terminal();
        replies.lock().unwrap().clear();
        pane.fixture_output(b"\x1b[?u\x1b[>15u");
        assert_eq!(&*replies.lock().unwrap(), b"\x1b[?0u");
        assert!(!pane.key_up(&configured_key("i").unwrap(), OptionKey::Automatic));
    }

    #[test]
    fn xterm_and_logical_alt_preferences_are_scoped() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        for (seq, k, expected) in [
            ("\x1b[>4;2m", "shift+2", "\x1b[27;2;64~"),
            ("", "ctrl+[", "\x1b[27;5;91~"),
            ("\x1b[>4n", "ctrl+[", "\x1b"),
            ("\x1b[?1036l", "alt+b", "b"),
            ("\x1b[?1036h", "alt+b", "\x1bb"),
            ("\x1b[>3u", "alt+b", "\x1b[98;3u\x1b[98;3:3u"),
            ("", "down", "\x1b[1;1:1B\x1b[1;1:3B"),
            ("", "return", "\r"),
            ("\x1b[<u", "alt+b", "\x1bb"),
        ] {
            pane.fixture_output(seq.as_bytes());
            assert!(pane.send_configured_key(k));
            pane.expect_input(&mut wire, &[expected.as_bytes()]);
        }
    }

    #[test]
    fn shell_edits_keep_their_meaning_after_modifier_lift() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        for negotiated in [false, true] {
            if negotiated {
                pane.fixture_output(b"\x1b[>3u");
            }
            for (chord, physical, mapping, legacy, code, mods) in [
                ("ctrl+left", "left", "ctrl+a", "\x01", 97, 5),
                ("ctrl+right", "right", "ctrl+e", "\x05", 101, 5),
                ("ctrl+backspace", "backspace", "ctrl+u", "\x15", 117, 5),
                ("alt+left", "left", "alt+b", "\x1bb", 98, 3),
                ("alt+right", "right", "alt+f", "\x1bf", 102, 3),
            ] {
                let key = configured_key(chord).unwrap();
                let lifted = configured_key(physical).unwrap();
                let option = OptionKey::ComposesCharacters;
                assert!(pane.key_down(&key, option, false, Some(mapping)));
                assert!(pane.key_down(&lifted, option, true, None));
                assert!(pane.key_down(&lifted, option, true, None));
                assert_eq!(pane.key_up(&lifted, option), negotiated);
                assert!(!pane.key_up(&lifted, option));
                if negotiated {
                    let press = format!("\x1b[{code};{mods}u");
                    let repeat = format!("\x1b[{code};{mods}:2u");
                    let release = format!("\x1b[{code};{mods}:3u");
                    pane.expect_input(
                        &mut wire,
                        &[
                            press.as_bytes(),
                            repeat.as_bytes(),
                            repeat.as_bytes(),
                            release.as_bytes(),
                        ],
                    );
                } else {
                    pane.expect_input(&mut wire, &[legacy.as_bytes(); 3]);
                }
            }
        }
    }

    #[test]
    fn alt_repeats_preserve_the_initial_choice_and_clear_on_new_press() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let alt = configured_key("alt+b").unwrap();
        let bare = configured_key("b").unwrap();
        assert!(pane.key_down(&alt, OptionKey::SendsAlt, false, None));
        assert!(pane.key_down(&bare, OptionKey::ComposesCharacters, true, None));
        pane.fixture_output(b"\x1b[>3u");
        assert!(!pane.key_up(&bare, OptionKey::SendsAlt));
        pane.expect_input(&mut wire, &[b"\x1bb", b"\x1bb"]);
        // A new press replaces a missed key-up instead of replaying the stale mapping.
        let left = configured_key("left").unwrap();
        assert!(pane.key_down(&left, OptionKey::SendsAlt, false, Some("alt+b")));
        assert!(pane.key_down(&left, OptionKey::SendsAlt, false, None));
        assert!(pane.key_up(&left, OptionKey::SendsAlt));
        pane.expect_input(&mut wire, &[b"\x1b[98;3u", b"\x1b[1;1:1D", b"\x1b[1;1:3D"]);
    }

    #[test]
    fn focus_and_ime_interrupt_repeats_without_leaking_into_another_view() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let (other, mut second) = TerminalPane::fixture_focus();
        let mut focus = TerminalFocus::default();
        focus.update(Some(pane.clone()));
        let right = configured_key("right").unwrap();
        let option = OptionKey::Automatic;
        assert!(pane.key_down(&right, option, false, Some("ctrl+e")));
        focus.update(Some(other.clone()));
        assert!(!other.key_up(&right, option));
        focus.update(Some(pane.clone()));
        assert!(pane.key_down(&right, option, true, None));
        assert!(!pane.key_up(&right, option));
        pane.fixture_output(b"\x1b[>3u");
        assert!(pane.key_down(&right, option, false, Some("ctrl+e")));
        pane.clear_held_keys();
        assert!(!pane.key_up(&right, option));
        pane.expect_input(&mut wire, &[b"\x05", b"\x1b[C", b"\x1b[101;5u"]);
        other.expect_input(&mut second, &[]);
    }

    #[test]
    fn ordinary_key_release_tracks_modifiers_changed_during_press() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        pane.fixture_output(b"\x1b[>15u");
        for (down, up, initial, mods) in [
            ("shift+down", "down", 2, 1),
            ("down", "ctrl+down", 1, 5),
            ("ctrl+down", "shift+down", 5, 2),
            ("down", "alt+down", 1, 3),
            ("alt+down", "down", 3, 3),
        ] {
            let option = OptionKey::SendsAlt;
            let press = configured_key(down).unwrap();
            let release = configured_key(up).unwrap();
            assert!(pane.key_down(&press, option, false, None));
            assert!(pane.key_up(&release, option));
            let start = format!("\x1b[1;{initial}:1B");
            let end = format!("\x1b[1;{mods}:3B");
            pane.expect_input(&mut wire, &[start.as_bytes(), end.as_bytes()]);
        }
    }

    #[test]
    fn release_requires_matching_focused_press_and_preserves_only_bindings() {
        let (pane, mut wire) = TerminalPane::fixture_focus();
        let mut focus = TerminalFocus::default();
        focus.update(Some(pane.clone()));
        pane.fixture_output(b"\x1b[>15u");
        let k = configured_key("ctrl+shift+a").unwrap();
        let plain = configured_key("a").unwrap();
        let send =
            |k, repeat, binding| assert!(pane.key_down(k, OptionKey::SendsAlt, repeat, binding));
        send(&k, false, None);
        send(&k, true, None);
        assert!(pane.key_up(&plain, OptionKey::SendsAlt));
        assert!(!pane.key_up(&plain, OptionKey::SendsAlt));
        pane.expect_input(
            &mut wire,
            &[b"\x1b[97:65;6u", b"\x1b[97:65;6:2u", b"\x1b[97;1:3u"],
        );
        let left = configured_key("ctrl+left").unwrap();
        send(&left, false, Some("ctrl+a"));
        assert!(pane.key_up(&left, OptionKey::SendsAlt));
        pane.expect_input(&mut wire, &[b"\x1b[97;5u", b"\x1b[97;5:3u"]);
        send(&k, false, None);
        focus.update(None);
        focus.update(Some(pane.clone()));
        assert!(!pane.key_up(&plain, OptionKey::SendsAlt));
        send(&k, false, None);
        pane.fixture_output(b"\x1b[<u");
        assert!(!pane.key_up(&plain, OptionKey::SendsAlt));
        pane.expect_input(&mut wire, &[b"\x1b[97:65;6u", b"\x1b[97:65;6u"]);
    }
}
