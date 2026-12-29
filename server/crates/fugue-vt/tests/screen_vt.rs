//! `format_screen_vt`: the screen as VT text without its scrollback, for reading an agent's input
//! box: the closing cursor position counts from the first line of the text.
use fugue_vt::HeadlessTerminal;

/// The text's rows without their escape sequences, and the closing cursor position (from 0).
fn read(vt: &[u8]) -> (Vec<String>, (usize, usize)) {
    let vt = String::from_utf8_lossy(vt);
    let (mut rows, mut cursor) = (vec![String::new()], (0, 0));
    let mut chars = vt.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\u{1b}' if chars.peek() == Some(&'[') => {
                chars.next();
                let mut params = String::new();
                let end = loop {
                    let c = chars.next().unwrap();
                    if ('@'..='~').contains(&c) {
                        break c;
                    }
                    params.push(c);
                };
                let mut n = params.split(';').map(|n| n.parse::<usize>().unwrap_or(1));
                match end {
                    'H' => cursor = (n.next().unwrap() - 1, n.next().unwrap_or(1) - 1),
                    'C' => rows.last_mut().unwrap().push_str(&" ".repeat(n.next().unwrap())),
                    _ => {}
                }
            }
            '\u{1b}' if chars.peek() == Some(&']') => while !matches!(chars.next(), Some('\u{7}') | None) {},
            '\u{1b}' => {
                chars.next();
            }
            '\n' => rows.push(String::new()),
            c if c.is_control() => {}
            c => rows.last_mut().unwrap().push(c),
        }
    }
    (rows, cursor)
}

#[test]
fn the_cursor_counts_from_the_first_row_whatever_is_above_the_screen() {
    for (above, below) in [(0, 0), (2, 0), (40, 0), (40, 2)] {
        let mut t = HeadlessTerminal::new(40, 10, 1024 * 1024).unwrap();
        // A colour left on above the screen is still on in it.
        t.write(b"\x1b[31m");
        for i in 0..above + 6 - below {
            t.write(format!("line {i}\r\n").as_bytes());
        }
        let rule = "─".repeat(40);
        t.write(format!("\x1b[H\x1b[{}B\x1b[J{rule}\r\n> typed text\r\n{rule}\x1b[1A\r\x1b[12C", 5 - below).as_bytes());
        let (rows, cursor) = read(&t.format_screen_vt().unwrap());
        assert!(rows.len() <= 10, "{above}/{below}: {rows:?}");
        assert!(rows[cursor.0].starts_with("> typed text"), "{above}/{below}: {cursor:?} {rows:?}");
        assert_eq!(cursor.1, 12);
        // With the scrollback in front the same position is a row of it.
        if above == 40 {
            let (all, cursor) = read(&t.format_vt().unwrap());
            assert!(!all[cursor.0].starts_with("> typed text"));
        }
    }
}
