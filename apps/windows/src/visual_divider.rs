//! WM_* input goes to a real top level window. Read the ordered PTY frames
//! to distinguish deferred grid updates from a merely clipped terminal.
use super::*;
use pane_motion_roundtrip::grid_requests;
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
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let mut local = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let (other, mut second) = TerminalPane::fixture_focus();
    let id = uuid::Uuid::new_v4();
    local.panes.insert(other.id, other.clone());
    local.tabs[0].split_at(pane.id, crate::model::Direction::Right, other.id, id);
    local.tabs[0].focus(pane.id);
    let initial_split = local.tabs[0].clone();
    let (prefs, sessions, active) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.preserve_sidebar_width = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.glass = false;
            v.prefs.pane_glass = false;
            v.prefs.tint_with_theme = true;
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
        ($ratio:expr,$dragging:expr,$pinned:expr) => {{
            inspect!(|v: &FugueWorkspace| {
                let tab = v.active_session().unwrap().active_tab().unwrap();
                assert_eq!(tab.focused_pane, pane.id);
                let PaneLayout::Split { ratio, .. } = tab.layout else {
                    panic!()
                };
                assert!(
                    (ratio - $ratio).abs() < 0.0002,
                    "ratio {ratio} expected {}",
                    $ratio
                );
                assert_eq!(matches!(v.resizing, Some(ResizeDrag::Split(_))), $dragging);
                assert_eq!(tab.pinned_dividers.contains(&id), $pinned);
            });
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(170);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("divider-", $name)) })
                .await;
        }};
    }
    macro_rules! pointer {
        ($msg:expr,$x:expr,$y:expr,$held:expr) => {{
            t.send($msg, $x, $y, $held);
            wait!(150);
        }};
    }
    wait!(440);
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    pane.fixture_output(b"Agent session\r\nWorking");
    other.fixture_output(b"Shell\r\nReady");
    let before = grid_requests(&pane, &mut wire);
    let before_b = grid_requests(&other, &mut second);
    let (width, height) = cx
        .update(|w, _| {
            (
                f32::from(w.viewport_size().width),
                f32::from(w.viewport_size().height),
            )
        })
        .unwrap();
    eprintln!("Divider window {width} x {height}, grids {before:?} {before_b:?}");
    let x = width * 0.5;
    let span = width - 24.;
    pointer!(WM_MOUSEMOVE, x - 94., 328., false);
    shot!("idle");
    // Switch materials in-place. Neither the split nor its terminal theme
    // should be replaced when only the chrome tint changes.
    let light = inspect!(|v: &FugueWorkspace| v.selected_theme().colors);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.tint_with_theme = false);
    shot!("system-light");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.selected_theme().colors), light);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.dark_mode = true);
    shot!("system-dark");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.glass = true;
        v.prefs.pane_glass = true;
    });
    shot!("system-glass");
    t.expect_hit(1000., 23., true, cx).await;
    cursor_roundtrip::move_caption(t, 1000., 23., cx).await;
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.glass = false;
        v.prefs.pane_glass = false;
        v.prefs.tint_with_theme = true;
        v.prefs.dark_mode = false;
    });
    pointer!(WM_MOUSEMOVE, x - 94., 328., false);
    state!(0.5, false, false);
    shot!("system-restored");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.selected_theme().colors), light);
    eprintln!("Classic system light, dark, glass caption drag and restored theme kept the split");

    pointer!(WM_MOUSEMOVE, x, 328., false);
    shot!("hover");
    tile_roundtrip::leave_window(t);
    shot!("left-window");
    pointer!(WM_MOUSEMOVE, x, 328., false);
    shot!("reentered");
    let grab = x + 3.;
    pointer!(WM_LBUTTONDOWN, grab, 328., true);
    state!(0.5, true, false);
    pointer!(WM_MOUSEMOVE, grab, 383., true);
    state!(0.5, true, false);
    pointer!(WM_MOUSEMOVE, grab + 100., 383., true);
    state!(0.5 + 100. / span, true, true);
    shot!("drag");
    pointer!(WM_MOUSEMOVE, width - 1., 383., true);
    state!(1. - 260. / span, true, true);
    shot!("limit");
    pointer!(WM_MOUSEMOVE, width - 100., 383., true);
    state!(1. - 260. / span, true, true);
    pointer!(WM_MOUSEMOVE, grab + 102., 383., true);
    state!(0.5 + 102. / span, true, true);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    assert!(grid_requests(&other, &mut second).is_empty());
    pointer!(WM_LBUTTONUP, grab + 136., 383., false);
    state!(0.5 + 136. / span, false, true);
    let first = grid_requests(&pane, &mut wire);
    let last = grid_requests(&other, &mut second);
    assert_eq!((first.len(), last.len()), (1, 1));
    assert!(first[0].0 > before.last().unwrap().0 && last[0].0 < before_b.last().unwrap().0);
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    pane.fixture_output(b"\r\nDone");
    shot!("release");
    change!(|v: &mut FugueWorkspace, _, _| v
        .active_session_mut()
        .unwrap()
        .active_tab_mut()
        .unwrap()
        .pinned_dividers
        .clear());
    t.click(grab + 136., 383.);
    t.click(grab + 136., 383.);
    wait!(260);
    state!(0.5 + 136. / span, false, false);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    assert!(grid_requests(&other, &mut second).is_empty());
    shot!("double");
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::BalanceSplits, w, cx));
    state!(0.5, false, false);
    shot!("balanced");
    pointer!(WM_LBUTTONDOWN, grab, 328., true);
    state!(0.5, true, false);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.pane_style = PaneStyle::Compact);
    pointer!(WM_LBUTTONUP, grab + 140., 328., false);
    state!(0.5, false, false);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.dark_mode = true;
        v.prefs.smooth_terminal_resizing = true;
        if let PaneLayout::Split { axis, .. } = &mut v
            .active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .layout
        {
            *axis = SplitAxis::Rows;
        }
    });
    let y = (height + 40.) * 0.5;
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    grid_requests(&pane, &mut wire);
    grid_requests(&other, &mut second);
    pointer!(WM_MOUSEMOVE, 400., y - 80., false);
    shot!("row-idle");
    pointer!(WM_MOUSEMOVE, 400., y, false);
    shot!("row-hover");
    pointer!(WM_LBUTTONDOWN, 400., y - 2., true);
    state!(0.5, true, false);
    pointer!(WM_MOUSEMOVE, 400., y - 82., true);
    state!(0.5 - 80. / (height - 40.), true, true);
    let live = grid_requests(&pane, &mut wire);
    let live_b = grid_requests(&other, &mut second);
    assert!(!live.is_empty() && !live_b.is_empty());
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    shot!("row-drag");
    pointer!(WM_LBUTTONUP, 400., y - 102., false);
    state!(0.5 - 100. / (height - 40.), false, true);
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    shot!("row-release");
    // A new peer ratio with the same split ID must win over the final
    // delta from a drag that began with the previous layout.
    pointer!(WM_LBUTTONDOWN, 400., y - 100., true);
    state!(0.5 - 100. / (height - 40.), true, true);
    pointer!(WM_MOUSEMOVE, 400., y - 72., true);
    change!(|v: &mut FugueWorkspace, _, _| {
        let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
        assert!(tab.layout.resize(id, 0.5));
    });
    state!(0.5, false, true);
    pointer!(WM_LBUTTONUP, 400., y - 140., false);
    state!(0.5, false, true);
    shot!("peer");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.glass = true;
        v.prefs.tint_with_theme = true;
    });
    shot!("glass-dark-theme");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.tint_with_theme = false);
    shot!("glass-dark");
    pointer!(WM_MOUSEMOVE, 400., y, false);
    shot!("glass-dark-hover");
    pointer!(WM_LBUTTONDOWN, 400., y, true);
    state!(0.5, true, true);
    // SetActiveWindow(NULL) need not produce a transition when the
    // fixture has no foreground input queue. Post the same WM_ACTIVATE
    // pair directly to this HWND; GPUI still handles both notifications.
    let activation = |active: bool| {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_ACTIVATE};
        assert_ne!(
            unsafe { PostMessageW(t.hwnd as _, WM_ACTIVATE, active as usize, 0) },
            0
        );
    };
    activation(false);
    wait!(250);
    assert!(inspect!(|v: &FugueWorkspace| !v.window_active));
    state!(0.5, false, true);
    shot!("glass-dark-inactive");
    activation(true);
    wait!(250);
    assert!(inspect!(|v: &FugueWorkspace| v.window_active));
    pointer!(WM_LBUTTONUP, 400., y + 120., false);
    state!(0.5, false, true);
    pointer!(WM_MOUSEMOVE, 400., y + 92., false);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.dark_mode = false;
        let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
        if let PaneLayout::Split { axis, .. } = &mut tab.layout {
            *axis = SplitAxis::Columns;
        }
    });
    shot!("glass-light");
    pointer!(WM_LBUTTONDOWN, x, 350., true);
    state!(0.5, true, true);
    change!(|v: &mut FugueWorkspace, _, _| {
        let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
        if let PaneLayout::Split { axis, .. } = &mut tab.layout {
            *axis = SplitAxis::Rows;
        }
    });
    pointer!(WM_LBUTTONUP, x + 175., 350., false);
    state!(0.5, false, true);
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tint_with_theme = true;
        let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
        if let PaneLayout::Split { axis, .. } = &mut tab.layout {
            *axis = SplitAxis::Columns;
        }
    });
    pointer!(WM_MOUSEMOVE, 400., 300., false);
    shot!("glass-light-theme");
    // A floating split still uses the compact material in comfortable mode.
    let (third, _wire) = TerminalPane::fixture_focus();
    change!(|v: &mut FugueWorkspace, w: &mut Window, _| {
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.tint_with_theme = false;
        let canvas = v.floating_canvas(w);
        let s = v.active_session_mut().unwrap();
        s.panes.insert(third.id, third.clone());
        let tab = s.active_tab_mut().unwrap();
        tab.focus(other.id);
        assert!(tab.toggle_float(canvas, 8., 12.));
        tab.floating[0].unit = Rect::new(340., 150., 544., 342.).normalized(canvas);
        tab.split_at(
            other.id,
            crate::model::Direction::Down,
            third.id,
            uuid::Uuid::new_v4(),
        );
    });
    shot!("glass-floating");
    pointer!(WM_MOUSEMOVE, 591., 367., false);
    shot!("glass-floating-hover");
    eprintln!("Divider re-entry, remote layout interruption, deactivation and glass states passed");

    // Keep one native window and both PTY streams for the fade scenarios.
    use crate::palette_options::Fade;
    pointer!(WM_MOUSEMOVE, 150., 350., false);
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        s.panes.remove(&third.id);
        *s.active_tab_mut().unwrap() = initial_split.clone();
        v.prefs.glass = false;
        v.prefs.tint_with_theme = true;
        v.prefs.behavior.fade = Fade::Off;
        v.prefs.behavior.inactive_windows = true;
        v.prefs.behavior.follow_mouse = false;
    });
    for terminal in [&pane, &other] {
        terminal.fixture_confirm_size();
        terminal.fixture_output(
            b"\x1b[2J\x1b[H\x1b[48;2;0;0;0m                \x1b[48;2;255;255;255m                \x1b[0m\r\nAgent session\r\nWorking",
        );
    }
    macro_rules! fade {
        ($name:literal) => {{
            wait!(230);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("pane-fade-", $name)) })
                .await;
        }};
    }
    fade!("off");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.behavior.fade = Fade::Surface);
    fade!("surface");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.behavior.fade = Fade::Content);
    fade!("content");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.behavior.fade = Fade::Both);
    fade!("both");
    pointer!(WM_MOUSEMOVE, 876., 64., false);
    assert!(inspect!(
        |v: &FugueWorkspace| v.terminal_focus.owns(&pane) && v.pane_drag.header == Some(other.id)
    ));
    fade!("header");
    pointer!(WM_MOUSEMOVE, 150., 350., false);
    activation(false);
    wait!(250);
    assert!(inspect!(
        |v: &FugueWorkspace| !v.window_active && !v.terminal_focus.owns(&pane)
    ));
    fade!("inactive");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.behavior.inactive_windows = false);
    fade!("inactive-disabled");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.behavior.inactive_windows = true;
        v.prefs.pane_style = PaneStyle::Compact;
    });
    fade!("compact-inactive");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.pane_style = PaneStyle::Comfortable;
        v.prefs.glass = true;
        v.prefs.dark_mode = true;
    });
    fade!("glass-inactive");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.pane_glass = true);
    fade!("pane-glass-inactive");
    activation(true);
    wait!(250);
    assert!(inspect!(
        |v: &FugueWorkspace| v.window_active && v.terminal_focus.owns(&pane)
    ));
    fade!("pane-glass");
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.dark_mode = false;
        v.prefs.glass = false;
        v.prefs.pane_glass = false;
    });
    other.fixture_output(b"\r\nBackground update");
    fade!("output");
    pane.take_inputs(&mut wire);
    other.take_inputs(&mut second);
    t.click(815., 205.);
    wait!(200);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx))
        .unwrap();
    wait!(150);
    other.expect_input(&mut second, &[b"\x1b[B"]);
    pane.expect_input(&mut wire, &[]);
    other.fixture_output(b"\r\nKey received");
    fade!("refocused");
    eprintln!(
        "Pane fade modes, background output, click focus and exclusive keyboard routing passed"
    );
    // Hovering the other header reveals controls without moving input.
    // Entering its canvas sends DEC focus before the first motion report.
    pane.fixture_output(b"[?1004h[?1003h[?1006h");
    other.fixture_output(b"[?1004h");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.behavior.follow_mouse = true);
    pane.take_inputs(&mut wire);
    other.take_inputs(&mut second);
    pointer!(WM_MOUSEMOVE, 210., 64., false);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    pane.expect_input(&mut wire, &[]);
    pointer!(WM_MOUSEMOVE, 210., 260., false);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&pane)));
    let packets = pane.take_inputs(&mut wire);
    assert_eq!(packets.len(), 2, "{packets:?}");
    assert_eq!(packets[0], b"[I");
    assert!(packets[1].starts_with(b"[<35;"));
    other.expect_input(&mut second, &[b"[O"]);
    // The application enables tracking while the pointer stays in one cell.
    let x = inspect!(|v: &FugueWorkspace| {
        let metrics = *v.pane_metrics[&pane.id].lock().unwrap();
        let (col, _) = metrics.hit(250., 260.).unwrap();
        metrics.origin_x + (col as f32 + 0.5) * metrics.cell_w
    });
    pane.fixture_output(b"\x1b[?1003l");
    pointer!(WM_MOUSEMOVE, x - 1., 260., false);
    pane.expect_input(&mut wire, &[]);
    pane.fixture_output(b"\x1b[?1003h");
    pointer!(WM_MOUSEMOVE, x, 260., false);
    pointer!(WM_MOUSEMOVE, x + 1., 260., false);
    let resumed = pane.take_inputs(&mut wire);
    assert_eq!(resumed.len(), 1, "{resumed:?}");
    assert!(resumed[0].starts_with(b"\x1b[<35;"));

    // Find owns the keyboard. Its field occludes the terminal, but moving
    // over a sibling's exposed cells still reaches that sibling's TUI.
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.shortcuts = Default::default());
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-f").unwrap(), cx))
        .unwrap();
    assert!(!inspect!(|v: &FugueWorkspace| v.terminal_focus.active()));
    wait!(180);
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    let field = inspect!(|v: &FugueWorkspace| v.find_bars[&pane.id].bounds.get().center());
    pointer!(WM_MOUSEMOVE, field.x.into(), field.y.into(), false);
    pane.expect_input(&mut wire, &[]);
    other.fixture_output(b"\x1b[?1003h\x1b[?1006h");
    let right = inspect!(|v: &FugueWorkspace| {
        let metrics = *v.pane_metrics[&other.id].lock().unwrap();
        let (col, _) = metrics.hit(815., 205.).unwrap();
        metrics.origin_x + (col as f32 + 0.5) * metrics.cell_w
    });
    pointer!(WM_MOUSEMOVE, right, 205., false);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("a").unwrap(), cx))
        .unwrap();
    wait!(160);
    pointer!(WM_MOUSEMOVE, right + 1., 205., false);
    assert!(inspect!(|v: &FugueWorkspace| {
        matches!(&v.overlay, ActiveOverlay::Find { pane: id, query } if *id == pane.id && query == "a")
            && v.focused_pane().is_some_and(|p| p.id == pane.id)
            && !v.terminal_focus.active()
    }));
    pane.expect_input(&mut wire, &[]);
    let motion = other.take_inputs(&mut second);
    assert_eq!(motion.len(), 1, "{motion:?}");
    assert!(motion[0].starts_with(b"\x1b[<35;"));
    other.fixture_output(b"\x1b[?1003l");
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    wait!(160);
    pane.expect_input(&mut wire, &[b"\x1b[I"]);
    pointer!(WM_MOUSEMOVE, right - 1., 205., false);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx))
        .unwrap();
    wait!(150);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    pane.expect_input(&mut wire, &[b"\x1b[O"]);
    other.expect_input(&mut second, &[b"\x1b[I", b"\x1b[B"]);
    eprintln!("Divider deferred grids {first:?} {last:?}, live {live:?} {live_b:?}");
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
