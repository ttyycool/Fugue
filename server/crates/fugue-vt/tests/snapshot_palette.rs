//! The Web Shell page attaches to a terminal with its VT rendering (`format_vt`) and then
//! paints it with the page's theme. Palette entries a program never touched must not appear
//! in that rendering as OSC 4: they would repaint the page's 16 theme colours with libghostty's
//! built-in defaults. Entries a program did set (OSC 4) must still be carried, and an entry
//! reset again with OSC 104 must drop out. The rendering starts with a bare OSC 104 so a client
//! that re-applies a snapshot (resync) drops overrides the program has since reset.
use fugue_vt::HeadlessTerminal;

fn osc4_entries(vt: &[u8]) -> Vec<String> {
    let text = String::from_utf8_lossy(vt);
    let mut out = Vec::new();
    let mut rest = text.as_ref();
    while let Some(at) = rest.find("\x1b]4;") {
        let body = &rest[at + 4..];
        let end = body.find(['\x07', '\x1b']).unwrap_or(body.len());
        out.push(body[..end].to_string());
        rest = &body[end..];
    }
    out
}

fn vt_after(input: &[u8]) -> Vec<u8> {
    let mut term = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
    term.write(input);
    term.format_vt().unwrap()
}

#[test]
fn fresh_terminal_emits_no_palette() {
    let vt = vt_after(b"\x1b[34mblue\x1b[0m \x1b[37mwhite\x1b[0m");
    let entries = osc4_entries(&vt);
    assert!(entries.is_empty(), "default palette leaked: {} entries, first {:?}", entries.len(), entries.first());
    assert!(vt.starts_with(b"\x1b]104\x07"), "no palette reset first: {:?}", String::from_utf8_lossy(&vt[..vt.len().min(40)]));
    // The cells keep their palette index so the page resolves them with its own theme.
    let text = String::from_utf8_lossy(&vt);
    assert!(text.contains("blue") && text.contains("white"), "content lost: {text:?}");
}

#[test]
fn program_set_entries_are_emitted() {
    let vt = vt_after(b"\x1b]4;1;#ff0000\x07\x1b]4;200;rgb:12/34/56\x07\x1b[31mred");
    let entries = osc4_entries(&vt);
    assert_eq!(entries.len(), 2, "expected only the two set entries, first {:?}", entries.first());
    assert!(entries.iter().any(|e| e.starts_with("1;") && e.to_ascii_lowercase().contains("ff/00/00")),
        "entry 1 missing: {entries:?}");
    assert!(entries.iter().any(|e| e.starts_with("200;") && e.to_ascii_lowercase().contains("12/34/56")),
        "entry 200 missing: {entries:?}");
}

#[test]
fn reset_entries_drop_out() {
    let vt = vt_after(b"\x1b]4;1;#ff0000\x07\x1b]4;2;#00ff00\x07\x1b]104;1\x07");
    let entries = osc4_entries(&vt);
    assert_eq!(entries.len(), 1, "first {:?}", entries.first());
    assert!(entries[0].starts_with("2;"), "{entries:?}");

    let vt = vt_after(b"\x1b]4;1;#ff0000\x07\x1b]104\x07");
    assert!(osc4_entries(&vt).is_empty(), "{} entries left", osc4_entries(&vt).len());
}

#[test]
fn rendering_replays_the_set_entries() {
    // Feeding the rendering to a fresh terminal gives the same palette state back.
    let vt = vt_after(b"\x1b]4;5;#abcdef\x07x");
    let mut copy = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
    copy.write(&vt);
    assert_eq!(osc4_entries(&copy.format_vt().unwrap()), osc4_entries(&vt));
}

#[test]
fn ghostsnp_round_trip_keeps_overrides_apart_from_defaults() {
    // The app attaches with the binary GHOSTSNP snapshot, not the VT rendering; a terminal
    // restored from it still tells program-set entries apart from the defaults.
    let mut term = HeadlessTerminal::new(80, 24, 1024 * 1024).unwrap();
    term.write(b"\x1b]4;6;#102030\x07y");
    let restored = HeadlessTerminal::decode_snapshot(&term.encode_snapshot().unwrap()).unwrap();
    let entries = osc4_entries(&restored.format_vt().unwrap());
    assert_eq!(entries.len(), 1, "first {:?}", entries.first());
    assert!(entries[0].starts_with("6;") && entries[0].contains("10/20/30"), "{entries:?}");
}
