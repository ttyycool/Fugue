//! Observe the actual Windows surface and a live blink clock independently.
use super::*;

// Driven by check_caption_drag.py --split. A real caption press uses
// Windows' modal move loop. Posted client messages cannot exercise that path.
pub(super) async fn caption_focus(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (left, mut first) = TerminalPane::fixture_focus();
    let (right, mut second) = TerminalPane::fixture_focus();
    let mut s = SessionModel::local_with_pane("Desktop".into(), left.clone()).unwrap();
    s.panes.insert(right.id, right.clone());
    let tab = s.active_tab_mut().unwrap();
    tab.layout = tab.layout.split_leaf(left.id, SplitAxis::Columns, right.id);
    tab.focus(left.id);
    let t = view
        .update_in(cx, |v, w, cx| {
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.motion = Motion::Off;
            v.active_session = s.id;
            v.sessions = vec![s];
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            LightTarget::new(w)
        })
        .unwrap();
    let ex = cx.background_executor().clone();
    let wait = |ms| ex.timer(Duration::from_millis(ms));
    wait(650).await;
    let path = |name: &str| FuguePreferences::config_path().with_file_name(name);
    for (step, expected) in [("drag", &left), ("click", &right)] {
        std::fs::write(path(step), "ready").unwrap();
        let done = path(&format!("{step}.done"));
        for _ in 0..200 {
            if done.exists() {
                break;
            }
            wait(50).await;
        }
        assert!(done.exists(), "desktop input timeout");
        wait(280).await;
        assert_eq!(
            view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id)
                .unwrap(),
            expected.id,
            "wrong focus after {step}"
        );
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx))
            .unwrap();
        wait(120).await;
        if step == "drag" {
            left.expect_input(&mut first, &[b"\x1b[B"]);
            right.expect_input(&mut second, &[]);
        } else {
            left.expect_input(&mut first, &[]);
            right.expect_input(&mut second, &[b"\x1b[B"]);
        }
    }
    // Cancel before crossing the drag threshold. Neither the stale up nor
    // Escape itself may change pane focus or reach the active terminal.
    let original = assert_normal(t);
    t.send(WM_LBUTTONDOWN, 490., 63., true);
    unsafe {
        use windows_sys::Win32::UI::{Input::KeyboardAndMouse::VK_ESCAPE, WindowsAndMessaging::WM_KEYDOWN};
        assert_ne!(PostMessageW(t.hwnd as _, WM_KEYDOWN, VK_ESCAPE as usize, 1), 0);
    }
    t.send(WM_LBUTTONUP, 510., 63., false);
    wait(120).await;
    assert_eq!(assert_normal(t), original);
    assert_eq!(view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id).unwrap(), right.id);
    right.expect_input(&mut second, &[]);
    // A second split can occupy exactly the same client coordinates before
    // the captured release arrives. Do not activate its left pane.
    let (new_left, _left_wire) = TerminalPane::fixture_focus();
    let (new_right, _right_wire) = TerminalPane::fixture_focus();
    let mut next = SessionModel::local_with_pane("Other".into(), new_left.clone()).unwrap();
    next.panes.insert(new_right.id, new_right.clone());
    let tab = next.active_tab_mut().unwrap();
    tab.layout = tab.layout.split_leaf(new_left.id, SplitAxis::Columns, new_right.id);
    tab.focus(new_right.id);
    t.send(WM_LBUTTONDOWN, 490., 63., true);
    wait(100).await;
    let first_session = view.update_in(cx, |v, _, cx| {
        let original = v.active_session;
        v.active_session = next.id;
        v.sessions.push(next);
        cx.notify();
        original
    }).unwrap();
    wait(240).await;
    t.send(WM_LBUTTONUP, 490., 63., false);
    wait(160).await;
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, new_right.id);
        v.active_session = first_session;
        cx.notify();
    }).unwrap();
    wait(240).await;
    // The same split returns to the exact same screen position while held.
    // A displaced release must not restore a drag from the previous layout.
    t.expect_hit(425., 63., true, cx).await;
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::{HTCAPTION, WM_NCLBUTTONDOWN};
        assert_ne!(PostMessageW(t.hwnd as _, WM_NCLBUTTONDOWN, HTCAPTION as _,
            screen_point(t, 425., 63.)), 0);
    }
    wait(100).await;
    cx.update(|_, _| {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetCapture;
        assert_eq!(unsafe { GetCapture() }, t.hwnd as _, "header missed native down");
    }).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.active_session = v.sessions.last().unwrap().id;
        cx.notify();
    }).unwrap();
    wait(180).await;
    view.update_in(cx, |v, _, cx| {
        v.active_session = first_session;
        v.sessions.pop();
        cx.notify();
    }).unwrap();
    wait(180).await;
    t.send(WM_LBUTTONUP, 455., 63., false);
    wait(160).await;
    assert_eq!(assert_normal(t), original);
    assert_eq!(view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id).unwrap(), right.id);
    // The fast client-press fallback must tolerate sub-threshold movement.
    t.send(WM_LBUTTONDOWN, 490., 63., true);
    t.send(WM_MOUSEMOVE, 492., 64., true);
    t.send(WM_LBUTTONUP, 492., 64., false);
    wait(350).await;
    assert_eq!(assert_normal(t), original);
    assert_eq!(
        view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id)
            .unwrap(),
        left.id
    );
    // The second down is still a pending click. A drag and return
    // cancels the double-click without changing the focused split.
    t.click(466., 63.);
    t.send(WM_LBUTTONDOWN, 466., 63., true);
    wait(95).await;
    assert_eq!(assert_normal(t), original);
    t.send(WM_MOUSEMOVE, 474., 63., true);
    t.send(WM_MOUSEMOVE, 466., 63., true);
    t.send(WM_LBUTTONUP, 466., 63., false);
    wait(180).await;
    assert_eq!(assert_normal(t), original);
    assert_eq!(view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id).unwrap(), left.id);
    // The handle stays out of the native caption even while zoom
    // temporarily disables moving the pane.
    t.expect_hit(54., 64., false, cx).await;
    for zoom in [true, false] {
        view.update_in(cx, |v, _, cx| {
            let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
            tab.zoomed_pane = zoom.then_some(left.id);
            cx.notify();
        }).unwrap();
        wait(250).await;
        t.expect_hit(54., 64., false, cx).await;
        if zoom {
            t.expect_hit(680., 64., true, cx).await;
        }
    }
    println!("Zoom preserved the title hit and blank header drag region");
    println!("Caption drag retained left PTY, native click routed Down to right PTY, client jitter click returned left");
}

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
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let session = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let t = view
        .update_in(cx, |v, w, cx| {
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.motion = Motion::Off;
            v.prefs.blink_ms = 500;
            v.prefs.force_cursor = false;
            v.prefs.cursor_shaders = false;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.smooth_terminal_resizing = false;
            v.active_session = session.id;
            v.sessions = vec![session];
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            LightTarget::new(w)
        })
        .unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 120., 520., false);
    wait!(500);
    pane.fixture_confirm_size();
    // A desktop running without a foreground input queue may leave the
    // test window inactive. Send the activation only to this fixture.
    if !view.update_in(cx, |v, _, _| v.window_active).unwrap() {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_ACTIVATE};
        assert_ne!(unsafe { PostMessageW(t.hwnd as _, WM_ACTIVATE, 1, 0) }, 0);
        wait!(180);
    }
    let glyphs_only = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("glyphs");
    if !glyphs_only {
        history_cursor(view, &pane, t, cx).await;
    }
    pane.expect_input(&mut wire, &[]);
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("cursor-history") {
        return;
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(220);
            cx.background_executor()
                .spawn(async move { capture(t.hwnd, $name) })
                .await;
        }};
    }
    macro_rules! clock {
        () => {
            view.update_in(cx, |v, _, _| (v.blink.armed(), v.blink.hidden()))
                .unwrap()
        };
    }
    // Match TerminalCustomGlyphs in the Mac renderer. The first two
    // rows cover every custom scalar, followed by adjacent fills, blank
    // decorations, concealed text, inverse video and a low-contrast join.
    let blocks: String = (0x2580..=0x259f).filter_map(char::from_u32).collect();
    let separators: String = (0xe0b0..=0xe0bf).chain([0xe0d2, 0xe0d4])
        .filter_map(char::from_u32).collect();
    pane.fixture_output(format!(
        "\x1b[?25l\x1b[0m\x1b[2J\x1b[H\x1b[38;2;255;255;255;48;2;0;0;0m\
         {blocks}\r\n{separators}\r\n████████████████\r\n\
         \x1b[4:3m        \x1b[24;9m        \x1b[29m\r\n\
         \x1b[8mhide界█\u{e0b0}\x1b[28m█\r\n\
         \x1b[7m▀▄▌▐\x1b[27m\r\n\
         \x1b[38;2;32;32;32m████████\x1b[0m"
    ).as_bytes());
    shot!("cursor-sprites");
    pane.select_cells((0, 4), (8, 4));
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    shot!("cursor-sprites-selected");
    assert_eq!(pane.selected_text().as_deref(), Some("hide界█\u{e0b0}█"));
    *pane.selection.lock().unwrap() = None;
    pane.fixture_output("\x1b[3;1H\x1b[38;2;255;255;255;48;2;0;0;0m▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄▄\x1b[0m".as_bytes());
    shot!("cursor-sprites-update");
    // Every icon on the first row has a blank cell. The second row
    // constrains the same glyphs to one cell each.
    let icons = "\u{f07b}\u{f126}\u{f120}\u{f17c}\u{f013}\u{f023}\u{f0004}\u{f0028}";
    let separated: String = icons.chars().flat_map(|ch| [ch, ' ']).collect();
    pane.fixture_output(format!(
        "\x1b[2J\x1b[H\x1b[38;2;255;255;255;48;2;0;0;0m\
         {separated}\r\n{icons}\r\n\u{f07b}\x1b[48;2;16;48;80m \x1b[48;2;0;0;0m\
         \u{f07b}█\r\n\u{e700} \x1b[0m"
    ).as_bytes());
    shot!("cursor-icons");
    pane.select_cells((0, 0), (0, 0));
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    shot!("cursor-icons-selected");
    assert_eq!(pane.selected_text().as_deref(), Some("\u{f07b}"));
    *pane.selection.lock().unwrap() = None;
    let saved = view.update_in(cx, |v, _, cx| {
        let prefs = v.prefs.clone();
        v.prefs.typography.fallbacks = vec!["Segoe MDL2 Assets".into()];
        v.prefs.dark_mode = true;
        v.prefs.font_size = 24.;
        cx.notify();
        prefs
    }).unwrap();
    wait!(300);
    shot!("cursor-icons-fallback");
    view.update_in(cx, |v, _, cx| {
        v.prefs = saved;
        cx.notify();
    }).unwrap();
    wait!(300);
    if glyphs_only {
        return;
    }
    // Use the same pixels and cell dimensions as the Mac inline-images scene.
    pane.fixture_output(b"\x1b[?25l\x1b[2J\x1b[H\x1b_Ga=T,f=24,s=2,v=2,c=8,r=4,i=1,q=2;/wAAAP8A");
    pane.fixture_output(b"AAD///8A\x1b\\\r\n\x1b_Ga=T,f=24,s=1,v=1,c=16,r=1,i=2,z=-1,C=1,q=2;AICA\x1b\\text over image");
    shot!("cursor-inline-images");
    // One pass, parked on the final magenta frame. No intervening PTY
    // output is available to drive the second frame's redraw.
    pane.fixture_output(b"\x1b_Ga=f,f=24,s=2,v=2,i=1,z=40,q=2;/wD//wD//wD//wD/\x1b\\\x1b_Ga=a,i=1,r=1,z=40,s=3,v=2,q=2\x1b\\");
    shot!("cursor-inline-animated");
    pane.fixture_output(b"\x1b_Ga=d,d=I,i=1,q=2\x1b\\");
    shot!("cursor-inline-delete");
    pane.fixture_image_snapshot(&mut wire, 12);
    shot!("cursor-inline-restored");
    pane.fixture_output(b"\x1b_Ga=d,d=I,i=8,q=2\x1b\\");
    pane.fixture_output(b"\x1b_Ga=d,d=I,i=2,q=2\x1b\\\x1b[2J\x1b[3J");
    pane.expect_input(&mut wire, &[]);
    pane.fixture_output(
        b"\x1b[2J\x1b[HAgent probe\r\n\r\nInput: \x1b[?25l\x1b[1 q\x1b]12;#00ff00\x07",
    );
    shot!("cursor-hidden");
    assert_eq!(clock!(), (false, false));
    pane.fixture_output(b"\x1b[2 q\x1b[?25h");
    shot!("cursor-green");
    assert_eq!(clock!(), (false, false));
    view.update_in(cx, |v, _, cx| {
        v.prefs.force_cursor = true;
        v.prefs.cursor_style = CursorStyle::Underline;
        cx.notify();
    })
    .unwrap();
    pane.fixture_output(b"\x1b[6 q");
    shot!("cursor-forced");
    view.update_in(cx, |v, _, cx| {
        v.prefs.force_cursor = false;
        cx.notify();
    })
    .unwrap();
    shot!("cursor-bar");
    pane.fixture_output(b"\x1b[2 q");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("cursor-dark");
    pane.fixture_output(b"\x1b]112\x1b\\");
    shot!("cursor-reset");
    pane.fixture_output(b"\x1b[?12h");
    shot!("cursor-blink-on");
    assert_eq!(clock!(), (true, false));
    for _ in 0..55 {
        if clock!().1 {
            break;
        }
        wait!(20);
    }
    assert_eq!(clock!(), (true, true));
    // Sample a PTY split in the dark phase without relying on scheduler
    // timing to deliver two separate paints between real display refreshes.
    view.update_in(cx, |v, _, cx| {
        pane.fixture_output(b"[?25l");
        let now = std::time::Instant::now();
        assert!(v.terminal_focus.sync_blink(&mut v.blink, v.prefs.blink_ms, now));
        assert!(v.blink.hidden());
        pane.fixture_output(b"[?25h");
        assert!(!v.terminal_focus.sync_blink(&mut v.blink, v.prefs.blink_ms, now));
        assert!(v.blink.hidden());
        cx.notify();
    })
    .unwrap();
    shot!("cursor-blink-off");
    assert_eq!(clock!(), (true, true));
    view.update_in(cx, |v, w, cx| {
        let key = |name: &str| gpui::KeyDownEvent {
            keystroke: gpui::Keystroke::parse(name).unwrap(),
            is_held: false,
        };
        v.handle_key_down(&key("ctrl-end"), w, cx);
        assert!(v.blink.hidden(), "scrolling to the live edge must preserve the dark phase");
        v.handle_key_down(&key("down"), w, cx);
        assert!(!v.blink.hidden(), "a terminal key must reveal the cursor immediately");
    })
    .unwrap();
    pane.expect_input(&mut wire, &[b"\x1b[B"]);
    pane.fixture_output(b"\x1b[?12l");
    shot!("cursor-steady");
    assert_eq!(clock!(), (false, false));
    pane.fixture_output(b"\x1b[?12h");
    wait!(120);
    assert_eq!(clock!(), (true, false));
    // WM_IME_COMPOSITION can interrupt a press with no intervening key-down.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    t.send(WM_LBUTTONDOWN, 69., 23., true);
    wait!(80);
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "pin", None, w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
    })
    .unwrap();
    t.send(WM_LBUTTONUP, 69., 23., false);
    wait!(140);
    assert!(!cx.update(|w, _| w.is_fullscreen()).unwrap());
    assert_eq!(clock!(), (false, false));
    view.update_in(cx, |v, w, cx| v.unmark_text(w, cx)).unwrap();
    wait!(140);
    assert_eq!(clock!(), (true, false));
    // Some IMEs cancel with an explicit empty replacement. No paint
    // occurs between these two messages, including in the dark phase.
    view.update_in(cx, |v, w, cx| {
        let now = std::time::Instant::now();
        assert!(v.blink.tick(now + Duration::from_millis(500)) && v.blink.hidden());
        v.replace_and_mark_text_in_range(None, "pin", None, w, cx);
        assert!(!v.blink.armed() && !v.blink.hidden());
        v.replace_text_in_range(Some(0..3), "", w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
    }).unwrap();
    shot!("cursor-ime-cancel");
    assert_eq!(clock!(), (true, false));
    pane.fixture_output(b"\x1b[?25l");
    wait!(130);
    assert_eq!(clock!(), (false, false));
    pane.expect_input(&mut wire, &[]);
    // A direct commit must reach the PTY once, even with the layout menu open.
    t.right_click(69., 23.);
    wait!(120);
    view.update_in(cx, |v, w, cx| {
        assert!(v.lights.tiles.showing());
        v.replace_text_in_range(None, "输入", w, cx);
        assert!(!v.lights.tiles.showing());
    }).unwrap();
    pane.expect_input(&mut wire, &["输入".as_bytes()]);
    t.send(WM_MOUSEMOVE, 120., 23., false);
    for period in [250u16, 500, 750] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.blink_ms = period;
            cx.notify();
        })
        .unwrap();
        pane.fixture_output(b"\x1b[?25h\x1b[?12h");
        wait!(100);
        assert_eq!(clock!(), (true, false));
        let mut previous = None;
        for hidden in [true, false, true, false] {
            let start = std::time::Instant::now();
            while clock!().1 != hidden {
                assert!(start.elapsed() < Duration::from_millis(period as u64 + 400));
                wait!(8);
            }
            let now = std::time::Instant::now();
            if let Some(prev) = previous {
                let elapsed = now.duration_since(prev).as_millis();
                println!("Blink {period} ms observed {elapsed} ms");
                assert!(elapsed.abs_diff(period as u128) < 90);
            }
            previous = Some(now);
        }
    }
    caption_drag(view, t, cx).await;
    dpi_roundtrip::verify(view, t, &pane, &mut wire, cx).await;
    split_effect(view, t, cx).await;
    tab_changes(view, t, cx).await;
    println!(
        "Cursor OSC 12 and 112, force and restore, blink phases, visibility and IME pause passed"
    );
}

// Check both client and non-client double clicks on fixed-size utilities.
// Send only to this test HWND, never move the desktop pointer.
pub(super) async fn fixed_caption(
    t: LightTarget,
    handle: gpui::AnyWindowHandle,
    x: f32,
    y: f32,
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::{Input::KeyboardAndMouse::GetCapture, WindowsAndMessaging::*};
    let before = assert_normal(t);
    for escape in [false, true] {
        t.send(WM_MOUSEMOVE, 20., 20., false);
        t.send(WM_LBUTTONDOWN, 20., 20., true);
        cx.background_executor().timer(Duration::from_millis(110)).await;
        assert_eq!(unsafe { GetCapture() }, t.hwnd as _);
        if escape {
            handle.update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
            }).unwrap();
        } else {
            t.send(WM_CANCELMODE, 20., 20., false);
        }
        t.send(WM_LBUTTONUP, 20., 20., false);
        cx.background_executor().timer(Duration::from_millis(160)).await;
        assert_ne!(unsafe { IsWindow(t.hwnd as _) }, 0, "canceled close removed the utility");
        assert_eq!(assert_normal(t), before);
    }
    // The preceding hit is a real control. GPUI's synthetic top resize
    // strip must not consume the very first press on a fixed window.
    fresh_client(t, x, 2.);
    move_caption(t, x, 2., cx).await;
    t.expect_hit(x, 2., true, cx).await;
    assert_eq!(assert_normal(t), before);
    t.click(x, y);
    t.click(x, y);
    cx.background_executor()
        .timer(Duration::from_millis(380))
        .await;
    assert_eq!(unsafe { IsZoomed(t.hwnd as _) }, 0);
    assert_eq!(assert_normal(t), before);
    unsafe {
        SendMessageW(
            t.hwnd as _,
            WM_NCLBUTTONDBLCLK,
            HTCAPTION as _,
            screen_point(t, x, y),
        );
    }
    cx.background_executor()
        .timer(Duration::from_millis(180))
        .await;
    assert_eq!(assert_normal(t), before);
    move_caption(t, x + 11., y, cx).await;
    assert_eq!(assert_normal(t), before);
    println!("Fixed utility kept its size on both double-click routes and remained draggable");
}

fn assert_normal(t: LightTarget) -> (i32, i32, i32, i32) {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    unsafe {
        let mut r: RECT = std::mem::zeroed();
        assert_eq!(IsZoomed(t.hwnd as _), 0);
        assert_eq!(IsIconic(t.hwnd as _), 0);
        assert_ne!(GetWindowRect(t.hwnd as _, &mut r), 0);
        (r.left, r.top, r.right, r.bottom)
    }
}

pub(super) fn screen_point(t: LightTarget, x: f32, y: f32) -> isize {
    let mut p = windows_sys::Win32::Foundation::POINT {
        x: (x * t.scale).round() as i32,
        y: (y * t.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(t.hwnd as _, &mut p), 0);
    }
    (p.y as u16 as isize) << 16 | p.x as u16 as isize
}

async fn quick_restore(t: LightTarget, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
    let hwnd = t.hwnd as _;
    let original = assert_normal(t);
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    // The pointer can enter on the first click and be stationary on
    // the second. GPUI and DefWindowProc each see only half the pair.
    t.click(710., 23.);
    unsafe {
        assert_ne!(PostMessageW(hwnd, WM_NCLBUTTONDOWN, HTCAPTION as _, screen_point(t, 710., 23.)), 0);
    }
    wait(550).await;
    assert_ne!(unsafe { IsZoomed(hwnd) }, 0, "mixed caption clicks must maximize once");
    unsafe { ShowWindowAsync(hwnd, SW_RESTORE); }
    wait(550).await;
    assert_eq!(assert_normal(t), original);
    t.click(743., 23.);
    t.click(743., 23.);
    wait(550).await;
    assert_ne!(
        unsafe { IsZoomed(hwnd) },
        0,
        "caption double-click must still maximize"
    );
    let dimensions = || unsafe {
        let mut r: RECT = std::mem::zeroed();
        assert_ne!(GetClientRect(hwnd, &mut r), 0);
        r.right
    };
    let wide = dimensions();
    let x = (wide as f32 * 0.57 / t.scale).round();
    let y = 23.;
    t.expect_hit(x, y, true, cx).await;
    // Queue the whole gesture, as if release overtook a busy UI thread.
    let mut destination = POINT {
        x: ((x + 24.) * t.scale).round() as i32,
        y: ((y + 49.) * t.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(hwnd, &mut destination), 0);
    }
    t.send(WM_LBUTTONDOWN, x, y, true);
    t.send(WM_MOUSEMOVE, x + 9., y + 11., true);
    t.send(WM_MOUSEMOVE, x + 17., y + 32., true);
    t.send(WM_LBUTTONUP, x + 24., y + 49., false);
    wait(600).await;
    let restored = assert_normal(t);
    let mut grab = POINT {
        x: ((x * t.scale).round() * dimensions() as f32 / wide as f32).round() as i32,
        y: (y * t.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(hwnd, &mut grab), 0);
    }
    assert!(
        (grab.x - destination.x).abs() <= 1 && (grab.y - destination.y).abs() <= 1,
        "grab point {},{} expected {},{}",
        grab.x,
        grab.y,
        destination.x,
        destination.y
    );
    assert_eq!(
        (restored.2 - restored.0, restored.3 - restored.1),
        (original.2 - original.0, original.3 - original.1)
    );
    unsafe {
        SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            original.0,
            original.1,
            0,
            0,
            SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
        );
    }
    wait(340).await;
    assert_eq!(assert_normal(t), original);
    println!(
        "Caption double-click maximized and rapid drag restored the original size and grab point"
    );
}

// Verify movement of the real HWND without moving the user's pointer.
async fn caption_drag(
    view: &gpui::WeakEntity<FugueWorkspace>,
    t: LightTarget,
    cx: &mut gpui::AsyncWindowContext,
) {
    t.expect_hit(23., 23., false, cx).await;
    t.expect_hit(270., 23., false, cx).await;
    t.expect_hit(680., 23., true, cx).await;
    t.with_option(|| fresh_client(t, 680., 23.));
    // Even at an identical client pixel, the first hit after reentry
    // cannot trust the drag region from before the pointer left.
    tile_roundtrip::leave_window(t);
    fresh_client(t, 680., 23.);
    t.expect_hit(680., 23., true, cx).await;
    let edge = unsafe {
        SendMessageW(
            t.hwnd as _,
            windows_sys::Win32::UI::WindowsAndMessaging::WM_NCHITTEST,
            0,
            screen_point(t, 680., 1.),
        )
    };
    assert_eq!(
        edge,
        windows_sys::Win32::UI::WindowsAndMessaging::HTTOP as isize
    );
    // Keep the pointer over an already-known caption across the overlay
    // change. The same gesture must dismiss the palette and move the HWND.
    view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::OpenCommandPalette, w, cx)).unwrap();
    cx.background_executor().timer(Duration::from_millis(180)).await;
    t.expect_hit(680., 23., false, cx).await;
    move_caption(t, 680., 23., cx).await;
    view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::None))).unwrap();
    t.expect_hit(680., 23., true, cx).await;
    println!("Caption hit test retained top resizing, dismissed the palette and excluded modified clicks");
    fresh_client(t, 270., 23.);
    fresh_client(t, 23., 23.);
    t.expect_hit(58., 63., false, cx).await;
    fresh_client(t, 680., 147.);
    move_caption(t, 680., 63., cx).await;
    t.expect_hit(680., 63., true, cx).await;
    fresh_client(t, 680., 147.);
    t.expect_hit(23., 23., false, cx).await;
    move_caption(t, 670., 23., cx).await;
    release_caption(t, 550., 23., true, cx).await;
    interrupted_caption(t, cx).await;
    // The auxiliary release used to give up GPUI capture before the
    // threshold was crossed. A quick second drag also isn't a double click.
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        WM_MBUTTONDOWN, WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP,
    };
    for (down, up, mask) in [(WM_MBUTTONDOWN, WM_MBUTTONUP, 16), (WM_RBUTTONDOWN, WM_RBUTTONUP, 2)] {
        let before = assert_normal(t);
        t.send(WM_LBUTTONDOWN, 550., 23., true);
        unsafe {
            assert_ne!(PostMessageW(t.hwnd as _, down, 1 | mask, t.position(550., 23.)), 0);
        }
        t.send(up, 550., 23., true);
        t.send(WM_LBUTTONUP, 524., 27., false);
        expect_displacement(t, before, (-26., 4.), cx).await;
    }
    quick_restore(t, cx).await;
}

// A reposition from outside the gesture invalidates the client-space
// press. A delayed button-up must not move the window a second time.
async fn interrupted_caption(t: LightTarget, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::{Input::KeyboardAndMouse::GetCapture, WindowsAndMessaging::*};
    let hwnd = t.hwnd as _;
    let before = assert_normal(t);
    t.send(WM_LBUTTONDOWN, 680., 23., true);
    cx.background_executor().timer(Duration::from_millis(120)).await;
    assert_eq!(unsafe { GetCapture() }, hwnd);
    unsafe {
        assert_ne!(SetWindowPos(
            hwnd, std::ptr::null_mut(),
            before.0 + (17. * t.scale).round() as i32,
            before.1 + (11. * t.scale).round() as i32,
            0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER,
        ), 0);
        assert_ne!(GetCapture(), hwnd);
    }
    t.send(WM_LBUTTONUP, 628., 57., false);
    expect_displacement(t, before, (17., 11.), cx).await;

    // Move the window during a green-light press. Even a queued up
    // at the exact same client coordinate must not enter fullscreen.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    t.send(WM_LBUTTONDOWN, 69., 23., true);
    cx.background_executor().timer(Duration::from_millis(90)).await;
    assert_eq!(unsafe { GetCapture() }, hwnd);
    unsafe {
        assert_ne!(SetWindowPos(
            hwnd, std::ptr::null_mut(),
            before.0 + (17. * t.scale).round() as i32,
            before.1 + (11. * t.scale).round() as i32, 0, 0,
            SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER,
        ), 0);
    }
    t.send(WM_LBUTTONUP, 69., 23., false);
    t.send(WM_MOUSEMOVE, 680., 23., false);
    expect_displacement(t, before, (17., 11.), cx).await;
    assert!(!cx.update(|w, _| w.is_fullscreen()).unwrap());

    // Escape cancels only the pending press. A delayed release cannot
    // turn it into a drag, and the next press must still work normally.
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE;
    t.send(WM_LBUTTONDOWN, 680., 23., true);
    unsafe {
        assert_ne!(PostMessageW(hwnd, WM_KEYDOWN, VK_ESCAPE as usize, 1), 0);
        assert_ne!(PostMessageW(hwnd, WM_KEYUP, VK_ESCAPE as usize, 0xc000_0001u32 as isize), 0);
    }
    t.send(WM_LBUTTONUP, 628., 57., false);
    expect_displacement(t, before, (0., 0.), cx).await;
    release_caption(t, 680., 23., true, cx).await;
}

// Ask Windows for the next hit before GPUI has received the next mouse move.
fn fresh_client(t: LightTarget, x: f32, y: f32) {
    use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
    let mut p = POINT {
        x: (x * t.scale).round() as i32,
        y: (y * t.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(t.hwnd as _, &mut p), 0);
        let screen = (p.y as u16 as isize) << 16 | p.x as u16 as isize;
        let hit = SendMessageW(t.hwnd as _, WM_NCHITTEST, 0, screen);
        assert_eq!(hit, HTCLIENT as isize, "stale caption at {x},{y}");
    }
}

pub(super) async fn move_caption(
    t: LightTarget,
    x: f32,
    y: f32,
    cx: &mut gpui::AsyncWindowContext,
) {
    let before = assert_normal(t);
    // No preceding WM_MOUSEMOVE at the down location. This is deliberately
    // a client press, exactly the stale native-hit-test path.
    t.send(WM_LBUTTONDOWN, x, y, true);
    // Several moves may be queued before the UI thread gets the down.
    // Only the release has the final position, in the original coordinates.
    t.send(WM_MOUSEMOVE, x + 8., y + 5., true);
    t.send(WM_MOUSEMOVE, x + 21., y + 3., true);
    t.send(WM_LBUTTONUP, x + 30., y, false);
    expect_displacement(t, before, (30., 0.), cx).await;
}

pub(super) async fn release_caption(
    t: LightTarget,
    x: f32,
    y: f32,
    draggable: bool,
    cx: &mut gpui::AsyncWindowContext,
) {
    let before = assert_normal(t);
    t.send(WM_LBUTTONDOWN, x, y, true);
    t.send(WM_MOUSEMOVE, x + 1., y, true);
    t.send(WM_LBUTTONUP, x - 32., y + 17., false);
    let delta = if draggable { (-32., 17.) } else { (0., 0.) };
    expect_displacement(t, before, delta, cx).await;
}

async fn expect_displacement(
    t: LightTarget,
    before: (i32, i32, i32, i32),
    expected: (f32, f32),
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::{Input::KeyboardAndMouse::GetCapture, WindowsAndMessaging::*};
    cx.background_executor().timer(Duration::from_millis(300)).await;
    let after = assert_normal(t);
    assert_ne!(unsafe { GetCapture() }, t.hwnd as _, "caption kept mouse capture");
    if before != after {
        unsafe {
            assert_ne!(SetWindowPos(
                t.hwnd as _, std::ptr::null_mut(), before.0, before.1, 0, 0,
                SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOZORDER,
            ), 0);
        }
    }
    let delta = (after.0 - before.0, after.1 - before.1);
    println!("Caption delta {delta:?}, expected {expected:?} at scale {}", t.scale);
    assert!((delta.0 as f32 - expected.0 * t.scale).abs() <= 1.);
    assert!((delta.1 as f32 - expected.1 * t.scale).abs() <= 1.);
    assert_eq!(assert_normal(t), before);
}

async fn tab_changes(
    view: &gpui::WeakEntity<FugueWorkspace>,
    t: LightTarget,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (extra, _wire) = TerminalPane::fixture_focus();
    let tab = crate::model::TabModel::single(extra.id);
    let id = tab.id;
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Natural;
        let s = v.active_session_mut().unwrap();
        s.panes.insert(extra.id, extra);
        s.tabs.push(tab);
        cx.notify();
    })
    .unwrap();
    let running = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.tab_strip.running()).unwrap()
    };
    cx.background_executor()
        .timer(Duration::from_millis(100))
        .await;
    if !crate::config::reduce_motion() {
        assert!(running(cx));
    }
    let middle = window_pixels(t.hwnd);
    cx.background_executor()
        .timer(Duration::from_millis(620))
        .await;
    assert!(!running(cx));
    let end = window_pixels(t.hwnd);
    let scale = t.scale;
    let strip = |im: &image::RgbaImage| {
        image::imageops::crop_imm(
            im,
            (435. * scale) as u32,
            0,
            (250. * scale) as u32,
            (40. * scale) as u32,
        )
        .to_image()
    };
    if !crate::config::reduce_motion() {
        assert!(strip(&middle) != strip(&end), "new tab must fade in");
    }
    t.click(520., 23.);
    cx.background_executor()
        .timer(Duration::from_millis(150))
        .await;
    let close_center = view.update_in(cx, |v, _, _| {
        let first = v.active_session().unwrap().tabs[0].id;
        v.close_controls.frame(first).unwrap().center()
    }).unwrap();
    if !crate::config::reduce_motion() {
        t.send(WM_MOUSEMOVE, close_center.x.into(), close_center.y.into(), false);
        cx.background_executor().timer(Duration::from_millis(150)).await;
        capture(t.hwnd, "strip-motion-before-close");
    }
    let (closing_id, last_icons) = view
        .update_in(cx, |v, _, cx| {
            let s = v.active_session_mut().unwrap();
            assert_eq!(s.selected_tab, id);
            let closing_id = s.tabs.remove(0).id;
            let last_icons = v.tab_strip.labels.get(&closing_id).map(|l| l.icons.clone());
            v.tab_strip.fixture_elapsed = Some(Duration::from_millis(55));
            cx.notify();
            (closing_id, last_icons)
        })
        .unwrap();
    cx.background_executor()
        .timer(Duration::from_millis(130))
        .await;
    if !crate::config::reduce_motion() {
        assert!(running(cx));
    }
    if !crate::config::reduce_motion() {
        let rect = view
            .update_in(cx, |v, _, _| {
                let (removed, slot, label) =
                    v.tab_strip.closing_label().expect("closing title and icons");
                assert_eq!(removed, closing_id);
                assert_eq!(label.close, Some(true), "hovered close glyph must survive removal");
                assert_eq!(label.hint, None);
                assert!(!label.icons.is_empty());
                assert_eq!(Some(&label.icons), last_icons.as_ref());
                assert!((0.01..0.99).contains(&slot.opacity));
                assert!(slot.width > 1. && slot.x.abs() < 0.001);
                v.close_anchors.frame(id).unwrap()
            })
            .unwrap();
        let right = f32::from(rect.right());
        assert!(right > 520., "closing tab must keep the strip open");
        t.expect_hit(right - 18., 23., false, cx).await;
        t.expect_hit(f32::from(rect.origin.x) - 24., 23., true, cx)
            .await;
        // The two tabs share one point. A retiring label keeps its X
        // on the moving trailing edge but cannot steal a titlebar hit.
        let x = f32::from(rect.left()) + 1. - 5.75 - 11.;
        let y = f32::from(close_center.y);
        t.expect_hit(x, y, true, cx).await;
        capture(t.hwnd, "strip-motion-close");
        std::fs::write(
            FuguePreferences::config_path().with_file_name("strip-close-points.txt"),
            format!("{} {} {} {}", f32::from(close_center.x), x, y, t.scale),
        ).unwrap();
        view.update_in(cx, |v, _, cx| {
            v.tab_strip.fixture_elapsed = None;
            cx.notify()
        })
        .unwrap();
    }
    cx.background_executor()
        .timer(Duration::from_millis(600))
        .await;
    assert!(!running(cx));
    t.expect_hit(520., 23., true, cx).await;
    for side in [TabStyle::Left, TabStyle::Right] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = side;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 320.;
            cx.notify();
        })
        .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(220))
            .await;
        let width = view
            .update_in(cx, |_, w, _| f32::from(w.viewport_size().width))
            .unwrap();
        let left = side == TabStyle::Left;
        let grab = if left { 160. } else { width - 150. };
        let toggle = if left { 107. } else { width - 25. };
        t.expect_hit(grab, 25., true, cx).await;
        fresh_client(t, toggle, 25.);
        fresh_client(t, 25., 25.);
        t.expect_hit(toggle, 25., false, cx).await;
        move_caption(t, grab, 25., cx).await;
        let (pane, _input) = TerminalPane::fixture_focus();
        view.update_in(cx, |v, _, cx| {
            v.sidebar_strips
                .get_mut(&v.active_session)
                .unwrap()
                .fixture_elapsed = Some(Duration::from_millis(55));
            let s = v.active_session_mut().unwrap();
            s.tabs.insert(0, crate::model::TabModel::single(pane.id));
            s.panes.insert(pane.id, pane);
            cx.notify();
        })
        .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(95))
            .await;
        if !crate::config::reduce_motion() {
            let rect = view
                .update_in(cx, |v, _, _| {
                    let incoming = v.active_session().unwrap().tabs[0].id;
                    let row = v.close_anchors.frame(incoming).unwrap();
                    let close = v.close_controls.frame(incoming).unwrap();
                    let current = v.close_anchors.frame(id).unwrap();
                    assert!(row.size.height < current.size.height);
                    assert!(close.size.height > px(0.) && close.bottom() <= row.bottom());
                    assert_eq!(v.tab_at_pointer(row.center()), Some(incoming));
                    // The inter-row gap has no middle-click target even
                    // when the mouse was pressed on the incoming row.
                    let gap = gpui::point(row.center().x, current.top() - px(1.));
                    assert_eq!(v.tab_at_pointer(gap), None);
                    assert_eq!(v.tab_at_pointer(current.center()), Some(id));
                    current
                })
                .unwrap();
            assert!(
                (79.0..103.0).contains(&f32::from(rect.origin.y)),
                "mid-frame row {rect:?}"
            );
            capture(
                t.hwnd,
                if left {
                    "strip-motion-left"
                } else {
                    "strip-motion-right"
                },
            );
            t.click(
                f32::from(rect.origin.x) + 75.,
                f32::from(rect.origin.y) + 8.,
            );
            cx.background_executor()
                .timer(Duration::from_millis(140))
                .await;
        }
        view.update_in(cx, |v, _, cx| {
            let strip = v.sidebar_strips.get_mut(&v.active_session).unwrap();
            strip.fixture_elapsed = Some(Duration::from_millis(55));
            let s = v.active_session_mut().unwrap();
            assert_eq!(
                s.selected_tab, id,
                "the new row must not intercept the old row"
            );
            s.tabs.remove(0);
            cx.notify();
        })
        .unwrap();
        cx.background_executor().timer(Duration::from_millis(120)).await;
        view.update_in(cx, |v, _, cx| {
            let strip = v.sidebar_strips.get_mut(&v.active_session).unwrap();
            if crate::config::reduce_motion() {
                assert!(strip.closing_label().is_none());
            } else {
                let (removed, pose, _) = strip.closing_label().expect("sidebar label during close");
                assert_ne!(removed, id);
                assert!(pose.width > 3. && (0.0..1.).contains(&pose.opacity));
            }
            strip.fixture_elapsed = None;
            cx.notify();
        }).unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(650))
            .await;
        view.update_in(cx, |v, _, _| {
            assert!(!v.sidebar_strips[&v.active_session].running())
        })
        .unwrap();
    }
    println!(
        "Native tab frame and click checks passed, reduced motion {}",
        crate::config::reduce_motion()
    );
}

// Both terminals request focus reports and put the cursor on the same
// cell. Neither the focus-in settling period nor the divider may hide the jump.
async fn split_effect(
    view: &gpui::WeakEntity<FugueWorkspace>,
    t: LightTarget,
    cx: &mut gpui::AsyncWindowContext,
) {
    use crate::cursor_effect::{Effect, PAINTED};
    use std::sync::atomic::Ordering::Relaxed;
    let (right, _wire) = TerminalPane::fixture_focus();
    let left = view
        .update_in(cx, |v, _, cx| {
            v.prefs.cursor_shaders = true;
            v.prefs.cursor_effect = Effect::Rainbow;
            v.prefs.motion = Motion::Natural;
            let left = v.focused_pane().unwrap();
            let s = v.active_session_mut().unwrap();
            s.panes.insert(right.id, right.clone());
            let tab = s.active_tab_mut().unwrap();
            tab.layout = tab.layout.split_leaf(left.id, SplitAxis::Columns, right.id);
            cx.notify();
            left
        })
        .unwrap();
    let wait = |ms| cx.background_executor().timer(Duration::from_millis(ms));
    wait(500).await;
    for pane in [&left, &right] {
        pane.fixture_confirm_size();
        pane.fixture_output(b"\x1b[?1004h\x1b[2J\x1b[H\x1b[?25h\x1b[2 q\x1b[16;25H");
    }
    wait(700).await;
    PAINTED.store(0, Relaxed);
    for (key, id, name) in [
        ("ctrl-alt-right", right.id, "cursor-split-right"),
        ("ctrl-alt-left", left.id, "cursor-split-left"),
    ] {
        let frames = PAINTED.load(Relaxed);
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(135))
            .await;
        cx.background_executor()
            .spawn(async move { capture(t.hwnd, name) })
            .await;
        assert_eq!(
            view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id)
                .unwrap(),
            id
        );
        cx.background_executor()
            .timer(Duration::from_millis(600))
            .await;
        let count = PAINTED.load(Relaxed) - frames;
        eprintln!("Split cursor {key} painted {count} frames");
        if !crate::config::reduce_motion() {
            assert!(count > 1);
        } else {
            assert_eq!(count, 0);
        }
    }
    cx.background_executor()
        .spawn(async move { capture(t.hwnd, "cursor-split-rest") })
        .await;
    view.update_in(cx, |v, _, cx| {
        v.prefs.motion = Motion::Off;
        cx.notify();
    })
    .unwrap();
    let end = PAINTED.load(Relaxed);
    for key in ["ctrl-alt-right", "ctrl-alt-left"] {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(220))
            .await;
    }
    assert_eq!(end, PAINTED.load(Relaxed));
    view.update_in(cx, |v, w, cx| {
        v.open_find(left.id, w);
        v.execute_command(AppCommand::FocusPane(Direction::Right), w, cx);
        assert_eq!(v.focused_pane().unwrap().id, right.id);
        left.fixture_confirm_size();
        left.fixture_peer_size(207, 78);
        assert!(!left.fixture_grid_claim_pending());
        v.execute_command(AppCommand::FocusPane(Direction::Left), w, cx);
        assert!(matches!(v.overlay, ActiveOverlay::Find { pane, .. } if pane == left.id));
        assert!(left.fixture_grid_claim_pending());
        assert!(!v.terminal_is_target(w));
        left.fixture_confirm_size();
        v.close_find(left.id);
        v.prefs.cursor_shaders = false;
        v.prefs.cursor_effect = Effect::default();
        let s = v.active_session_mut().unwrap();
        s.active_tab_mut().unwrap().layout = PaneLayout::Leaf(left.id);
        s.panes.remove(&right.id);
        cx.notify();
    })
    .unwrap();
    cx.background_executor()
        .timer(Duration::from_millis(350))
        .await;
}

async fn history_cursor(
    view: &gpui::WeakEntity<FugueWorkspace>,
    pane: &Arc<TerminalPane>,
    t: LightTarget,
    cx: &mut gpui::AsyncWindowContext,
) {
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    let inspect = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, w, _| {
            let grid = *v.pane_metrics[&pane.id].lock().unwrap();
            let rect = v.terminal_ime_layout(w).map(|layout| layout.first_rect(0..0));
            if let Some(r) = rect {
                let (col, row) = grid.cursor;
                assert_eq!(r.left(), px(grid.origin_x + col as f32 * grid.cell_w));
                assert_eq!(r.top(), px(grid.origin_y + (row as f32 - grid.fraction) * grid.line_h));
            }
            (grid.cursor, grid.fraction, rect.is_some(), v.blink.armed())
        }).unwrap()
    };
    macro_rules! shot {
        ($name:literal, $row:expr, $fraction:expr, $anchor:expr) => {{
            view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
            wait(240).await;
            assert_eq!(inspect(cx), ((7, $row), $fraction, $anchor, false), $name);
            executor.spawn(async move { capture(t.hwnd, concat!("cursor-history-", $name)) }).await;
        }};
    }
    view.update_in(cx, |v, _, cx| {
        v.prefs.smooth_scrolling = true;
        cx.notify();
    }).unwrap();
    pane.fixture_output(&b"retained line\r\n".repeat(150));
    pane.fixture_output(b"\x1b[2J\x1b[HAgent probe\r\n\r\nInput: \x1b[?25h\x1b[2 q\x1b]12;#00ff00\x07");
    let rows = pane.history().visible;
    assert!(pane.history().range >= rows);
    shot!("live", 2, 0., true);
    pane.scroll_to(2);
    shot!("block", 4, 0., true);
    pane.wheel(0.5, true, Default::default(), Default::default());
    pane.fixture_output(b"\x1b[6 q");
    shot!("bar", 5, 0.5, true);
    pane.fixture_output(b"\x1b[4 q");
    shot!("line", 5, 0.5, true);
    pane.fixture_output("\x1b[2 q界\x1b[3;9H".as_bytes());
    shot!("wide", 5, 0.5, true);
    pane.fixture_output(b"\x1b[?25l");
    shot!("hidden", 5, 0.5, true);
    pane.fixture_output(b"\x1b[?25h\x1b[1 q");
    wait(160).await;
    assert!(inspect(cx).3, "visible history row must blink");
    pane.scroll_to(rows - 3);
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    wait(160).await;
    assert_eq!(inspect(cx), ((7, rows - 1), 0., true, true));
    pane.scroll_to(rows - 2);
    shot!("outside", rows, 0., false);
    pane.scroll_to(1);
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    wait(160).await;
    assert_eq!(inspect(cx), ((7, 3), 0., true, true));
    pane.fixture_output(b"\x1b[2 q");
    shot!("returned", 3, 0., true);
    pane.scroll_to(0);
    // Exercise a real VT shape change in the same isolated cursor fixture.
    // Hold just the transition progress; the canvas and GPUI compositor
    // still use the current terminal metrics and display scaling.
    use crate::cursor_effect::Effect;
    pane.fixture_output(b"\x1b[3J\x1b[2J\x1b[4;6H\x1b[4 q");
    let saved = view.update_in(cx, |v, _, cx| {
        let saved = v.prefs.cursor_effect;
        v.prefs.motion = Motion::Natural;
        v.prefs.cursor_shaders = true;
        v.prefs.cursor_effect = Effect::Sweep;
        cx.notify();
        saved
    }).unwrap();
    wait(380).await;
    macro_rules! trail {
        ($name:literal,$effect:expr,$age:expr) => {{
            view.update_in(cx, |v, _, cx| {
                v.prefs.cursor_effect = $effect;
                v.cursor_overlay.hold_age(Some($age));
                cx.notify();
            }).unwrap();
            wait(170).await;
            assert_eq!(inspect(cx), ((47, 15), 0., true, false), $name);
            executor.spawn(async move { capture(t.hwnd, concat!("cursor-trail-", $name)) }).await;
        }};
    }
    pane.fixture_output(b"\x1b[16;48H\x1b[2 q");
    trail!("sweep", Effect::Sweep, 0.08);
    trail!("retreat", Effect::Sweep, 0.47);
    trail!("tapered", Effect::Tapered, 0.08);
    trail!("idle", Effect::Tapered, 1.);
    pane.fixture_output(b"\x1b[H");
    view.update_in(cx, |v, _, cx| {
        v.cursor_overlay.hold_age(None);
        v.prefs.cursor_shaders = false;
        v.prefs.cursor_effect = saved;
        v.prefs.motion = Motion::Off;
        v.prefs.smooth_scrolling = false;
        cx.notify();
    }).unwrap();
    println!("Cursor history: whole and half rows, wide IME anchor, hide, park and resume passed");
}
