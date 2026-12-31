//! Exercise prompt marks through both the viewport and the Windows PTY.
use super::*;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(180);
        }};
    }
    wait!(450);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 318., 348., false);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(240);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    if !view.update_in(cx, |v, _, _| v.window_active).unwrap() {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_ACTIVATE};
        assert_ne!(unsafe { PostMessageW(t.hwnd as _, WM_ACTIVATE, 1, 0) }, 0);
        wait!(180);
    }
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let (saved, prefs) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Off;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.blink_ms = 0;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.shortcuts = Default::default();
            let session = v.active_session_mut().unwrap();
            let saved = session.clone();
            session.tabs = vec![crate::model::TabModel::single(pane.id)];
            session.selected_tab = session.tabs[0].id;
            session.panes = HashMap::from([(pane.id, pane.clone())]);
            v.focus_handle.focus(w);
            cx.notify();
            (saved, prefs)
        })
        .unwrap();
    wait!(450);
    pane.fixture_confirm_size();
    let mut data = String::new();
    for index in 0..6 {
        data += &format!("\x1b]133;A\x07\x1b[32m$ command {index}\x1b[0m\r\n");
        for line in 0..80 {
            data += &format!("output {index}-{line:02}\r\n");
        }
    }
    for chunk in data.as_bytes().chunks(17) {
        pane.fixture_output(chunk);
    }
    shot!("prompt-live");
    let range = pane.history().range;
    assert!(range > 405);
    key!("ctrl-up");
    assert_eq!(pane.history().offset, range - 405);
    shot!("prompt-previous");
    key!("ctrl-up");
    assert_eq!(pane.history().offset, range - 324);
    shot!("prompt-older");
    key!("ctrl-down");
    assert_eq!(pane.history().offset, range - 405);
    shot!("prompt-next");
    pane.expect_input(&mut wire, &[]);
    key!("ctrl-home");
    assert_eq!(pane.history().offset, range);
    key!("ctrl-end");
    assert_eq!(pane.history().offset, 0);
    // Rebuild the same history as a server recovery snapshot. Only the
    // out-of-band prompt rows remain, including for the palette below.
    let snapshot = data.replace("\x1b]133;A\x07", "");
    let marks = (0..6).map(|index| index * 81 - range as i64).collect();
    pane.fixture_vt_snapshot(&mut wire, 1, snapshot.as_bytes(), Some(marks));
    assert_eq!(pane.history().range, range);
    key!("ctrl-up");
    assert_eq!(pane.history().offset, range - 405);
    key!("ctrl-end");
    pane.expect_input(&mut wire, &[]);
    macro_rules! query {
        ($text:literal,$previous:expr) => {{
            key!("ctrl-shift-p");
            view.update_in(cx, |v, w, cx| {
                v.replace_text_in_range(None, $text, w, cx);
                assert_eq!(
                    v.palette_rows($text, w, cx)[0].target,
                    palette_results::Target::Command(AppCommand::JumpPrompt($previous))
                );
            })
            .unwrap();
        }};
    }
    query!("Jump to Previous Prompt", true);
    shot!("prompt-command");
    key!("enter");
    assert_eq!(pane.history().offset, range - 405);
    key!("ctrl-up");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    query!("跳到下一个提示符", false);
    shot!("prompt-command-zh");
    key!("enter");
    assert_eq!(pane.history().offset, range - 405);
    shot!("prompt-next-zh");
    pane.expect_input(&mut wire, &[]);
    key!("ctrl-end");
    pane.fixture_output(b"\x1b[?1049h\x1b[2J\x1b[HAgent ready\x1b[3;1H\x1b]133;A\x07Task");
    key!("ctrl-up");
    assert_eq!(pane.history().offset, 0);
    // A producer stops halfway through a synchronized repaint. It must
    // become visible after VTE's deadline with no more PTY bytes or keys.
    pane.fixture_output(b"\x1b[?2026h\x1b[5;1HRecovered without another key");
    wait!(460);
    shot!("prompt-recovered");
    let rows = pane
        .snapshot_lines(FugueTheme::default_dark(), Default::default())
        .0;
    assert!(rows[4]
        .cells
        .iter()
        .map(|c| c.ch)
        .collect::<String>()
        .starts_with("Recovered without another key"));
    key!("down");
    pane.expect_input(&mut wire, &[b"\x1b[B"]);
    pane.fixture_output(b"\x1b[?1049l");
    key!("ctrl-up");
    assert_eq!(pane.history().offset, range - 405);
    // Server-side queries are answered at the source. No client may
    // report dimensions, colors, or a resize subscription a second time.
    let query = b"\x1b[16t\x1b[14t\x1b[18t\x1b]11;?\x07";
    pane.fixture_output(query);
    pane.expect_input(&mut wire, &[]);
    let grid = view
        .update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = false;
            v.prefs.terminal_colors.contrast = false;
            cx.notify();
            *v.pane_metrics[&pane.id].lock().unwrap()
        })
        .unwrap();
    let size = fugue_protocol::PtySizePayload {
        cols: grid.cols as u16,
        rows: grid.rows as u16,
        cell_width: (grid.cell_w * t.scale).round() as u32,
        cell_height: (grid.line_h * t.scale).round() as u32,
    };
    let replies = pane.record_queries(size);
    pane.fixture_output(b"\x1b[?25l\x1b[2J\x1b[HAgent ready\r\n\r\n\x1b[41m            \x1b[0m  \x1b[48;5;235m            \x1b[0m\r\n\r\nInput: ");
    shot!("prompt-theme");
    let set = b"\x1b]10;#fff4a5\x07\x1b]11;#172341\x1b\\\x1b]4;1;#e1446f;235;#1eafa4\x07";
    for part in set.chunks(3) {
        pane.fixture_output(part);
    }
    for part in query.chunks(2) {
        pane.fixture_output(part);
    }
    let (h, w) = (size.cell_height, size.cell_width);
    let expected = format!(
        "\x1b[6;{h};{w}t\x1b[4;{};{}t\x1b[8;{};{}t\x1b]11;rgb:1717/2323/4141\x07",
        h * u32::from(size.rows),
        w * u32::from(size.cols),
        size.rows,
        size.cols
    );
    assert_eq!(*replies.lock().unwrap(), expected.as_bytes());
    shot!("prompt-program");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("prompt-program-dark");
    pane.fixture_output(b"\x1b]104;1\x07");
    shot!("prompt-slot-reset");
    pane.fixture_output(b"\x1b]104\x07\x1b]110\x07\x1b]111\x07");
    shot!("prompt-theme-dark");
    replies.lock().unwrap().clear();
    pane.fixture_output(b"\x1b]11;?\x07");
    let dark = std::mem::take(&mut *replies.lock().unwrap());
    assert!(dark.starts_with(b"\x1b]11;rgb:") && dark != b"\x1b]11;rgb:1717/2323/4141\x07");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    shot!("prompt-theme-return");
    pane.fixture_output(b"\x1b]11;?\x07");
    let light = std::mem::take(&mut *replies.lock().unwrap());
    assert!(light.starts_with(b"\x1b]11;rgb:") && light != dark);
    key!("down");
    pane.expect_input(&mut wire, &[b"\x1b[B"]);
    assert!(replies.lock().unwrap().is_empty());
    eprintln!("Terminal queries: {w}x{h} cell, local response order, remote silence, palette reset and input passed");
    view.update_in(cx, |v, _, cx| {
        *v.active_session_mut().unwrap() = saved;
        v.prefs = prefs;
        cx.notify();
    })
    .unwrap();
    eprintln!("Prompt marks, previous/next, palette, alternate screen, raw arrows and no PTY leakage verified");
}
