//! Jump to Prompt in the Web Shell: the page gets a terminal as VT text (`format_vt`), which
//! carries no OSC 133 marks, so the server sends where the prompts are with it. These tests pin
//! what that needs: the rows are found, and a terminal fed the VT text has its rows in the same
//! places counted from the top of the active screen (the page maps them that way).
use fugue_vt::HeadlessTerminal;

fn session(prompts: usize, trailing_blank: bool) -> HeadlessTerminal {
    let mut t = HeadlessTerminal::new(40, 8, 1024 * 1024).unwrap();
    for i in 0..prompts {
        t.write(b"\x1b]133;A\x07$ ");
        t.write(format!("echo {i}\r\n").as_bytes());
        t.write(b"\x1b]133;C\x07");
        t.write(format!("output {i} a\r\noutput {i} b\r\n").as_bytes());
        t.write(b"\x1b]133;D;0\x07");
    }
    t.write(b"\x1b]133;A\x07$ ");
    if trailing_blank {
        // A clear leaves the active screen blank below the prompt.
        t.write(b"\x1b[H\x1b[2J\x1b]133;A\x07$ ");
    }
    t
}

#[test]
fn prompt_rows_are_found_and_keep_their_place_in_a_vt_copy() {
    for trailing in [false, true] {
        let original = session(5, trailing);
        let (rows, total) = original.prompt_rows();
        let (_, screen_rows) = original.dimensions();
        assert!(!rows.is_empty(), "no prompts found (trailing {trailing})");
        assert!(rows.iter().all(|r| (*r as usize) < total));
        // The copy a page builds from the VT text.
        let mut copy = HeadlessTerminal::new(40, 8, 1024 * 1024).unwrap();
        copy.write(&original.format_vt().unwrap());
        let copy_text = copy.format_plain(false, false).unwrap();
        let original_text = original.format_plain(false, false).unwrap();
        let active_top = total - screen_rows as usize;
        let (_, copy_total) = copy.prompt_rows();
        let copy_top = copy_total - screen_rows as usize;
        let lines_o: Vec<&str> = original_text.split('\n').collect();
        let lines_c: Vec<&str> = copy_text.split('\n').collect();
        for r in &rows {
            let from_top = *r as i64 - active_top as i64;
            let in_copy = copy_top as i64 + from_top;
            assert!(in_copy >= 0, "prompt row {r} fell off the copy (trailing {trailing})");
            let o = lines_o.get(*r as usize).copied().unwrap_or("");
            let c = lines_c.get(in_copy as usize).copied().unwrap_or("");
            assert_eq!(o.trim_end(), c.trim_end(), "row {r} differs (trailing {trailing}): {total} vs {copy_total} rows");
            assert!(o.starts_with("$ "), "row {r} is not a prompt: {o:?}");
        }
    }
}
