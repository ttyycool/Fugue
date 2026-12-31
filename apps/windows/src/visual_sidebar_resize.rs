//! WM_* input goes to a real top level window. Read the ordered PTY frames
//! to distinguish deferred grid updates from a merely clipped terminal.
use super::*;
use pane_motion_roundtrip::grid_requests;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetWindowRect, SetWindowPos, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOZORDER,
};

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
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    macro_rules! change {
        ($f:expr) => {{
            view.update_in(cx, |v, w, cx| {
                ($f)(v, w, &mut *cx);
                cx.notify()
            })
            .unwrap();
            wait!(220);
        }};
    }
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    let frame = || unsafe {
        let mut rect: RECT = std::mem::zeroed();
        assert_ne!(GetWindowRect(t.hwnd as _, &mut rect), 0);
        (
            rect.left,
            rect.top,
            rect.right - rect.left,
            rect.bottom - rect.top,
        )
    };
    let size = |width: i32, height: i32| unsafe {
        assert_ne!(
            SetWindowPos(
                t.hwnd as _,
                std::ptr::null_mut(),
                0,
                0,
                width,
                height,
                SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOMOVE
            ),
            0
        );
    };
    let original = frame();
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let local = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let (prefs, sessions, active) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.preserve_sidebar_width = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.smooth_terminal_resizing = false;
            v.prefs.motion = Motion::Off;
            v.prefs.blink_ms = 0;
            v.prefs.behavior.copy_on_selection = false;
            v.prefs.save();
            let active = std::mem::replace(&mut v.active_session, local.id);
            let sessions = std::mem::replace(&mut v.sessions, vec![local]);
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (prefs, sessions, active)
        })
        .unwrap();
    macro_rules! state {
        ($value:expr,$dragging:expr) => {{
            let actual = inspect!(|v: &FugueWorkspace| {
                assert_eq!(v.focused_pane().unwrap().id, pane.id);
                (
                    v.prefs.sidebar_width,
                    matches!(v.resizing, Some(ResizeDrag::Sidebar(_))),
                )
            });
            assert_eq!(actual, ($value, $dragging));
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(180);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("sidebar-resize-", $name)) })
                .await;
        }};
    }
    macro_rules! down {
        ($x:expr) => {{
            t.send(WM_MOUSEMOVE, $x, 328., false);
            wait!(80);
            t.send(WM_LBUTTONDOWN, $x, 328., true);
            wait!(120);
        }};
    }
    macro_rules! drag {
        ($x:expr) => {{
            t.send(WM_MOUSEMOVE, $x, 328., true);
            wait!(160);
        }};
    }
    macro_rules! up {
        ($x:expr) => {{
            t.send(WM_LBUTTONUP, $x, 328., false);
            wait!(180);
        }};
    }
    wait!(440);
    pane.fixture_confirm_size();
    pane.fixture_output(b"Local session\r\nSidebar resize");
    let initial = grid_requests(&pane, &mut wire);
    let cols = initial.last().unwrap().0;
    shot!("left");
    // The sidebar spring holds the PTY grid even with smooth drag resizing enabled.
    // Stop at an intermediate frame so a slow capture can't mask a resize burst.
    for smooth in [true, false] {
        change!(|v: &mut FugueWorkspace, w, cx| {
            v.prefs.motion = Motion::Natural;
            v.prefs.smooth_terminal_resizing = smooth;
            v.footer.elapsed = Some(0.070);
            v.execute_command(AppCommand::ToggleSidebar, w, cx);
        });
        if smooth {
            shot!("closing");
        }
        assert!((inspect!(|v: &FugueWorkspace| v.sidebar_fraction) * 240. - 143.584).abs() < 0.01);
        let interim = grid_requests(&pane, &mut wire);
        assert!(
            interim.is_empty(),
            "closing sent intermediate PTY sizes {interim:?}"
        );
        change!(|v: &mut FugueWorkspace, _, _| v.footer.elapsed = Some(0.7));
        let hidden = grid_requests(&pane, &mut wire);
        assert_eq!(hidden.len(), 1);
        assert!(hidden[0].0 > cols);
        pane.fixture_confirm_size();
        change!(|v: &mut FugueWorkspace, w, cx| {
            v.footer.elapsed = Some(0.070);
            v.execute_command(AppCommand::ToggleSidebar, w, cx);
        });
        if smooth {
            shot!("opening");
        }
        assert!((inspect!(|v: &FugueWorkspace| v.sidebar_fraction) * 240. - 96.416).abs() < 0.01);
        assert!(grid_requests(&pane, &mut wire).is_empty());
        change!(|v: &mut FugueWorkspace, _, _| v.footer.elapsed = Some(0.7));
        assert_eq!(grid_requests(&pane, &mut wire), [*initial.last().unwrap()]);
        pane.fixture_confirm_size();
    }
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.motion = Motion::Off;
        v.footer.elapsed = None;
    });
    // The window moves only on the sidebar side. Turning motion off must
    // not publish a full-width intermediate grid to an interactive agent.
    let delta = (240. * t.scale).round() as i32;
    for side in [TabStyle::Left, TabStyle::Right] {
        change!(|v: &mut FugueWorkspace, _, _| {
            v.prefs.tab_style = side;
            v.prefs.preserve_sidebar_width = false;
            v.prefs.smooth_terminal_resizing = true;
        });
        pane.fixture_confirm_size();
        let _ = grid_requests(&pane, &mut wire);
        change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(
            AppCommand::ToggleSidebar,
            w,
            cx
        ));
        let hidden = frame();
        assert_eq!(
            hidden,
            (
                original.0 + if side == TabStyle::Left { delta } else { 0 },
                original.1,
                original.2 - delta,
                original.3
            )
        );
        let sent = grid_requests(&pane, &mut wire);
        assert!(
            sent.len() <= 1 && sent.iter().all(|r| r.0.abs_diff(cols) <= 2),
            "temporary grid {sent:?}"
        );
        pane.fixture_confirm_size();
        if side == TabStyle::Left {
            shot!("frame-left");
        } else {
            shot!("frame-right");
        }
        change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(
            AppCommand::ToggleSidebar,
            w,
            cx
        ));
        assert_eq!(frame(), original);
        let shown = grid_requests(&pane, &mut wire);
        assert!(
            shown.len() <= 1 && shown.iter().all(|r| r.0 == cols),
            "temporary grid {shown:?}"
        );
        pane.fixture_confirm_size();
        eprintln!("Sidebar frame {side:?} {original:?} -> {hidden:?} -> original, grids {sent:?} -> {shown:?}");
    }
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.preserve_sidebar_width = true;
        v.prefs.smooth_terminal_resizing = false;
    });
    assert!(grid_requests(&pane, &mut wire).is_empty());
    t.expect_hit(235., 328., false, cx).await;
    down!(235.);
    state!(240., true);
    drag!(112.);
    state!(167., true);
    shot!("minimum");
    drag!(908.);
    state!(480., true);
    shot!("maximum");
    drag!(304.);
    state!(304., true);
    assert_eq!(FuguePreferences::load().sidebar_width, 240.);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    // Deliberately skip WM_MOUSEMOVE at the last position.
    up!(340.);
    state!(340., false);
    assert_eq!(FuguePreferences::load().sidebar_width, 340.);
    let final_size = grid_requests(&pane, &mut wire);
    assert_eq!(final_size.len(), 1);
    assert!(final_size[0].0 < cols);
    pane.fixture_confirm_size();
    shot!("release");
    down!(337.);
    drag!(273.);
    state!(273., true);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    wait!(170);
    state!(273., false);
    assert_eq!(FuguePreferences::load().sidebar_width, 273.);
    drag!(410.);
    up!(410.);
    state!(273., false);
    // grid_requests fails on any input before the sentinel, including a leaked Esc.
    let cancel = grid_requests(&pane, &mut wire);
    assert_eq!(cancel.len(), 1);
    shot!("escape");
    down!(270.);
    drag!(250.);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.tab_style = TabStyle::Right);
    drag!(440.);
    up!(440.);
    state!(250., false);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.smooth_terminal_resizing = true;
        v.prefs.dark_mode = true;
        v.prefs.pane_style = PaneStyle::Compact;
    });
    grid_requests(&pane, &mut wire);
    t.expect_hit(1035., 328., false, cx).await;
    down!(1035.);
    drag!(800.);
    state!(480., true);
    let narrow = grid_requests(&pane, &mut wire);
    assert_eq!(narrow.len(), 1);
    pane.fixture_confirm_size();
    shot!("right-maximum");
    drag!(1180.);
    state!(167., true);
    let wide = grid_requests(&pane, &mut wire);
    assert_eq!(wide.len(), 1);
    assert!(wide[0].0 > narrow[0].0);
    pane.fixture_confirm_size();
    shot!("right-minimum");
    up!(940.);
    state!(340., false);
    assert_eq!(FuguePreferences::load().sidebar_width, 340.);
    assert_eq!(frame(), original);
    shot!("right-release");
    // A new overlay or a hidden sidebar invalidates a captured press.
    down!(943.);
    state!(340., true);
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ToggleSidebar, w, cx));
    drag!(400.);
    up!(400.);
    state!(340., false);
    shot!("hidden");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.sidebar_visible = true;
        v.prefs.dark_mode = false;
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.sidebar_width = 240.;
    });
    down!(237.);
    state!(240., true);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-p").unwrap(), cx))
        .unwrap();
    wait!(280);
    state!(240., false);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.overlay,
        ActiveOverlay::CommandPalette { .. }
    )));
    up!(445.);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    wait!(230);
    let (other, _other_wire) = TerminalPane::fixture_focus();
    let (last, _last_wire) = TerminalPane::fixture_focus();
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        let mut background = crate::model::TabModel::single(other.id);
        background.layout = background
            .layout
            .split_leaf(other.id, SplitAxis::Columns, last.id);
        background.label = Some("Split workspace".into());
        s.panes.insert(other.id, other.clone());
        s.panes.insert(last.id, last.clone());
        s.tabs.push(background);
    });
    let width = cx
        .update(|w, _| f32::from(w.viewport_size().width))
        .unwrap();
    size(
        original.2 - ((width - 800.) * t.scale).round() as i32,
        original.3,
    );
    wait!(450);
    let resized = frame();
    let viewport = cx
        .update(|w, _| f32::from(w.viewport_size().width))
        .unwrap();
    let cap = (viewport - 536.).floor();
    down!(237.);
    drag!(520.);
    state!(cap, true);
    up!(520.);
    state!(cap, false);
    assert_eq!(frame(), resized);
    // Keep the 58-row backing grid from compact mode until its server
    // acknowledges the new size. Both text and pointer mapping must survive.
    shot!("protected");
    view.update_in(cx, |v, _, _| {
        let metrics = v.pane_metrics[&pane.id].lock().unwrap();
        assert!(metrics.rows < wide[0].1 as usize);
        assert_eq!(metrics.first_row, 0);
        assert_eq!(
            metrics.hit(metrics.origin_x, metrics.origin_y),
            Some((0, 0))
        );
        assert_eq!(metrics.cursor.1, 1);
    })
    .unwrap();
    // With the same outstanding resize, advance to the last physical row.
    // Selecting the word through the HWND proves that drawing and hit testing
    // use the same origin after the viewport scrolls.
    pane.fixture_output(b"\x1b[999;1HLive prompt");
    wait!(240);
    let metrics = inspect!(|v: &FugueWorkspace| *v.pane_metrics[&pane.id].lock().unwrap());
    let last_row = wide[0].1 as usize - 1;
    assert_eq!(metrics.first_row + metrics.rows, last_row + 1);
    assert_eq!(metrics.cursor.1, metrics.rows - 1);
    let x = metrics.origin_x + 2.5 * metrics.cell_w;
    let y = metrics.origin_y + (metrics.rows as f32 - 0.5) * metrics.line_h;
    assert_eq!(metrics.hit(x, y), Some((2, last_row)));
    t.click(x, y);
    t.click(x, y);
    shot!("bottom");
    assert_eq!(pane.selected_text().as_deref(), Some("Live"));
    t.click(x + 12. * metrics.cell_w, y);
    pane.fixture_output(b"\x1b[1;1HReady");
    shot!("returned");
    let top = inspect!(|v: &FugueWorkspace| *v.pane_metrics[&pane.id].lock().unwrap());
    assert_eq!(top.first_row, 0);
    assert_eq!(top.cursor, (5, 0));
    assert_eq!(top.hit(x, top.origin_y + top.line_h * 0.5), Some((2, 0)));
    eprintln!(
        "Held grid {} rows in {} visible rows, selected Live at physical row {}, returned to row 1",
        last_row + 1,
        metrics.rows,
        last_row + 1
    );
    eprintln!("Sidebar resize held {cols} cols until release {:?}, live {:?} to {:?}, background split limited sidebar to {cap} at {viewport}", final_size,narrow,wide);
    // Ask the actual window procedure for the user's tracking limits.
    // GPUI handles the message synchronously, so send it off the UI thread.
    let client = || unsafe {
        let mut c: RECT = std::mem::zeroed();
        assert_ne!(GetClientRect(t.hwnd as _, &mut c), 0);
        (c.right, c.bottom)
    };
    let chrome = (frame().2 - client().0, frame().3 - client().1);
    macro_rules! check_limit {
        ($width:expr) => {{
            let hwnd = t.hwnd;
            let track = cx
                .background_executor()
                .spawn(async move {
                    use windows_sys::Win32::UI::WindowsAndMessaging::{
                        MINMAXINFO, WM_GETMINMAXINFO,
                    };
                    unsafe {
                        let mut m: MINMAXINFO = std::mem::zeroed();
                        SendMessageW(
                            hwnd as _,
                            WM_GETMINMAXINFO,
                            0,
                            std::ptr::from_mut(&mut m) as isize,
                        );
                        (m.ptMinTrackSize.x, m.ptMinTrackSize.y)
                    }
                })
                .await;
            let expected = (
                ($width * t.scale).ceil() as i32,
                (440. * t.scale).ceil() as i32,
            );
            assert_eq!((track.0 - chrome.0, track.1 - chrome.1), expected);
            println!(
                "Window limit {} x {} client, native tracking {} x {}",
                expected.0, expected.1, track.0, track.1
            );
        }};
    }
    check_limit!(800.);
    size(
        (550. * t.scale) as i32 + chrome.0,
        (320. * t.scale) as i32 + chrome.1,
    );
    wait!(450);
    assert_eq!(
        client(),
        (
            (800. * t.scale).ceil() as i32,
            (440. * t.scale).ceil() as i32
        )
    );
    let hwnd = t.hwnd;
    cx.background_executor()
        .spawn(async move { capture(hwnd, "window-limit-background") })
        .await;
    let small = frame();
    pane.fixture_confirm_size();
    let _ = grid_requests(&pane, &mut wire);
    change!(|v: &mut FugueWorkspace,
             w: &mut gpui::Window,
             cx: &mut gpui::Context<FugueWorkspace>| {
        v.prefs.preserve_sidebar_width = false;
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
    });
    assert_eq!(frame(), small);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ToggleSidebar, w, cx));
    let hidden = frame();
    assert_eq!(client().0, (760. * t.scale).ceil() as i32);
    assert_eq!(hidden.0 + hidden.2, small.0 + small.2);
    check_limit!(760.);
    shot!("frame-minimum");
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ToggleSidebar, w, cx));
    assert_eq!(client().0, (1024. * t.scale).ceil() as i32);
    assert_eq!(frame().0 + frame().2, small.0 + small.2);
    check_limit!(800.);
    eprintln!(
        "Sidebar frame minimum 800 -> 760 -> 1024, same-frame reversal retained frame and grid"
    );
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.preserve_sidebar_width = true);
    let (third, _third_wire) = TerminalPane::fixture_focus();
    change!(|v: &mut FugueWorkspace, _, _| {
        let session = v.active_session_mut().unwrap();
        let background = session.tabs.last_mut().unwrap();
        background.layout = background
            .layout
            .split_leaf(last.id, SplitAxis::Columns, third.id);
        session.panes.insert(third.id, third.clone());
    });
    wait!(270);
    check_limit!(1068.);
    assert_eq!(client().0, (1068. * t.scale).ceil() as i32);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        pane.id
    );
    change!(|v: &mut FugueWorkspace, _, _| {
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs.last().unwrap().id;
    });
    wait!(310);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "window-limit-columns") })
        .await;
    view.update_in(cx, |v, _, _| {
        for id in [other.id, last.id, third.id] {
            let m = *v.pane_metrics[&id].lock().unwrap();
            assert!(m.cols >= 16 && m.rows >= 3);
        }
    })
    .unwrap();
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.sidebar_visible = false);
    check_limit!(812.);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.pane_style = PaneStyle::Compact;
    });
    check_limit!(778.);
    change!(|v: &mut FugueWorkspace, _, _| {
        let session = v.active_session_mut().unwrap();
        session.selected_tab = session.tabs[0].id;
        session.tabs.truncate(1);
    });
    check_limit!(760.);
    assert_eq!(
        client().0,
        (1068. * t.scale).ceil() as i32,
        "a relaxed minimum must not shrink the window"
    );
    unsafe {
        assert_ne!(
            SetWindowPos(
                t.hwnd as _,
                std::ptr::null_mut(),
                original.0,
                original.1,
                original.2,
                original.3,
                SWP_NOACTIVATE | SWP_NOZORDER
            ),
            0
        );
    }
    wait!(370);
    view.update_in(cx, |v, _, cx| {
        v.sessions = sessions;
        v.active_session = active;
        v.prefs = prefs;
        v.prefs.save();
        cx.notify()
    })
    .unwrap();
    wait!(220);
}
