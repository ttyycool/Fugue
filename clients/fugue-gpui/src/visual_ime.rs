//! Native window, GPUI text input and a recording PTY peer.
use super::*;
use windows_sys::Win32::UI::{
    Input::Ime::*,
    WindowsAndMessaging::{WM_IME_ENDCOMPOSITION, WM_IME_STARTCOMPOSITION},
};

pub(super) fn check_field<T: gpui::EntityInputHandler>(
    v: &mut T,
    w: &mut Window,
    cx: &mut Context<T>,
) {
    let selection = v.selected_text_range(false, w, cx).unwrap().range;
    let rect = v
        .bounds_for_range(selection, Default::default(), w, cx)
        .unwrap();
    assert_eq!(
        Some(rect),
        v.bounds_for_range(usize::MAX..usize::MAX, Default::default(), w, cx)
    );
    let target = LightTarget::new(w);
    unsafe {
        let ctx = ImmGetContext(target.hwnd as _);
        if ctx.is_null() {
            return;
        }
        let mut form: CANDIDATEFORM = std::mem::zeroed();
        let ok = ImmGetCandidateWindow(ctx, 0, &mut form);
        ImmReleaseContext(target.hwnd as _, ctx);
        if ok != 0 {
            assert_eq!(form.dwStyle, CFS_EXCLUDE);
            assert_eq!(
                form.ptCurrentPos.x,
                (f32::from(rect.left()) * target.scale).round() as i32
            );
            assert_eq!(
                form.ptCurrentPos.y,
                (f32::from(rect.bottom()) * target.scale).round() as i32
            );
            println!(
                "Native IME field anchor at {}, {}",
                form.ptCurrentPos.x, form.ptCurrentPos.y
            );
        }
    }
}

pub(super) fn end(target: LightTarget) {
    target.send(WM_IME_ENDCOMPOSITION, 0., 0., false);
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
            v.prefs.blink_ms = 0;
            v.prefs.smooth_terminal_resizing = false;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.preserve_sidebar_width = true;
            v.active_session = session.id;
            v.sessions = vec![session];
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! shot {
        ($name:literal) => {{
            wait!(260);
            cx.background_executor()
                .spawn(async move { capture(t.hwnd, $name) })
                .await;
        }};
    }
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 120., 520., false);
    wait!(520);
    pane.fixture_confirm_size();
    pane.fixture_output(b"\x1b[?25l\x1b[2J\x1b[2;5HAgent ready\x1b[4;5H> ");
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    shot!("ime-idle");
    let (grid, base) = view
        .update_in(cx, |v, w, cx| {
            let grid = *v.pane_metrics.get(&pane.id).unwrap().lock().unwrap();
            assert_eq!(grid.cursor, (6, 3));
            let base = v.bounds_for_range(0..0, Default::default(), w, cx).unwrap();
            assert_eq!(base.left(), px(grid.origin_x + 6. * grid.cell_w));
            assert_eq!(base.top(), px(grid.origin_y + 3. * grid.line_h));
            (grid, base)
        })
        .unwrap();
    // The first IME key precedes the first marked range, even with the
    // agent requesting reports for every key. Keep the user's layout intact.
    pane.fixture_output(b"\x1b[>11u");
    unsafe {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::VK_PROCESSKEY,
            WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
        };
        assert_ne!(PostMessageW(t.hwnd as _, WM_KEYDOWN, VK_PROCESSKEY as _, 0x00190001), 0);
        assert_ne!(PostMessageW(t.hwnd as _, WM_KEYUP, VK_PROCESSKEY as _, 0xc0190001u32 as isize), 0);
    }
    wait!(100);
    pane.expect_input(&mut wire, &[]);
    // Exercise GPUI's Windows input handler without switching the user's language.
    t.send(WM_IME_STARTCOMPOSITION, 0., 0., false);
    wait!(180);
    let candidate = || unsafe {
        let ctx = ImmGetContext(t.hwnd as _);
        if ctx.is_null() {
            return None;
        }
        let mut form: CANDIDATEFORM = std::mem::zeroed();
        let ok = ImmGetCandidateWindow(ctx, 0, &mut form);
        ImmReleaseContext(t.hwnd as _, ctx);
        (ok != 0).then_some(form)
    };
    let initial = cx.update(|_, _| candidate()).unwrap();
    if let Some(form) = initial {
        assert_eq!(
            form.ptCurrentPos.x,
            (f32::from(base.left()) * t.scale) as i32
        );
        assert_eq!(
            form.ptCurrentPos.y,
            (f32::from(base.top()) * t.scale) as i32 + (grid.line_h * t.scale) as i32 / 2
        );
        println!("Native IME candidate anchor passed");
    } else {
        println!("No native candidate window available");
    }
    let check_position = |rect: gpui::Bounds<gpui::Pixels>| {
        if initial.is_some() {
            let form = candidate().expect("native candidate position");
            assert_eq!(form.dwStyle, CFS_EXCLUDE);
            assert_eq!(
                form.ptCurrentPos.x,
                (f32::from(rect.left()) * t.scale).round() as i32
            );
            assert_eq!(
                form.ptCurrentPos.y,
                (f32::from(rect.bottom()) * t.scale).round() as i32
            );
            assert_eq!(
                form.rcArea.top,
                (f32::from(rect.top()) * t.scale).round() as i32
            );
        }
    };
    pane.select_cells((4, 1), (8, 1));
    assert!(pane.selected_text().is_some());
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "中文pin yin", Some(5..5), w, cx);
        assert!(pane.selected_text().is_none());
        assert_eq!(v.marked_text_range(w, cx), Some(0..9));
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 5..5);
        let caret = v.bounds_for_range(5..5, Default::default(), w, cx).unwrap();
        assert_eq!(
            v.bounds_for_range(usize::MAX..usize::MAX, Default::default(), w, cx),
            Some(caret)
        );
        assert!(caret.left() > base.left());
        assert_eq!(caret.top(), base.top());
        assert_eq!(
            v.character_index_for_point(caret.origin + gpui::point(px(1.), px(2.)), w, cx),
            Some(5)
        );
    })
    .unwrap();
    shot!("ime-hidden");
    let before_move = view.update_in(cx, |v, w, cx| {
        let before = v.bounds_for_range(5..5, Default::default(), w, cx).unwrap();
        check_position(before);
        // Same composition, only its UTF-16 insertion point moves.
        v.replace_and_mark_text_in_range(None, "中文pin yin", Some(2..2), w, cx);
        before
    }).unwrap();
    wait!(120);
    view.update_in(cx, |v, w, cx| {
        let after = v.bounds_for_range(2..2, Default::default(), w, cx).unwrap();
        assert_eq!(v.marked_text_range(w, cx), Some(0..9));
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 2..2);
        assert!(after.left() < before_move.left());
        assert_eq!(after.top(), before_move.top());
        check_position(after);
    }).unwrap();
    pane.expect_input(&mut wire, &[]);
    for key in [
        "left",
        "right",
        "up",
        "down",
        "backspace",
        "ctrl-left",
        "alt-right",
        "ctrl-down",
        "enter",
        "space",
        "escape",
    ] {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
            .unwrap();
    }
    pane.expect_input(&mut wire, &[]);
    view.update_in(cx, |v, w, cx| {
        assert!(v.ime_preedit.is_some());
        v.replace_and_mark_text_in_range(None, "中文pin yin", Some(0..2), w, cx);
    })
    .unwrap();
    shot!("ime-selection");
    let glass = view.update_in(cx, |v, _, cx| {
        let previous = (v.prefs.glass, v.prefs.pane_glass);
        v.prefs.glass = true;
        v.prefs.pane_glass = true;
        cx.notify();
        previous
    }).unwrap();
    shot!("ime-selection-glass");
    view.update_in(cx, |v, w, cx| {
        (v.prefs.glass, v.prefs.pane_glass) = glass;
        v.unmark_text(w, cx);
    }).unwrap();
    shot!("ime-cancel");
    pane.expect_input(&mut wire, &[]);
    // Consecutive segments under enhanced reporting commit exactly once.
    // The second pending segment must survive until its own commit.
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "zhong", None, w, cx);
        v.replace_text_in_range(None, "中", w, cx);
        v.replace_and_mark_text_in_range(None, "wen", Some(3..3), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..3));
    }).unwrap();
    pane.expect_input(&mut wire, &["中".as_bytes()]);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "文🙂", w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
    }).unwrap();
    pane.expect_input(&mut wire, &["文🙂".as_bytes()]);
    pane.fixture_output(b"\x1b[<u");
    // No empty COMPSTR or RESULTSTR. The very next key still belongs to the PTY.
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "pin", None, w, cx)
    })
    .unwrap();
    t.send(WM_IME_ENDCOMPOSITION, 0., 0., false);
    unsafe {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::VK_DOWN,
            WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
        };
        assert_ne!(
            PostMessageW(t.hwnd as _, WM_KEYDOWN, VK_DOWN as _, 0x01500001),
            0
        );
        assert_ne!(
            PostMessageW(t.hwnd as _, WM_KEYUP, VK_DOWN as _, 0xc1500001u32 as isize),
            0
        );
    }
    shot!("ime-ended");
    pane.expect_input(&mut wire, &[b"\x1b[B"]);
    view.update_in(cx, |v, w, cx| assert!(v.marked_text_range(w, cx).is_none()))
        .unwrap();
    println!("Native IME end without commit passed through the next Down key exactly once");
    pane.fixture_output(b"\x1b[999;999H");
    view.update_in(cx, |v, w, cx| {
        v.prefs.dark_mode = true;
        v.replace_and_mark_text_in_range(None, "a", Some(1..1), w, cx);
    })
    .unwrap();
    shot!("ime-edge");
    view.update_in(cx, |v, w, cx| {
        let end = v.bounds_for_range(1..1, Default::default(), w, cx).unwrap();
        let right = px(grid.origin_x + grid.cell_w * grid.cols as f32);
        assert!(end.left() <= right - px(1.5) && end.left() > right - px(grid.cell_w));
        assert_eq!(v.character_index_for_point(end.origin, w, cx), Some(1));
        check_position(end);
        v.replace_and_mark_text_in_range(None, "abcdef", Some(6..6), w, cx);
    })
    .unwrap();
    shot!("ime-wrap");
    view.update_in(cx, |v, w, cx| {
        let start = v.bounds_for_range(0..0, Default::default(), w, cx).unwrap();
        let end = v.bounds_for_range(6..6, Default::default(), w, cx).unwrap();
        check_position(end);
        if initial.is_some() {
            println!("Native IME candidate caret and wrap positions passed");
        }
        assert!((end.top() - start.top() - px(grid.line_h)).abs() < px(0.1));
        assert!(end.left() < base.left() + px(grid.cell_w * 2.));
        assert!(end.bottom() <= px(grid.origin_y + grid.line_h * grid.rows as f32 + 0.1));
        v.replace_text_in_range(None, "中文🙂", w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
    })
    .unwrap();
    pane.expect_input(&mut wire, &["中文🙂".as_bytes()]);
    shot!("ime-commit");
    pane.fixture_output(b"\x1b[2J\x1b[999;1H");
    let tall = format!("首行拼音\n{}最后一行", "选词\n".repeat(grid.rows + 2));
    let len = tall.encode_utf16().count();
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, &tall, Some(0..4), w, cx)
    })
    .unwrap();
    shot!("ime-tall-start");
    view.update_in(cx, |v, w, cx| {
        let rect = v.bounds_for_range(0..4, Default::default(), w, cx).unwrap();
        assert!((rect.top() - px(grid.origin_y)).abs() < px(0.1));
        check_position(rect);
        assert_eq!(v.character_index_for_point(rect.origin, w, cx), Some(0));
        v.replace_and_mark_text_in_range(None, &tall, None, w, cx);
    })
    .unwrap();
    shot!("ime-tall-end");
    view.update_in(cx, |v, w, cx| {
        let end = v
            .bounds_for_range(len..len, Default::default(), w, cx)
            .unwrap();
        assert!(
            (end.bottom() - px(grid.origin_y + grid.line_h * grid.rows as f32)).abs() < px(0.1)
        );
        check_position(end);
        assert_eq!(v.character_index_for_point(end.origin, w, cx), Some(len));
        assert_eq!(
            v.pane_metrics[&pane.id].lock().unwrap().cursor,
            (0, grid.rows - 1)
        );
    })
    .unwrap();
    t.send(WM_IME_ENDCOMPOSITION, 0., 0., false);
    shot!("ime-tall-cancel");
    view.update_in(cx, |v, w, cx| assert!(v.marked_text_range(w, cx).is_none()))
        .unwrap();
    pane.expect_input(&mut wire, &[]);
    println!("Terminal IME last column, tall selection, hit testing and idle end passed");
    let (other, mut other_wire) = TerminalPane::fixture_focus();
    let other_session = SessionModel::local_with_pane("Other".into(), other.clone()).unwrap();
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "pin", None, w, cx);
        assert!(v.ime_preedit.is_some());
        assert_eq!(crate::terminal::ime::owner(w), Some(crate::terminal::ime::Owner::Terminal(pane.id)));
        v.active_session = other_session.id;
        v.sessions.push(other_session);
        v.follow_pane_change(Some(pane.id));
        // A result may arrive before the new pane gets its first frame.
        v.replace_text_in_range(None, "迟到的提交", w, cx);
        assert_eq!(crate::terminal::ime::owner(w), None);
        cx.notify();
    })
    .unwrap();
    wait!(350);
    view.update_in(cx, |v, w, cx| {
        assert!(v.terminal_focus.owns(&other));
        assert!(v.marked_text_range(w, cx).is_none());
    })
    .unwrap();
    pane.expect_input(&mut wire, &[]);
    other.expect_input(&mut other_wire, &[]);
    view.update_in(cx, |v, w, cx| {
        // A cancelled preedit need not survive a frame. It must still
        // restore a visible cursor, even if key-down was VK_PROCESSKEY.
        for cancel in ["unmark", "empty-mark", "empty-replacement"] {
            let now = std::time::Instant::now();
            v.blink.sync(500, true, now);
            assert!(v.blink.tick(now + Duration::from_millis(500)));
            assert!(v.blink.hidden());
            v.replace_and_mark_text_in_range(None, "pin", None, w, cx);
            assert!(!v.blink.armed() && !v.blink.hidden());
            match cancel {
                "unmark" => v.unmark_text(w, cx),
                "empty-mark" => v.replace_and_mark_text_in_range(None, "", None, w, cx),
                _ => v.replace_text_in_range(Some(0..3), "", w, cx),
            }
            assert!(!v.blink.armed());
            assert!(!v.blink.hidden());
            assert!(v.ime_preedit.is_none());
        }
        v.open_find(other.id, w);
        v.replace_and_mark_text_in_range(None, "cha", None, w, cx);
        v.replace_and_mark_text_in_range(None, "chazhao", None, w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..7));
        v.close_find(other.id);
        v.replace_text_in_range(None, "查找", w, cx);
        assert!(crate::terminal::ime::owner(w).is_none());
        v.replace_text_in_range(None, "x", w, cx);
    }).unwrap();
    other.expect_input(&mut other_wire, &[b"x"]);
    view.update_in(cx, |v, w, cx| {
        // The replacement field shares the workspace input handler.
        v.open_find(other.id, w);
        v.replace_and_mark_text_in_range(None, "ci", None, w, cx);
        v.close_find(other.id);
        v.open_find(other.id, w);
        v.replace_text_in_range(None, "词", w, cx);
        assert_eq!(v.text_query(), Some(""));
        v.replace_and_mark_text_in_range(None, "xin", None, w, cx);
        v.replace_text_in_range(None, "新", w, cx);
        assert_eq!(v.text_query(), Some("新"));
        v.close_find(other.id);
        v.replace_and_mark_text_in_range(None, "old", None, w, cx);
        v.execute_command(AppCommand::OpenCommandPalette, w, cx);
        v.replace_and_mark_text_in_range(None, "late", None, w, cx);
        assert!(v.marked_text_range(w, cx).is_none());
        assert_eq!(v.text_query(), Some(""));
    })
    .unwrap();
    wait!(300);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "font", w, cx);
        v.replace_and_mark_text_in_range(Some(0..4), &"窗口工具".repeat(19), None, w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..76));
    })
    .unwrap();
    shot!("ime-palette-long");
    view.update_in(cx, check_field).unwrap();
    end(t);
    unsafe {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::VK_END,
            WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
        };
        assert_ne!(
            PostMessageW(t.hwnd as _, WM_KEYDOWN, VK_END as _, 0x014f0001),
            0
        );
        assert_ne!(
            PostMessageW(t.hwnd as _, WM_KEYUP, VK_END as _, 0xc14f0001u32 as isize),
            0
        );
    }
    shot!("ime-palette-end");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.marked_text_range(w, cx), None);
        assert_eq!(v.text_query(), Some("font"));
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 4..4);
    })
    .unwrap();
    other.expect_input(&mut other_wire, &[]);
    println!("Palette IME native End key restored font query without terminal input");
    println!("Terminal IME hidden cursor, selection, key routing, cancel, wrapping, commit and focus passed");
}
