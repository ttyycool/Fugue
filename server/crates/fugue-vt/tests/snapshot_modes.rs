//! A client that attaches to a running TUI gets the server's terminal as a `GHOSTSNP` snapshot
//! and then applies the live output that follows. If the snapshot dropped any state the TUI set
//! earlier (scroll region, origin mode, pending wrap, charsets, ...), the client's screen would
//! drift from the server's as soon as the TUI relies on it, and stay wrong until a resize makes
//! the TUI redraw everything. Each case sets one piece of state, snapshots mid-stream, feeds the
//! same continuation to both terminals, and requires identical screens and VT renderings.
use fugue_vt::HeadlessTerminal;

fn assert_snapshot_continues_identically(
    name: &str,
    cols: u16,
    rows: u16,
    setup: &[u8],
    continuation: &[u8],
) {
    let mut original = HeadlessTerminal::new(cols, rows, 1024 * 1024).unwrap();
    original.write(setup);
    let snap = original.encode_snapshot().unwrap();
    let mut restored = HeadlessTerminal::decode_snapshot(&snap).unwrap();
    assert_eq!(
        restored.dimensions(),
        (cols, rows),
        "{name}: snapshot changed the grid size"
    );
    assert_eq!(
        restored.is_alt_screen(),
        original.is_alt_screen(),
        "{name}: alt screen state lost"
    );

    original.write(continuation);
    restored.write(continuation);
    let a = original.viewport_plain(false).unwrap();
    let b = restored.viewport_plain(false).unwrap();
    assert_eq!(
        a, b,
        "{name}: restored screen drifted from the original\n--- original\n{a}\n--- restored\n{b}"
    );
    assert_eq!(
        original.format_vt().unwrap(),
        restored.format_vt().unwrap(),
        "{name}: restored VT rendering drifted from the original"
    );
    assert_eq!(
        original.format_plain(false, false).unwrap(),
        restored.format_plain(false, false).unwrap(),
        "{name}: restored scrollback drifted from the original"
    );
}

fn numbered_lines(n: usize) -> Vec<u8> {
    let mut out = Vec::new();
    for i in 0..n {
        out.extend_from_slice(format!("line {i:02}\r\n").as_bytes());
    }
    out
}

#[test]
fn scroll_region_and_origin_mode_survive_a_snapshot() {
    let mut setup = numbered_lines(30);
    // DECSTBM rows 5..15, DECOM on, cursor to the region's last row.
    setup.extend_from_slice(b"\x1b[5;15r\x1b[?6h\x1b[11;1Hbottom");
    // More newlines scroll only inside the region; CUP is relative to the region.
    let continuation = b"\r\nA\r\nB\r\nC\x1b[1;1Htop-of-region\x1b[?6l\x1b[1;1Hscreen-top";
    assert_snapshot_continues_identically("DECSTBM+DECOM", 60, 24, &setup, continuation);
}

#[test]
fn scroll_region_on_the_alternate_screen_survives_a_snapshot() {
    let mut setup = numbered_lines(10);
    setup.extend_from_slice(b"\x1b[?1049h\x1b[2J\x1b[H");
    setup.extend_from_slice(b"header\x1b[3;20r\x1b[20;1Hlast");
    let continuation = b"\r\nscroll1\r\nscroll2\x1bM\x1b[3;1H\x1bMrev\x1b[2;1Hstatus";
    assert_snapshot_continues_identically("alt+DECSTBM", 50, 24, &setup, continuation);
}

#[test]
fn pending_wrap_survives_a_snapshot() {
    // Exactly `cols` characters leaves the cursor in the pending-wrap state.
    let mut setup = b"\x1b[2;1H".to_vec();
    setup.extend(std::iter::repeat(b'x').take(40));
    assert_snapshot_continues_identically("pending wrap", 40, 10, &setup, b"WRAPPED");
}

#[test]
fn autowrap_off_survives_a_snapshot() {
    let setup = b"\x1b[?7l\x1b[1;1H".to_vec();
    let mut continuation = Vec::new();
    continuation.extend(std::iter::repeat(b'y').take(55));
    assert_snapshot_continues_identically("DECAWM off", 40, 10, &setup, &continuation);
}

#[test]
fn saved_cursor_and_attributes_survive_a_snapshot() {
    let setup = b"\x1b[5;7H\x1b[1;31m\x1b7\x1b[0m\x1b[1;1Hplain";
    assert_snapshot_continues_identically("DECSC", 40, 10, setup, b"\x1b8restored");
}

#[test]
fn dec_special_graphics_charset_survives_a_snapshot() {
    let setup = b"\x1b(0lqqk\r\n";
    assert_snapshot_continues_identically(
        "G0 DEC graphics",
        40,
        10,
        setup,
        b"x  x\r\nmqqj\x1b(Bok",
    );
}

#[test]
fn insert_mode_and_tab_stops_survive_a_snapshot() {
    let setup = b"\x1b[3g\x1b[1;13H\x1bH\x1b[1;1Habcdef\x1b[1;1H\x1b[4h";
    assert_snapshot_continues_identically("IRM+tabs", 40, 10, setup, b"INS\r\n\tTAB");
}

#[test]
fn left_right_margins_survive_a_snapshot() {
    let mut setup = numbered_lines(5);
    setup.extend_from_slice(b"\x1b[?69h\x1b[5;20s\x1b[1;10r\x1b[10;5H");
    let continuation = b"0123456789abcdefghijklmnop\r\nnext";
    assert_snapshot_continues_identically("DECLRMM", 40, 12, &setup, continuation);
}

#[test]
fn wide_and_combining_characters_survive_a_snapshot() {
    let setup = "中文宽字符 e\u{301} 👍🏽 ⚠\u{fe0f} |".as_bytes();
    let continuation = "\r\n续写 🚀 ok\x1b[1;3H改".as_bytes();
    assert_snapshot_continues_identically("wide chars", 30, 6, setup, continuation);
}

#[test]
fn snapshot_taken_inside_a_synchronized_update_continues_identically() {
    let setup = b"\x1b[?1049h\x1b[?2026h\x1b[2J\x1b[Hframe-1 half";
    assert_snapshot_continues_identically(
        "BSU/ESU",
        40,
        10,
        setup,
        b" done\x1b[?2026l\x1b[3;1Hafter",
    );
}
