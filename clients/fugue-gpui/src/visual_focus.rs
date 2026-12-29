//! Exercise real GPUI focus changes against a private, observable PTY stream.
use super::*;
use windows_sys::Win32::UI::{
    Input::KeyboardAndMouse::SetActiveWindow,
    WindowsAndMessaging::{IsIconic, ShowWindowAsync, SW_RESTORE},
};

async fn wait(cx: &mut gpui::AsyncWindowContext, ms: u64) {
    cx.background_executor()
        .timer(Duration::from_millis(ms))
        .await;
}
fn key(cx: &mut gpui::AsyncWindowContext, k: &str) {
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
        .unwrap();
}
async fn shot(cx: &mut gpui::AsyncWindowContext, hwnd: isize, name: &'static str) {
    wait(cx, 250).await;
    cx.background_executor()
        .spawn(async move { capture(hwnd, name) })
        .await;
}

// Send native messages only to the isolated test window. The repeated
// keydown has the previous-state bit set, as on a physical keyboard.
fn native_key(hwnd: isize, vk: u16, up: bool, held: bool) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{MapVirtualKeyW, MAPVK_VK_TO_VSC, VK_DOWN, VK_LEFT, VK_RIGHT},
        WindowsAndMessaging::{PostMessageW, WM_KEYDOWN, WM_KEYUP},
    };
    let scan = unsafe { MapVirtualKeyW(vk as u32, MAPVK_VK_TO_VSC) };
    let flags = 1 | (scan << 16) | (u32::from(matches!(vk, VK_DOWN | VK_LEFT | VK_RIGHT)) << 24)
        | (u32::from(held || up) << 30) | (u32::from(up) << 31);
    let message = if up { WM_KEYUP } else { WM_KEYDOWN };
    assert_ne!(unsafe { PostMessageW(hwnd as _, message, vk as usize, flags as isize) }, 0);
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    wait(cx, 500).await;
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let hwnd = target.hwnd;
    unsafe {
        SetActiveWindow(hwnd as _);
    }
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let (other, mut second) = TerminalPane::fixture_focus();
    pane.fixture_output(
        "\x1b[?1004h\x1b[6 q\x1b[2J\x1b[HAgent probe\x1b[3;1HInput: 界面\x1b[3;9H".as_bytes(),
    );
    other.fixture_output(b"\x1b[?1004h\x1b[2 q\x1b[2J\x1b[HSecond tab\x1b[3;1HInput: ABC\x1b[3;8H");
    let (old, prefs) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.trackpad_gestures = true;
            v.prefs.blink_ms = 0;
            v.prefs.force_cursor = false;
            v.prefs.cursor_shaders = false;
            v.prefs.behavior.copy_on_selection = false;
            let session = v.active_session_mut().unwrap();
            let old = session.clone();
            // No snapshot or zoom command from the private test panes belongs
            // to the session that will be restored at the end of this run.
            session.client = None;
            session.server_session_id = None;
            session.tabs = vec![
                crate::model::TabModel::single(pane.id),
                crate::model::TabModel::single(other.id),
            ];
            session.selected_tab = session.tabs[0].id;
            session.panes = HashMap::from([(pane.id, pane.clone()), (other.id, other.clone())]);
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs)
        })
        .unwrap();
    shot(cx, hwnd, "focus-bar").await;
    view.update_in(cx, |v, w, _| {
        assert!(w.is_window_active());
        assert!(v.terminal_focus.owns(&pane));
    })
    .unwrap();
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    other.expect_input(&mut second, &[]);

    // An explicit Next/Previous Tab still selects the sole tab. Its split
    // reappears without an artificial PTY focus-out/focus-in pair.
    let (sole, saved) = view.update_in(cx, |v, _, cx| {
        let s = v.active_session_mut().unwrap();
        let saved = s.tabs.pop().unwrap();
        let tab = &mut s.tabs[0];
        tab.layout = PaneLayout::Leaf(pane.id).split_leaf(pane.id, SplitAxis::Columns, other.id);
        tab.zoomed_pane = Some(pane.id);
        cx.notify();
        (tab.id, saved)
    }).unwrap();
    wait(cx, 450).await;
    shot(cx, hwnd, "focus-sole-zoom").await;
    for stroke in ["ctrl-tab", "ctrl-shift-tab"] {
        if stroke == "ctrl-shift-tab" {
            key(cx, "ctrl-shift-enter");
            wait(cx, 600).await;
            // A mobile peer resizes the unfocused split while it is hidden.
            other.fixture_peer_size(38, 12);
            wait(cx, 100).await;
            assert!(!other.fixture_grid_claim_pending());
        }
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.active_session().unwrap().active_tab().unwrap().zoomed_pane, Some(pane.id));
        }).unwrap();
        key(cx, stroke);
        view.update_in(cx, |v, _, _| {
            let s = v.active_session().unwrap();
            assert_eq!(s.selected_tab, sole);
            let t = s.active_tab().unwrap();
            assert_eq!(t.zoomed_pane, None);
            assert_eq!(t.focused_pane, pane.id);
            assert_eq!(t.layout.pane_ids(), [pane.id, other.id]);
            assert!(v.terminal_focus.owns(&pane));
        }).unwrap();
        if stroke == "ctrl-tab" {
            wait(cx, 450).await;
            shot(cx, hwnd, "focus-sole-split").await;
            other.fixture_confirm_size();
        } else {
            wait(cx, 600).await;
            assert!(other.fixture_grid_claim_pending(), "unzoom must reclaim the sibling grid");
            other.fixture_confirm_size();
            assert!(other.fixture_cols() > 38 && other.fixture_rows() > 12);
            // A TUI redraw beyond the peer's last column must now be visible.
            other.fixture_output(b"\x1b7\x1b[4;40H\x1b[48;2;24;151;119m          \x1b[0m\x1b8");
            shot(cx, hwnd, "focus-sole-reclaimed").await;
            other.fixture_output(b"\x1b[2J\x1b[HSecond tab\x1b[3;1HInput: ABC\x1b[3;8H");
        }
    }
    pane.expect_input(&mut wire, &[]);
    other.expect_input(&mut second, &[]);
    view.update_in(cx, |v, _, cx| {
        let s = v.active_session_mut().unwrap();
        s.tabs[0].layout = PaneLayout::Leaf(pane.id);
        s.tabs.push(saved);
        cx.notify();
    }).unwrap();
    wait(cx, 640).await;

    // No render between the tab change and the input event. The first
    // input frame must be preceded by focus-in on exactly that PTY.
    let down = gpui::KeyDownEvent {
        keystroke: gpui::Keystroke::parse("down").unwrap(),
        is_held: false,
    };
    view.update_in(cx, |v, w, cx| {
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs[1].id;
        v.handle_key_down(&down, w, cx);
        assert!(v.terminal_focus.owns(&other));
        v.replace_and_mark_text_in_range(None, "pin", Some(3..3), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs[0].id;
        // The old IME result cannot commit into either pane.
        v.replace_text_in_range(None, "旧", w, cx);
        v.replace_text_in_range(None, "新", w, cx);
        assert!(v.terminal_focus.owns(&pane));
        cx.notify();
    }).unwrap();
    wait(cx, 130).await;
    other.expect_input(&mut second, &[b"\x1b[I", b"\x1b[B", b"\x1b[O"]);
    pane.expect_input(&mut wire, &[b"\x1b[O", b"\x1b[I", "新".as_bytes()]);
    eprintln!("Same-frame pane switches delivered focus before keys and text, dropping stale composition");
    key(cx, "f10");
    wait(cx, 140).await;
    key(cx, "escape");
    wait(cx, 140).await;
    pane.expect_input(&mut wire, &[]);
    key(cx, "ctrl-f");
    shot(cx, hwnd, "focus-find").await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::Find { .. }));
        assert!(!v.terminal_focus.active());
    })
    .unwrap();
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    // Both PTY observers remain attached. Moving between two open queries
    // must never briefly focus a terminal or send the replacement text.
    let query = |cx: &mut gpui::AsyncWindowContext, owner, expected: &str, all: bool| {
        view.update_in(cx, |v, _, _| {
            let ActiveOverlay::Find { pane, query } = &v.overlay else {
                panic!("Missing Find editor for {expected}");
            };
            assert_eq!(*pane, owner);
            assert_eq!(v.focused_pane().unwrap().id, owner);
            assert_eq!(query, expected);
            assert_eq!(v.palette_query.selected(query),
                (if all {0} else {expected.len()})..expected.len());
        }).unwrap();
    };
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "界面", w, cx)).unwrap();
    key(cx, "ctrl-tab");
    wait(cx, 240).await;
    other.expect_input(&mut second, &[b"\x1b[I"]);
    key(cx, "ctrl-f");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "ABC", w, cx)).unwrap();
    wait(cx, 240).await;
    other.expect_input(&mut second, &[b"\x1b[O"]);
    // Dispatch the next input without waiting for paint.
    key(cx, "ctrl-1");
    query(cx, pane.id, "界面", true);
    key(cx, "x");
    query(cx, pane.id, "x", false);
    key(cx, "ctrl-z");
    query(cx, pane.id, "界面", true);
    shot(cx, hwnd, "focus-find-first").await;
    key(cx, "ctrl-9");
    query(cx, other.id, "ABC", true);
    shot(cx, hwnd, "focus-find-last").await;
    for panel in ["ctrl-shift-p", "ctrl-k"] {
        key(cx, panel);
        wait(cx, 190).await;
        view.update_in(cx, |v, _, _| assert!(matches!(
            v.overlay, ActiveOverlay::CommandPalette {..} | ActiveOverlay::SessionSwitcher {..}
        ))).unwrap();
        key(cx, "escape");
        query(cx, other.id, "ABC", true);
    }
    pane.expect_input(&mut wire, &[]);
    other.expect_input(&mut second, &[]);
    key(cx, "escape");
    wait(cx, 210).await;
    other.expect_input(&mut second, &[b"\x1b[I"]);
    key(cx, "ctrl-shift-tab");
    wait(cx, 230).await;
    query(cx, pane.id, "界面", true);
    other.expect_input(&mut second, &[b"\x1b[O"]);
    pane.expect_input(&mut wire, &[]);
    eprintln!("Find tab navigation, replacement, undo and panel dismissals kept both PTY streams free of query input");
    key(cx, "escape");
    pane.fixture_output(b"\x1b[4 q");
    shot(cx, hwnd, "focus-underline").await;
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    // A workspace shortcut still switches focus with a layout highlighted.
    target.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 750).await;
    let menu_open = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.lights.tiles.showing()).unwrap()
    };
    assert!(menu_open(cx));
    key(cx, "home");
    key(cx, "ctrl-tab");
    assert!(!menu_open(cx));
    target.send(WM_MOUSEMOVE, 365., 23., false);
    shot(cx, hwnd, "focus-block").await;
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    other.expect_input(&mut second, &[b"\x1b[I"]);
    target.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 100).await;
    key(cx, "ctrl-shift-tab");
    wait(cx, 630).await;
    assert!(!menu_open(cx), "stale green timer intercepted the next terminal key");
    target.send(WM_MOUSEMOVE, 365., 23., false);
    other.expect_input(&mut second, &[b"\x1b[O"]);
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    eprintln!("Tab shortcuts beat both an open layout menu and pending green hover");
    // Interrupt real mouse messages, keeping the observers on both PTY
    // streams alive until after delayed button-up and resumed text input.
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        WM_MBUTTONDOWN, WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP,
    };
    let grid = view.update_in(cx, |v, _, _| *v.pane_metrics[&pane.id].lock().unwrap()).unwrap();
    let x = |col: usize| grid.origin_x + (col as f32 + 0.5) * grid.cell_w;
    let y = grid.origin_y + 0.5 * grid.line_h;
    pane.fixture_output(b"\x1b[?1002h\x1b[?1006h");
    target.send(WM_LBUTTONDOWN, x(0), y, true);
    target.send(WM_MOUSEMOVE, x(4), y, true);
    wait(cx, 170).await;
    pane.expect_input(&mut wire, &[b"\x1b[<0;1;1M", b"\x1b[<32;5;1M"]);
    key(cx, "ctrl-f");
    shot(cx, hwnd, "focus-interrupt-find").await;
    pane.expect_input(&mut wire, &[b"\x1b[<0;5;1m", b"\x1b[O"]);
    key(cx, "escape");
    wait(cx, 150).await;
    target.send(WM_MOUSEMOVE, x(8), y, true);
    target.send(WM_LBUTTONUP, x(8), y, false);
    wait(cx, 120).await;
    key(cx, "a");
    wait(cx, 140).await;
    pane.expect_input(&mut wire, &[b"\x1b[I", b"a"]);
    pane.fixture_output(b"\x1b[?1002l\x1b[?1006l");

    let saved_copy = view.update_in(cx, |v, _, _| {
        v.prefs.behavior.copy_on_selection = true;
        v.prefs.pastes_on_middle_click = true;
        v.fixture_copy.replace("private clipboard".to_string())
    }).unwrap();
    target.send(WM_LBUTTONDOWN, x(0), y, true);
    target.send(WM_MOUSEMOVE, x(4), y, true);
    wait(cx, 160).await;
    assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
    key(cx, "ctrl-tab");
    wait(cx, 200).await;
    view.update_in(cx, |v, _, _| assert!(v.selection_drag.is_none())).unwrap();
    key(cx, "ctrl-shift-tab");
    wait(cx, 200).await;
    target.send(WM_MOUSEMOVE, x(10), y, true);
    target.send(WM_LBUTTONUP, x(10), y, false);
    shot(cx, hwnd, "focus-interrupt-selection").await;
    assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some("private clipboard"));
        assert!(!v.copy_shine.contains_key(&pane.id));
    }).unwrap();
    pane.expect_input(&mut wire, &[b"\x1b[O", b"\x1b[I"]);
    other.expect_input(&mut second, &[b"\x1b[I", b"\x1b[O"]);

    target.send(WM_MBUTTONDOWN, x(8), y, false);
    wait(cx, 150).await;
    key(cx, "ctrl-f");
    wait(cx, 180).await;
    key(cx, "escape");
    wait(cx, 180).await;
    target.send(WM_MBUTTONUP, x(8), y, false);
    wait(cx, 140).await;
    pane.expect_input(&mut wire, &[b"\x1b[O", b"\x1b[I"]);
    view.update_in(cx, |v, _, _| {
        v.fixture_copy = saved_copy;
        v.prefs.behavior.copy_on_selection = false;
    }).unwrap();

    pane.select_cells((0, 0), (4, 0));
    pane.fixture_output(b"\x1b[?1002h\x1b[?1006h");
    target.send(WM_RBUTTONDOWN, x(7), y, false);
    wait(cx, 160).await;
    pane.expect_input(&mut wire, &[b"\x1b[<2;8;1M"]);
    pane.fixture_output(b"\x1b[?12h");
    view.update_in(cx, |v, _, cx| {
        v.prefs.blink_ms = 1000;
        cx.notify();
    }).unwrap();
    let clock = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| (v.blink.armed(), v.blink.hidden())).unwrap()
    };
    wait(cx, 160).await;
    assert_eq!(clock(cx), (true, false));
    cx.update(|w, _| w.minimize_window()).unwrap();
    wait(cx, 450).await;
    assert_ne!(unsafe { IsIconic(hwnd as _) }, 0);
    assert_eq!(clock(cx), (false, false));
    pane.expect_input(&mut wire, &[b"\x1b[<2;8;1m", b"\x1b[O"]);
    // A frame-region update can send another size message during
    // minimization. The first restored frame must still draw the last row.
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::{SendMessageW, SIZE_MINIMIZED, WM_SIZE};
        SendMessageW(hwnd as _, WM_SIZE, SIZE_MINIMIZED as usize, 0);
    }
    // Emulate a TUI repainting the same row while GPUI is not drawing.
    // The final progress bar has a distinct colour so pixels verify freshness.
    for i in 1..=24 {
        let rgb = if i == 24 { "24;151;119" } else { "201;104;53" };
        pane.fixture_output(format!(
            "\x1b7\x1b[8;1H\x1b[2K\x1b[48;2;{rgb}m{}\x1b[0m  Agent {i}/24\x1b8",
            " ".repeat(i)
        ).as_bytes());
        wait(cx, 8).await;
    }
    view.update_in(cx, |v, w, cx| {
        v.handle_key_down(&down, w, cx);
        v.replace_text_in_range(None, "late", w, cx);
        v.replace_and_mark_text_in_range(None, "pin", Some(3..3), w, cx);
        assert!(v.ime_preedit.is_none());
        v.replace_text_in_range(None, "迟", w, cx);
        assert!(!v.terminal_focus.active());
    }).unwrap();
    native_key(hwnd, windows_sys::Win32::UI::Input::KeyboardAndMouse::VK_DOWN, false, false);
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CHAR};
        assert_ne!(PostMessageW(hwnd as _, WM_CHAR, 'x' as usize, 1), 0);
    }
    wait(cx, 150).await;
    pane.expect_input(&mut wire, &[]);
    assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
    assert_eq!(clock(cx), (false, false));
    unsafe {
        ShowWindowAsync(hwnd as _, SW_RESTORE);
    }
    wait(cx, 320).await;
    unsafe {
        SetActiveWindow(hwnd as _);
    }
    wait(cx, 140).await;
    assert_eq!(clock(cx), (true, false));
    shot(cx, hwnd, "focus-output-resumed").await;
    pane.expect_input(&mut wire, &[b"\x1b[I"]);

    // The tray and visibility shortcut use SW_HIDE, with no WM_SIZE on
    // return. Leave the PTY idle after the last hidden output. No key or
    // explicit activation should be needed to recover the first frame.
    cx.update(|w, cx| hotkey::set_visibility(w, cx, Some(false))).unwrap();
    wait(cx, 200).await;
    assert_eq!(unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsWindowVisible(hwnd as _) }, 0);
    assert_eq!(unsafe { IsIconic(hwnd as _) }, 0);
    assert_eq!(clock(cx), (false, false));
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    pane.fixture_output(b"\x1b7\x1b[8;1H\x1b[2K\x1b[48;2;28;105;192m            \x1b[0m  Agent idle\x1b8");
    wait(cx, 120).await;
    pane.expect_input(&mut wire, &[]);
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    shot(cx, hwnd, "focus-output-shown").await;
    assert_eq!(clock(cx), (true, false));
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
    // WM_CHAR can be the first event, with no preceding keydown.
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CHAR};
        assert_ne!(PostMessageW(hwnd as _, WM_CHAR, '界' as usize, 1), 0);
    }
    wait(cx, 140).await;
    pane.expect_input(&mut wire, &["界".as_bytes()]);
    other.expect_input(&mut second, &[]);
    pane.fixture_output(b"\x1b7\x1b[8;1H\x1b[2K\x1b8");
    pane.select_cells((0, 0), (4, 0));
    eprintln!("Minimized terminal rejected late keys and text, resumed after 24 redraws and accepted one native character");
    pane.fixture_output(b"\x1b[?12l");
    view.update_in(cx, |v, _, cx| {
        v.prefs.blink_ms = 0;
        cx.notify();
    }).unwrap();
    eprintln!("Minimize parked the blink timer and restore restarted the visible phase");
    target.send(WM_RBUTTONUP, x(10), y, false);
    let epoch = pane.input_epoch();
    let oversized = "x".repeat(4 * 1024 * 1024 + 1);
    assert!(!pane.paste(&oversized, true));
    shot(cx, hwnd, "focus-restored").await;
    pane.fixture_output(b"\x1b[?1002l\x1b[?1006l");
    eprintln!("Interrupted left drag, copy-on-selection, middle paste and right press before focus-out verified");
    pane.expect_input(&mut wire, &[]);
    assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, &oversized, w, cx);
    }).unwrap();
    drop(oversized);
    assert_eq!(pane.input_epoch(), epoch);
    assert!(pane.selected_text().is_none());
    pane.expect_input(&mut wire, &[]);
    shot(cx, hwnd, "focus-rejected-text").await;
    pane.fixture_output(b"\x1b[?1004l");
    {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{VK_A, VK_DOWN};
        pane.fixture_output(b"\x1b[>15u");
        native_key(hwnd, VK_A, false, false);
        native_key(hwnd, VK_A, false, true);
        native_key(hwnd, VK_A, true, false);
        native_key(hwnd, VK_A, true, false);
        native_key(hwnd, VK_DOWN, false, false);
        native_key(hwnd, VK_DOWN, true, false);
        wait(cx, 220).await;
        pane.expect_input(&mut wire, &[
            b"\x1b[97u", b"\x1b[97;1:2u", b"\x1b[97;1:3u",
            b"\x1b[1;1:1B", b"\x1b[1;1:3B",
        ]);
        // Release Shift before Down. The release must still pair with
        // the press, but its modifier field describes the current state.
        key(cx, "shift-down");
        native_key(hwnd, VK_DOWN, true, false);
        wait(cx, 120).await;
        pane.expect_input(&mut wire, &[b"\x1b[1;2:1B", b"\x1b[1;1:3B"]);
        eprintln!("Shift lifted before native Down release reported current modifiers");
        native_key(hwnd, VK_A, false, false);
        wait(cx, 100).await;
        view.update_in(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "zhong", Some(5..5), w, cx);
        }).unwrap();
        key(cx, "enter");
        view.update_in(cx, |v, w, cx| {
            v.replace_text_in_range(None, "中文", w, cx);
        }).unwrap();
        native_key(hwnd, VK_A, true, false);
        wait(cx, 140).await;
        pane.expect_input(&mut wire, &[b"\x1b[97u", "中文".as_bytes()]);
        pane.fixture_output(b"\x1b[=1u");
        key(cx, "shift-enter");
        key(cx, "enter");
        native_key(hwnd, VK_A, false, false);
        native_key(hwnd, VK_A, true, false);
        wait(cx, 180).await;
        pane.expect_input(&mut wire, &[b"\x1b[13;2u", b"\r", b"a"]);
        pane.fixture_output(b"\x1b[<u");
        key(cx, "enter");
        pane.expect_input(&mut wire, &[b"\r"]);
        eprintln!("Keyboard protocol on native HWND, repeat, release, IME, Shift+Enter and reset passed");
        // Release Alt before the physical Left key repeats. The TUI
        // must still see word movement, including the release during F10.
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::{VK_LEFT, VK_RIGHT},
            WindowsAndMessaging::WM_SYSKEYDOWN,
        };
        pane.fixture_output(b"\x1b[>3u");
        target.with_option(|| unsafe {
            SendMessageW(hwnd as _, WM_SYSKEYDOWN, VK_LEFT as _, 0x214b0001);
        });
        native_key(hwnd, VK_LEFT, false, true);
        wait(cx, 180).await;
        pane.expect_input(&mut wire, &[b"\x1b[98;3u", b"\x1b[98;3:2u"]);
        pane.select_cells((0, 0), (4, 0));
        key(cx, "f10");
        wait(cx, 160).await;
        native_key(hwnd, VK_LEFT, true, false);
        shot(cx, hwnd, "focus-key-menu").await;
        view.update_in(cx, |v, _, _| {
            assert!(matches!(v.overlay, ActiveOverlay::AppMenu(..)));
            assert!(v.terminal_focus.owns(&pane));
        }).unwrap();
        pane.expect_input(&mut wire, &[b"\x1b[98;3:3u"]);
        key(cx, "escape");
        native_key(hwnd, VK_LEFT, true, false);
        shot(cx, hwnd, "focus-key-restored").await;
        assert_eq!(pane.selected_text().as_deref(), Some("Agent"));
        pane.expect_input(&mut wire, &[]);

        // Focus changes discard the old mapping, including when the
        // original tab is selected again before the delayed release.
        key(cx, "ctrl-right");
        key(cx, "ctrl-tab");
        wait(cx, 180).await;
        native_key(hwnd, VK_RIGHT, true, false);
        wait(cx, 130).await;
        key(cx, "ctrl-shift-tab");
        wait(cx, 180).await;
        native_key(hwnd, VK_RIGHT, true, false);
        wait(cx, 120).await;
        pane.expect_input(&mut wire, &[b"\x1b[101;5u"]);
        other.expect_input(&mut second, &[b"\x1b[I", b"\x1b[O"]);

        key(cx, "ctrl-left");
        view.update_in(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "pin", Some(3..3), w, cx);
        }).unwrap();
        native_key(hwnd, VK_LEFT, true, false);
        wait(cx, 120).await;
        view.update_in(cx, |v, w, cx| {
            assert!(v.ime_preedit.is_some());
            v.replace_text_in_range(None, "拼", w, cx);
        }).unwrap();
        native_key(hwnd, VK_LEFT, true, false);
        wait(cx, 120).await;
        pane.expect_input(&mut wire, &[b"\x1b[97;5u", "拼".as_bytes()]);
        pane.fixture_output(b"\x1b[<u");
        key(cx, "ctrl-left");
        native_key(hwnd, VK_LEFT, false, true);
        native_key(hwnd, VK_LEFT, true, false);
        native_key(hwnd, VK_LEFT, false, false);
        native_key(hwnd, VK_LEFT, true, false);
        wait(cx, 180).await;
        pane.expect_input(&mut wire, &[b"\x01", b"\x01", b"\x1b[D"]);
        eprintln!("Mapped editing repeats after modifier lift, F10 release, tab change, IME and legacy shell verified");

    }
    pane.fixture_confirm_size();
    assert!(!pane.fixture_grid_claim_pending());
    let metrics = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| *v.pane_metrics[&pane.id].lock().unwrap())
            .unwrap()
    };
    wait(cx, 180).await;
    let desktop = metrics(cx);
    let tall = desktop.rows + 12;
    // A reset from the context menu retains terminal focus. Sample the
    // dark phase in one UI turn so the result is independent of frame jitter.
    view.update_in(cx, |v, _, _| {
        let start = std::time::Instant::now();
        v.blink.sync(750, true, start);
        v.blink.restart(start);
        assert!(v.blink.tick(start + Duration::from_millis(750)));
        assert!(v.blink.hidden());
        v.reset_terminal_pane(other.id);
        assert!(v.blink.hidden(), "a background reset must not change the active cursor");
        let before = std::time::Instant::now();
        v.reset_terminal_pane(pane.id);
        let after = std::time::Instant::now();
        assert!(v.blink.armed() && !v.blink.hidden());
        assert!(!v.blink.tick(before + Duration::from_millis(749)));
        assert!(v.blink.tick(after + Duration::from_millis(750)));
    }).unwrap();
    // A peer pins the viewport to the bottom right before a TUI redraw.
    // Neither a hidden row nor a clipped column should arm the clock or IME.
    view.update_in(cx, |v, _, cx| {
        v.prefs.blink_ms = 500;
        cx.notify();
    }).unwrap();
    pane.fixture_peer_size((desktop.cols + 8) as u16, tall as u16);
    for (row, col, visible) in [
        (12, 1, false),
        (13, 1, true),
        (13, desktop.cols + 1, false),
        (13, desktop.cols, true),
    ] {
        pane.fixture_output(format!("\x1b[?25h\x1b[5 q\x1b[{row};{col}H").as_bytes());
        wait(cx, 165).await;
        view.update_in(cx, |v, w, _| {
            assert_eq!(v.blink.armed(), visible, "blink at {col},{row}");
            assert_eq!(v.terminal_ime_layout(w).is_some(), visible, "IME at {col},{row}");
        }).unwrap();
    }
    view.update_in(cx, |v, _, cx| {
        v.prefs.blink_ms = 0;
        cx.notify();
    }).unwrap();
    pane.fixture_output(b"\x1b[6 q");
    pane.fixture_peer_size(desktop.cols as u16, tall as u16);
    pane.fixture_output(b"\x1b[?1002h\x1b[?1006h\x1b[2J\x1b[13;1HTop visible row\x1b[999;1HAgent mouse target\x1b[H");
    shot(cx, hwnd, "focus-pointer-pinned").await;
    let m = metrics(cx);
    assert_eq!(m.first_row, 12);
    let x = m.origin_x + 4.5 * m.cell_w;
    let y = m.origin_y + (m.rows as f32 - 0.5) * m.line_h;
    assert_eq!(m.hit(x, y), Some((4, tall - 1)));
    target.send(WM_LBUTTONDOWN, x, y, true);
    target.send(
        WM_MOUSEMOVE,
        x + 2. * m.cell_w,
        m.origin_y + 1.5 * m.line_h,
        true,
    );
    target.send(
        WM_LBUTTONUP,
        x + 2. * m.cell_w,
        m.origin_y + 1.5 * m.line_h,
        false,
    );
    wait(cx, 220).await;
    let down = format!("\x1b[<0;5;{}M", desktop.rows);
    pane.expect_input(
        &mut wire,
        &[down.as_bytes(), b"\x1b[<32;7;2M", b"\x1b[<0;7;2m"],
    );
    pane.fixture_confirm_size();
    pane.fixture_peer_size(desktop.cols as u16, tall as u16);
    wait(cx, 200).await;
    assert_eq!(metrics(cx).first_row, 12);
    strip_scroll::wheel(target, x, y, 120);
    wait(cx, 200).await;
    let wheel = pane.take_inputs(&mut wire);
    let expected = format!("\x1b[<64;5;{}M", desktop.rows);
    assert!(
        !wheel.is_empty()
            && wheel.iter().all(|event| {
                !event.is_empty()
                    && event
                        .chunks(expected.len())
                        .all(|bytes| bytes == expected.as_bytes())
            }),
        "unexpected wheel events {wheel:?}"
    );
    pane.fixture_confirm_size();

    // An ordinary Ctrl+wheel must reach the PTY with the modifier bit,
    // even when trackpad zoom is enabled. Restore this thread's keyboard
    // state before yielding to the event pump.
    {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::{GetKeyboardState, SetKeyboardState, VK_CONTROL, VK_LCONTROL},
            WindowsAndMessaging::WM_MOUSEWHEEL,
        };
        let mut saved = [0u8; 256];
        let pos = cursor_roundtrip::screen_point(target, x, y);
        unsafe {
            assert_ne!(GetKeyboardState(saved.as_mut_ptr()), 0);
            let mut ctrl = saved;
            ctrl[VK_CONTROL as usize] = 0x80;
            ctrl[VK_LCONTROL as usize] = 0x80;
            assert_ne!(SetKeyboardState(ctrl.as_ptr()), 0);
            SendMessageW(hwnd as _, WM_MOUSEWHEEL, (120 << 16) | 8, pos);
            assert_ne!(SetKeyboardState(saved.as_ptr()), 0);
        }
        wait(cx, 160).await;
        let modified = pane.take_inputs(&mut wire);
        let expected = format!("\x1b[<80;5;{}M", desktop.rows);
        assert!(!modified.is_empty() && modified.iter().all(|frame| {
            !frame.is_empty() && frame.chunks(expected.len()).all(|part| part == expected.as_bytes())
        }), "unexpected Ctrl+wheel input {modified:?}");
    }

    // A local selection must use the actual displayed row, even while the
    // next grid acknowledgement is still outstanding.
    pane.fixture_peer_size(desktop.cols as u16, tall as u16);
    pane.fixture_output(b"\x1b[?1002l\x1b[?1006l\x1b[2J\x1b[13;1HTop visible row\x1b[999;1HAgent mouse target\x1b[H");
    wait(cx, 200).await;
    assert_eq!(metrics(cx).first_row, 12);
    let left = m.origin_x + 0.5 * m.cell_w;
    let right = m.origin_x + 10.5 * m.cell_w;
    target.send(WM_LBUTTONDOWN, left, y, true);
    target.send(WM_MOUSEMOVE, right, y, true);
    target.send(WM_LBUTTONUP, right, y, false);
    shot(cx, hwnd, "focus-pointer-selected").await;
    assert_eq!(pane.selected_text().as_deref(), Some("Agent mouse"));
    pane.expect_input(&mut wire, &[]);
    eprintln!("Pointer mapped {tall} to {} on press and wheel, drag and release at 2, selected Agent mouse on {tall}", desktop.rows);
    pane.fixture_confirm_size();

    // Keep the same first document row through the handoff. Only the
    // fractional displacement should go away when the program takes over.
    *pane.selection.lock().unwrap() = None;
    view.update_in(cx, |v, _, cx| {
        v.prefs.smooth_scrolling = true;
        cx.notify();
    }).unwrap();
    pane.fixture_output(b"\x1b[2J\x1b[3J\x1b[H");
    for i in 1..=96 {
        let color = if i % 4 == 0 { 34 } else { 32 };
        pane.fixture_output(format!("\x1b[{color}m  PASS\x1b[0m    terminal stream   batch {i:03}\r\n").as_bytes());
    }
    pane.fixture_output(b"Waiting for input");
    wait(cx, 220).await;
    strip_scroll::wheel(target, x + 150., y - 170., 20);
    shot(cx, hwnd, "focus-wheel-smooth").await;
    let before = pane.history();
    assert!(before.fraction > 0. && before.fraction < 1., "{before:?}");
    assert_eq!(before.fraction, metrics(cx).fraction);
    // A physical wheel notch ends fractional history scrolling. A later
    // precision gesture starts from the aligned grid, with no prior residue.
    strip_scroll::wheel(target, x + 150., y - 170., 120);
    shot(cx, hwnd, "focus-wheel-notch").await;
    let aligned = pane.history();
    assert!(aligned.offset > before.offset);
    assert_eq!(aligned.fraction, 0.);
    assert_eq!(metrics(cx).fraction, 0.);
    strip_scroll::wheel(target, x + 150., y - 170., 20);
    shot(cx, hwnd, "focus-wheel-resumed").await;
    let resumed = pane.history();
    assert!(resumed.offset > aligned.offset && resumed.fraction > 0.);
    assert_eq!(resumed.fraction, metrics(cx).fraction);
    // Recreate the partially visible prompt before DEC takeover. The two
    // reference frames must represent the same rows at different fractions.
    key(cx, "ctrl-down");
    assert_eq!(pane.history().offset, 0);
    strip_scroll::wheel(target, x + 150., y - 170., 20);
    wait(cx, 200).await;
    assert_eq!(pane.history().offset, before.offset);
    assert_eq!(pane.history().fraction, before.fraction);
    eprintln!("Precision wheel to detent to precision retained the VT row and aligned hit testing");
    pane.fixture_output(b"\x1b[?1000h");
    shot(cx, hwnd, "focus-wheel-aligned").await;
    assert_eq!(pane.history().offset, before.offset);
    assert_eq!(metrics(cx).fraction, 0.);
    pane.expect_input(&mut wire, &[]);
    pane.fixture_output(b"\x1b[?1000l");
    key(cx, "ctrl-down");
    assert_eq!(pane.history().offset, 0);
    // A stationary pointer outside the grid must stop scrolling immediately
    // when Find becomes the input target, without clearing the retained text.
    let m = metrics(cx);
    let start_x = m.origin_x + 7.5 * m.cell_w;
    let outside = m.origin_y - 4.;
    target.send(WM_LBUTTONDOWN, start_x, m.origin_y + 6.5 * m.line_h, true);
    target.send(WM_MOUSEMOVE, start_x, outside, true);
    wait(cx, 160).await;
    assert!(pane.history().offset > 0);
    key(cx, "ctrl-f");
    wait(cx, 160).await;
    let stopped = pane.history().offset;
    let selected = pane.selected_text().unwrap();
    view.update_in(cx, |v, _, _| assert!(v.selection_drag.is_none())).unwrap();
    shot(cx, hwnd, "focus-interrupt-scroll").await;
    assert_eq!(pane.history().offset, stopped);
    key(cx, "escape");
    wait(cx, 140).await;
    target.send(WM_MOUSEMOVE, start_x, outside, true);
    target.send(WM_LBUTTONUP, start_x, outside, false);
    wait(cx, 160).await;
    assert_eq!(pane.selected_text().as_deref(), Some(selected.as_str()));
    assert_eq!(pane.history().offset, stopped);
    key(cx, "ctrl-down");
    *pane.selection.lock().unwrap() = None;
    pane.expect_input(&mut wire, &[]);
    eprintln!("Selection autoscroll stopped at {stopped} and ignored delayed drag and release");
    pane.fixture_output(b"\x1b[?1049h\x1b[?1007h\x1b[?1h\x1b[>3u");
    wait(cx, 160).await;
    for (delta, expected) in [(120, b"\x1b[1;1:1A".as_slice()), (-120, b"\x1b[1;1:1B")] {
        strip_scroll::wheel(target, x + 150., y - 170., delta);
        wait(cx, 160).await;
        let received = pane.take_inputs(&mut wire).concat();
        assert!(!received.is_empty() && received.chunks(expected.len()).all(|b| b == expected),
            "wheel {delta} produced {received:?}");
    }
    pane.fixture_output(b"\x1b[<u");
    strip_scroll::wheel(target, x + 150., y - 170., -120);
    wait(cx, 160).await;
    let received = pane.take_inputs(&mut wire).concat();
    assert!(!received.is_empty() && received.chunks(3).all(|b| b == b"\x1bOB"));
    pane.fixture_output(b"\x1b[?1l\x1b[?1049l");
    eprintln!("Wheel handoff passed at offset {} from fraction {} to 0, CSI-u Up and Down, SS3 Down", before.offset, before.fraction);
    // Resize from the source while dragging in an independent, live mirror.
    // The displayed highlight, drag origin and clipboard must stay in sync.
    let (source, mut incoming) = TerminalPane::fixture_focus();
    source.fixture_peer_size(100, desktop.rows as u16);
    source.fixture_output(b"\x1b[2J\x1b[7;1HSource row with enough content to wrap in a narrow grid");
    let phrase = "copied across the terminal width change";
    source.fixture_output(format!("\x1b[12;1H[agent] {phrase}\x1b[16;1HWaiting for input").as_bytes());
    let mirror = source.mirror();
    source.select_cells((0, 6), (5, 6));
    let private = view.update_in(cx, |v, _, cx| {
        let s = v.active_session_mut().unwrap();
        s.tabs = vec![crate::model::TabModel::single(mirror.id)];
        s.selected_tab = s.tabs[0].id;
        s.panes = HashMap::from([(mirror.id, mirror.clone())]);
        v.prefs.behavior.copy_on_selection = false;
        cx.notify();
        v.fixture_copy.take()
    }).unwrap();
    wait(cx, 270).await;
    let grid = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| *v.pane_metrics[&mirror.id].lock().unwrap()).unwrap()
    };
    let hit = |m: TerminalCanvasMetrics, col: usize, row: usize| (
        m.origin_x + (col as f32 + 0.5) * m.cell_w,
        m.origin_y + (row as f32 + 0.5) * m.line_h,
    );
    let start = hit(grid(cx), 8, 11);
    let end = hit(grid(cx), 7 + phrase.len(), 11);
    target.send(WM_LBUTTONDOWN, start.0, start.1, true);
    target.send(WM_MOUSEMOVE, end.0, end.1, true);
    shot(cx, hwnd, "focus-reflow-wide").await;
    assert_eq!(mirror.selected_text().as_deref(), Some(phrase));
    source.fixture_peer_size(30, desktop.rows as u16);
    shot(cx, hwnd, "focus-reflow-narrow").await;
    let check = |wrapped| {
        assert_eq!(source.selected_text().as_deref(), Some("Source"));
        assert_eq!(mirror.selected_text().as_deref(), Some(phrase));
        assert_eq!((source.history().offset, mirror.history().offset), (0, 0));
        let (rows, ..) = mirror.snapshot_lines(crate::theme::FugueTheme::default_light(), Default::default());
        let mut chars = String::new();
        let mut lines = 0;
        let mut last = (0, 0);
        for (y, row) in rows.iter().enumerate() {
            if row.cells.iter().any(|c| c.selected) {
                lines += 1;
            }
            for (x, cell) in row.cells.iter().enumerate().filter(|(_, c)| c.selected) {
                chars.push(cell.ch);
                last = (x, y);
            }
        }
        assert_eq!(chars, phrase);
        assert_eq!(lines, if wrapped { 2 } else { 1 });
        last
    };
    let (col, row) = check(true);
    let (x, y) = hit(grid(cx), col, row);
    target.send(WM_LBUTTONUP, x, y, false);
    wait(cx, 160).await;
    check(true);
    key(cx, "ctrl-shift-c");
    wait(cx, 95).await;
    cx.background_executor().spawn(async move { capture(hwnd, "focus-reflow-copy") }).await;
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some(phrase));
        v.fixture_copy = private;
    }).unwrap();
    wait(cx, 400).await;
    source.fixture_peer_size(100, desktop.rows as u16);
    shot(cx, hwnd, "focus-reflow-restored").await;
    check(false);
    source.fixture_output(b"\x1b[?1049h\x1b[2J\x1b[HInteractive agent");
    shot(cx, hwnd, "focus-reflow-alternate").await;
    assert!(mirror.selected_text().is_none() && source.selected_text().is_none());
    source.expect_input(&mut incoming, &[]);
    eprintln!("Live mirror kept independent highlights, wrapped drag and copy, then cleared on alternate screen");

    view.update_in(cx, |v, _, cx| {
        *v.active_session_mut().unwrap() = old;
        v.prefs = prefs;
        cx.notify();
    })
    .unwrap();
    wait(cx, 260).await;
    pane.expect_input(&mut wire, &[]);
    eprintln!("PTY focus reports, menu tracking, Find, tabs, wide cursors, minimize, restore and selection passed");
}
