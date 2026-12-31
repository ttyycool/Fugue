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
    let canvas = Rect::new(0., 0., 1264., 746.);
    assert!(local.tabs[0].toggle_float(canvas, 8., 12.));
    local.tabs[0].floating[0].unit = Rect::new(340., 150., 544., 342.).normalized(canvas);
    *other.label.lock().unwrap() = Some("Shell".into());
    let (prefs, sessions, active) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.sidebar_visible = true;
            v.prefs.preserve_sidebar_width = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.language = Language::English;
            v.prefs.shell_icon = crate::config::ShellIcon::Standard;
            v.prefs.glass = false;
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

    macro_rules! shot {
        ($name:literal) => {{
            wait!(170);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("float-drag-", $name)) })
                .await;
        }};
    }
    macro_rules! pointer {
        ($msg:expr,$x:expr,$y:expr,$held:expr) => {{
            t.send($msg, $x, $y, $held);
            wait!(150);
        }};
    }
    wait!(430);
    if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("float-tip") {
        // Recheck an owned tooltip without replaying all eight resize
        // gestures. Keep the same bottom-right anchor and caption.
        change!(|v: &mut FugueWorkspace, w, cx| {
            *pane.program_name.lock().unwrap() = "Codex".into();
            *pane.cwd.lock().unwrap() = "~".into();
            v.execute_command(AppCommand::MinimizeFloating, w, cx);
        });
        pointer!(WM_MOUSEMOVE, 1172., 765., false);
        wait!(750);
        assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible_title()).as_deref(), Some("Show Codex ~"));
        shot!("tip");
        capture_tip_popup(view, cx, "float-drag-tip").await;
        change!(|v: &mut FugueWorkspace, _, _| {
            *pane.program_name.lock().unwrap() = "pwsh.exe".into();
            *pane.cwd.lock().unwrap() = r"D:\项目\Fugue\clients\windows\编译输出".into();
            v.prefs.language = Language::SimplifiedChinese;
        });
        assert_eq!(inspect!(|v: &FugueWorkspace| v.tips.visible_title()).as_deref(),
            Some(r"显示 PowerShell D:\项目\Fugue\clients\windows\编译输出"));
        shot!("program-long");
        capture_tip_popup(view, cx, "float-drag-program-long").await;
        assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
        view.update_in(cx, |v, _, cx| {
            v.sessions = sessions;
            v.active_session = active;
            v.prefs = prefs;
            v.prefs.save();
            cx.notify();
        }).unwrap();
        return;
    }
    let canvas = Rect::new(0., 0., 1264., 746.);
    let initial = Rect::new(340., 150., 544., 342.);
    macro_rules! geometry {
        ($r:expr,$held:expr) => {{
            inspect!(|v: &FugueWorkspace| {
                let tab = v.active_session().unwrap().active_tab().unwrap();
                assert_eq!(tab.focused_pane, pane.id);
                let r = tab.floating[0].unit.project(canvas, (260., 79.), 1.);
                assert_eq!(r, $r);
                assert_eq!(matches!(v.resizing, Some(ResizeDrag::Layer(_))), $held);
            });
        }};
    }
    pane.fixture_confirm_size();
    other.fixture_confirm_size();
    pane.fixture_output(b"Agent session\r\nAwaiting input");
    other.fixture_output(b"PowerShell\r\nReady");
    grid_requests(&other, &mut second);
    grid_requests(&pane, &mut wire);
    pointer!(WM_MOUSEMOVE, 168., 200., false);
    geometry!(initial, false);
    shot!("idle");
    for (x, y) in [
        (-1, 0),
        (1, 0),
        (0, -1),
        (0, 1),
        (-1, -1),
        (1, 1),
        (-1, 1),
        (1, -1),
    ] {
        let a = 620. + 272. * x as f32;
        let b = 367. + 171. * y as f32;
        pointer!(WM_MOUSEMOVE, a, b, false);
        pointer!(WM_LBUTTONDOWN, a, b, true);
        geometry!(initial, true);
        pointer!(WM_MOUSEMOVE, a + 26., b + 23., true);
        let frame = initial.drag(canvas, (260., 79.), (x, y), 26., 23.);
        geometry!(frame, true);
        if (x, y) == (1, 1) {
            shot!("corner");
        }
        assert!(grid_requests(&pane, &mut wire).is_empty());
        pointer!(WM_LBUTTONUP, a + 48., b + 38., false);
        let frame = initial.drag(canvas, (260., 79.), (x, y), 48., 38.);
        geometry!(frame, false);
        let sent = grid_requests(&pane, &mut wire);
        assert_eq!(sent.len(), 1, "edge {x},{y}");
        pane.fixture_confirm_size();
        if (x, y) == (1, 1) {
            shot!("release");
        }
        change!(|v: &mut FugueWorkspace, _, _| v
            .active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .floating[0]
            .unit = initial.normalized(canvas));
        pane.fixture_confirm_size();
        grid_requests(&pane, &mut wire);
    }
    eprintln!("Float drag all eight directions held the grid, one PTY resize per release");
    pointer!(WM_MOUSEMOVE, 348., 367., false);
    pointer!(WM_LBUTTONDOWN, 348., 367., true);
    pointer!(WM_MOUSEMOVE, 1100., 367., true);
    geometry!(Rect::new(624., 150., 260., 342.), true);
    shot!("minimum");
    pointer!(WM_MOUSEMOVE, 753., 367., true);
    geometry!(Rect::new(624., 150., 260., 342.), true);
    pointer!(WM_LBUTTONUP, 348., 367., false);
    geometry!(initial, false);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    pointer!(WM_MOUSEMOVE, 510., 214., false);
    pointer!(WM_LBUTTONDOWN, 510., 214., true);
    geometry!(initial, true);
    pointer!(WM_MOUSEMOVE, 470., 250., true);
    geometry!(Rect::new(300., 186., 544., 342.), true);
    pointer!(WM_LBUTTONUP, 400., 278., false);
    let moved = Rect::new(230., 214., 544., 342.);
    geometry!(moved, false);
    assert!(grid_requests(&pane, &mut wire).is_empty());
    shot!("moved");
    pointer!(WM_MOUSEMOVE, 782., 450., false);
    pointer!(WM_LBUTTONDOWN, 782., 450., true);
    geometry!(moved, true);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.pane_style = PaneStyle::Compact);
    pointer!(WM_LBUTTONUP, 904., 450., false);
    geometry!(moved, false);
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.pane_style = PaneStyle::Comfortable);
    t.click(370., 277.);
    t.click(370., 277.);
    wait!(350);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v
            .active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .zoomed_pane),
        Some(pane.id)
    );
    shot!("zoom");
    // The floating member now spans the canvas. Its move capsule must
    // start beyond both the native controls and the collapsed sidebar toggle.
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.sidebar_visible = false;
    });
    pointer!(WM_MOUSEMOVE, 125., 26., false);
    assert_ne!(inspect!(|v: &FugueWorkspace| v.pane_drag.handle), Some(pane.id));
    pointer!(WM_MOUSEMOVE, 143., 26., false);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.pane_drag.handle), Some(pane.id));
    t.expect_hit(143., 26., false, cx).await;
    t.expect_hit(780., 26., true, cx).await;
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.sidebar_visible = true;
    });
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx));
    geometry!(moved, false);
    eprintln!(
        "Float drag header moved without resizing, stale release ignored, double click zoomed"
    );
    let (agent, mut third) = TerminalPane::fixture_focus();
    *agent.label.lock().unwrap() = Some("Agent".into());
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        s.panes.insert(agent.id, agent.clone());
        s.active_tab_mut().unwrap().split_at(
            pane.id,
            crate::model::Direction::Down,
            agent.id,
            uuid::Uuid::new_v4(),
        );
    });
    agent.fixture_confirm_size();
    agent.fixture_output(b"Waiting");
    let group_size = grid_requests(&agent, &mut third);
    shot!("group");
    tile_roundtrip::activate(t, cx).await;
    let start = std::time::Instant::now();
    macro_rules! at {
        ($ms:expr) => {
            change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock =
                Some(start + Duration::from_millis($ms)))
        };
    }
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.motion = Motion::Natural;
        v.pane_motion.clock = Some(start);
        v.pane_motion.samples.clear();
    });
    grid_requests(&pane, &mut wire);
    grid_requests(&other, &mut second);
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx));
    at!(70);
    shot!("group-zooming");
    let samples = inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
    assert!(
        samples.iter().any(|(id, r, a, ghost)| *id == agent.id
            && !ghost
            && *a == 1.
            && r.x > 80.
            && r.x < 220.
            && r.w > 700.
            && r.w < 1100.),
        "{samples:?}"
    );
    for sibling in [pane.id, other.id] {
        assert!(samples
            .iter()
            .any(|(id, _, a, ghost)| *id == sibling && *ghost && *a > 0. && *a < 1.));
    }
    assert!(grid_requests(&agent, &mut third).is_empty());
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&agent)));
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx))
        .unwrap();
    agent.expect_input(&mut third, &[b"[B"]);
    at!(700);
    let zoom = grid_requests(&agent, &mut third);
    assert_eq!(zoom.len(), 1);
    assert!(zoom[0].0 > group_size[0].0 && zoom[0].1 > group_size[0].1);
    agent.fixture_confirm_size();
    shot!("group-zoomed");
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx));
    at!(770);
    shot!("group-unzooming");
    assert!(grid_requests(&agent, &mut third).is_empty());
    // The final left edge at 238 is still inside the terminal. Only
    // the presented left edge at 104 may begin a resize.
    pointer!(WM_MOUSEMOVE, 238., 512., false);
    pointer!(WM_LBUTTONDOWN, 238., 512., true);
    assert!(inspect!(|v: &FugueWorkspace| v.resizing.is_none()));
    pointer!(WM_LBUTTONUP, 238., 512., false);
    pointer!(WM_MOUSEMOVE, 104., 512., false);
    pointer!(WM_LBUTTONDOWN, 104., 512., true);
    assert!(inspect!(|v: &FugueWorkspace| v
        .held_floating_motion()
        .is_some()));
    at!(960);
    shot!("group-grip-held");
    pointer!(WM_LBUTTONUP, 104., 512., false);
    assert!(inspect!(|v: &FugueWorkspace| v.resizing.is_none()));
    assert!(grid_requests(&agent, &mut third).is_empty());
    assert!(grid_requests(&pane, &mut wire).is_empty());
    at!(1590);
    assert_eq!(grid_requests(&agent, &mut third), group_size);
    agent.fixture_confirm_size();
    assert!(grid_requests(&pane, &mut wire).is_empty());
    assert!(grid_requests(&other, &mut second).is_empty());
    eprintln!("Floating zoom and restore kept sibling grids, one request each: {group_size:?} -> {zoom:?} -> {group_size:?}");
    // This time take over the returning group's left edge. The right
    // edge stays at its displayed x, including the mouse-up delta.
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx));
    at!(2290);
    assert_eq!(grid_requests(&agent, &mut third), zoom);
    agent.fixture_confirm_size();
    change!(|v: &mut FugueWorkspace, w, cx| v.execute_command(AppCommand::ZoomPane, w, cx));
    at!(2360);
    pointer!(WM_MOUSEMOVE, 104., 512., false);
    pointer!(WM_LBUTTONDOWN, 104., 512., true);
    pointer!(WM_MOUSEMOVE, 136., 512., true);
    let displayed = |v: &FugueWorkspace| {
        let tab = v.active_session().unwrap().active_tab().unwrap();
        assert_eq!(tab.focused_pane, agent.id);
        tab.floating[0].unit.project(canvas, (260., 158.), 1.)
    };
    assert_eq!(inspect!(displayed), Rect::new(128., 89., 932., 578.));
    assert!(grid_requests(&agent, &mut third).is_empty());
    assert!(grid_requests(&pane, &mut wire).is_empty());
    shot!("group-grip-drag");
    pointer!(WM_LBUTTONUP, 152., 512., false);
    assert_eq!(inspect!(displayed), Rect::new(144., 89., 916., 578.));
    assert_eq!(grid_requests(&agent, &mut third).len(), 1);
    assert_eq!(grid_requests(&pane, &mut wire).len(), 1);
    assert!(grid_requests(&other, &mut second).is_empty());
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&agent)));
    agent.fixture_confirm_size();
    pane.fixture_confirm_size();
    shot!("group-grip-release");
    change!(|v: &mut FugueWorkspace, _, _| v
        .active_session_mut()
        .unwrap()
        .active_tab_mut()
        .unwrap()
        .floating[0]
        .unit = moved.normalized(canvas));
    assert_eq!(grid_requests(&agent, &mut third), group_size);
    grid_requests(&pane, &mut wire);
    agent.fixture_confirm_size();
    pane.fixture_confirm_size();
    eprintln!("Floating grip tracked the return, held the painted frame, ignored stale edges and committed the final delta once");
    change!(|v: &mut FugueWorkspace, w, cx| {
        v.prefs.motion = Motion::Snappy;
        v.pane_motion.samples.clear();
        v.execute_command(AppCommand::MinimizeFloating, w, cx)
    });
    at!(2410);
    shot!("minimizing");
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    let outgoing = inspect!(|v: &mut FugueWorkspace| std::mem::take(&mut v.pane_motion.samples));
    for sibling in [pane.id, agent.id] {
        assert!(outgoing
            .iter()
            .any(|(id, _, a, ghost)| *id == sibling && *ghost && *a > 0. && *a < 1.));
    }
    // The final slot extends further left than the entering capsule.
    pointer!(WM_MOUSEMOVE, 1094., 765., false);
    assert!(!inspect!(|v: &FugueWorkspace| v.floating_bar.is_hovered()));
    t.click(1094., 765.);
    wait!(140);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)
        && v.active_session().unwrap().active_tab().unwrap().floating
            [0]
        .minimized));
    pointer!(WM_MOUSEMOVE, 420., 500., false);
    at!(3060);
    change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock = None);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        other.id
    );
    agent.fixture_output(b"\r\nDone");
    shot!("minimized");
    pointer!(WM_MOUSEMOVE, 1172., 765., false);
    shot!("hover");
    assert!(inspect!(|v: &FugueWorkspace| v.floating_bar.is_hovered()));
    wait!(680);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.tips.visible_control(),
        Some(ChromeControl::RestoreFloating(_))
    )));
    shot!("tip");
    capture_tip_popup(view, cx, "float-drag-tip").await;
    // ProgramIconStack follows the first member in the tab's icon order,
    // not necessarily the pane that will regain keyboard focus on restore.
    let representative = inspect!(|v: &FugueWorkspace| {
        let session = v.active_session().unwrap();
        let tab = session.active_tab().unwrap();
        let members = tab.floating[0].layout.pane_ids();
        let id = tab
            .icon_panes(5)
            .into_iter()
            .find(|id| members.contains(id))
            .unwrap_or(members[0]);
        session.panes[&id].clone()
    });
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tips.visible_title()).as_deref(),
        Some("Show Codex ~")
    );
    let long = r"D:\项目\Fugue\clients\windows\编译输出";
    change!(|v: &mut FugueWorkspace, _, _| {
        *representative.program_name.lock().unwrap() = "pwsh.exe".into();
        *representative.cwd.lock().unwrap() = long.into();
        v.prefs.language = Language::SimplifiedChinese;
    });
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tips.visible_title()),
        Some(format!("显示 PowerShell {long}"))
    );
    shot!("program-long");
    capture_tip_popup(view, cx, "float-drag-program-long").await;
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.shell_icon = crate::config::ShellIcon::Accent);
    shot!("program-accent");
    change!(|v: &mut FugueWorkspace, _, _| v.prefs.shell_icon = crate::config::ShellIcon::Theme);
    shot!("program-theme");
    change!(|v: &mut FugueWorkspace, _, _| {
        *representative.program_name.lock().unwrap() = "claude.exe".into();
        representative.cwd.lock().unwrap().clear();
        v.prefs.language = Language::English;
    });
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tips.visible_title()).as_deref(),
        Some("Show Claude Code")
    );
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    shot!("program-empty");
    change!(|v: &mut FugueWorkspace, _, _| {
        *representative.program_name.lock().unwrap() = "Codex".into();
        *representative.cwd.lock().unwrap() = "~".into();
        v.prefs.shell_icon = crate::config::ShellIcon::Standard;
    });
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.tips.visible_title()).as_deref(),
        Some("Show Codex ~")
    );
    eprintln!("Floating program changes updated the icon, caption, live shortcut tip and language without moving focus");
    tile_roundtrip::leave_window(t);
    wait!(240);
    assert!(inspect!(
        |v: &FugueWorkspace| !v.floating_bar.is_hovered() && v.tips.visible_control().is_none()
    ));
    shot!("left-window");
    // Neither a transparent corner nor a second button can restore the group.
    pointer!(WM_MOUSEMOVE, 1086., 752., false);
    wait!(740);
    shot!("transparent");
    assert!(inspect!(
        |v: &FugueWorkspace| !v.floating_bar.is_hovered() && v.tips.visible_control().is_none()
    ));
    t.click(1086., 752.);
    wait!(150);
    pointer!(WM_MOUSEMOVE, 1172., 765., false);
    assert!(inspect!(
        |v: &FugueWorkspace| v.floating_bar.is_hovered() && v.terminal_focus.owns(&other)
    ));
    pointer!(WM_LBUTTONDOWN, 1172., 765., true);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP,
        };
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(
                unsafe { PostMessageW(t.hwnd as _, msg, flags, t.position(1172., 765.)) },
                0
            );
        }
    }
    wait!(120);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.chrome_press,
        Some(ChromeControl::RestoreFloating(_))
    ) && v
        .terminal_focus
        .owns(&other)));
    shot!("held");
    pointer!(WM_MOUSEMOVE, 930., 765., true);
    shot!("held-out");
    pointer!(WM_MOUSEMOVE, 1172., 765., true);
    shot!("held-return");
    assert!(inspect!(
        |v: &FugueWorkspace| v.terminal_focus.owns(&other) && v.tips.visible_control().is_none()
    ));
    pointer!(WM_MOUSEMOVE, 930., 765., true);
    pointer!(WM_LBUTTONUP, 930., 765., false);
    assert!(inspect!(
        |v: &FugueWorkspace| v.chrome_press.is_none() && v.terminal_focus.owns(&other)
    ));
    pointer!(WM_MOUSEMOVE, 1172., 765., false);
    let restore_start = std::time::Instant::now();
    change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock = Some(restore_start));
    t.click(1172., 765.);
    wait!(150);
    change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock =
        Some(restore_start + Duration::from_millis(50)));
    shot!("restoring");
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&agent)));
    change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock = None);
    wait!(300);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        agent.id
    );
    assert!(grid_requests(&agent, &mut third).is_empty());
    shot!("restored");
    // Each pane owns its editor. A background minimize must preserve a
    // partial selection, while restoring a group explicitly selects all.
    let _ = pane.take_inputs(&mut wire);
    let _ = other.take_inputs(&mut second);
    let _ = agent.take_inputs(&mut third);
    change!(|v: &mut FugueWorkspace, w: &mut gpui::Window, cx: &mut gpui::Context<FugueWorkspace>| {
        v.prefs.motion = Motion::Off;
        v.open_find(agent.id, w);
        v.replace_text_in_range(None, "waiting-测", w, cx);
        v.execute_command(AppCommand::MinimizeFloating, w, cx);
        assert_eq!(v.focused_pane().unwrap().id, other.id);
        v.open_find(other.id, w);
        v.replace_text_in_range(None, "shell-测", w, cx);
        v.palette_query.move_key("shell-测", "left", false, true);
    });
    for minimized in [false, true] {
        change!(|v: &mut FugueWorkspace, w: &mut gpui::Window, cx: &mut gpui::Context<FugueWorkspace>| {
            v.execute_command(AppCommand::MinimizeAllFloating, w, cx);
            let tab = v.active_session().unwrap().active_tab().unwrap();
            assert_eq!(tab.floating[0].minimized, minimized);
            assert_eq!(tab.focused_pane, other.id);
            let ActiveOverlay::Find { pane: id, query } = &v.overlay else { panic!("Lost docked Find") };
            assert_eq!((*id, query.as_str()), (other.id, "shell-测"));
            assert_eq!(v.palette_query.selected(query), 6..9);
            assert!(v.palette_query.platform_selection(query).reversed);
        });
    }
    shot!("find-minimized");
    t.click(1172., 765.);
    wait!(220);
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { pane: id, query } if *id == agent.id && query == "waiting-测"
            && v.palette_query.selected(query) == (0..query.len()))));
    shot!("find-restored");
    change!(|v: &mut FugueWorkspace, w: &mut gpui::Window, cx: &mut gpui::Context<FugueWorkspace>| {
        v.replace_text_in_range(None, "恢复", w, cx);
        assert!(matches!(&v.overlay, ActiveOverlay::Find {pane: id, query}
            if *id == agent.id && query == "恢复"));
        v.open_find(pane.id, w);
        v.replace_text_in_range(None, "edge", w, cx);
        v.open_find(other.id, w);
    });
    // The left resize grip belongs to the first member when the group
    // is inactive. A click without motion must not resize the terminals.
    pointer!(WM_MOUSEMOVE, 238., 414., false);
    pointer!(WM_LBUTTONDOWN, 238., 414., true);
    assert!(inspect!(|v: &FugueWorkspace| v.resizing.is_some()));
    pointer!(WM_LBUTTONUP, 238., 414., false);
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find { pane: id, query } if *id == pane.id && query == "edge"
            && v.palette_query.selected(query) == (0..4))));
    shot!("find-edge");
    pane.expect_input(&mut wire, &[]);
    other.expect_input(&mut second, &[]);
    agent.expect_input(&mut third, &[]);
    eprintln!("Floating Find: reverse selection, restore, Chinese replacement and grip focus passed without PTY input");
    change!(|v: &mut FugueWorkspace, w: &mut gpui::Window, cx: &mut gpui::Context<FugueWorkspace>| {
        for id in [agent.id, other.id, pane.id] { v.close_find(id); }
        v.focus_header(agent.id, w);
        v.prefs.motion = Motion::Off;
        v.prefs.dark_mode = true;
        v.prefs.pane_style = PaneStyle::Compact;
        v.execute_command(AppCommand::MinimizeFloating, w, cx);
    });
    pointer!(WM_MOUSEMOVE, 340., 500., false);
    shot!("dark");
    t.click(1180., 773.);
    wait!(290);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.focused_pane().unwrap().id),
        agent.id
    );
    shot!("dark-restored");
    // Add a second group. The departing right capsule must release its
    // slot immediately, while the first group stays minimized.
    let (extra, _fourth) = TerminalPane::fixture_focus();
    *extra.program_name.lock().unwrap() = "PowerShell".into();
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        s.panes.insert(extra.id, extra.clone());
        let tab = s.active_tab_mut().unwrap();
        tab.split_at(
            other.id,
            crate::model::Direction::Right,
            extra.id,
            uuid::Uuid::new_v4(),
        );
        assert!(tab.toggle_float(canvas, 8., 12.));
        tab.floating[1].unit = Rect::new(440., 94., 520., 320.).normalized(canvas);
    });
    macro_rules! shortcut {
        ($key:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx))
                .unwrap();
            wait!(230);
        }};
    }
    pointer!(WM_MOUSEMOVE, 350., 460., false);
    shortcut!("ctrl-alt-shift-enter");
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)
        && v.active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .floating
            .iter()
            .all(|l| l.minimized)));
    shot!("two");
    pointer!(WM_LBUTTONDOWN, 970., 773., true);
    pointer!(WM_MOUSEMOVE, 1180., 773., true);
    pointer!(WM_LBUTTONUP, 1180., 773., false);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    // Returning to the original tab before mouse up must not resurrect
    // an old press, even when the exact same group is under the pointer.
    let (temporary, _fifth) = TerminalPane::fixture_focus();
    let original = inspect!(|v: &FugueWorkspace| v.active_session().unwrap().selected_tab);
    pointer!(WM_LBUTTONDOWN, 1180., 773., true);
    assert!(inspect!(|v: &FugueWorkspace| matches!(
        v.chrome_press,
        Some(ChromeControl::RestoreFloating(_))
    )));
    change!(|v: &mut FugueWorkspace, _, _| {
        let session = v.active_session_mut().unwrap();
        let tab = crate::model::TabModel::single(temporary.id);
        session.panes.insert(temporary.id, temporary.clone());
        session.selected_tab = tab.id;
        session.tabs.push(tab);
    });
    assert!(inspect!(
        |v: &FugueWorkspace| v.chrome_press.is_none() && v.terminal_focus.owns(&temporary)
    ));
    change!(|v: &mut FugueWorkspace, _, _| {
        let s = v.active_session_mut().unwrap();
        s.selected_tab = original;
        s.tabs.pop();
        s.panes.remove(&temporary.id);
    });
    pointer!(WM_LBUTTONUP, 1180., 773., false);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)
        && v.active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .floating
            .iter()
            .all(|l| l.minimized)));
    shot!("tab-return");
    eprintln!("Floating capsule bounds, corner dwell, press return and tab interruption passed");
    let slide = std::time::Instant::now();
    change!(|v: &mut FugueWorkspace, _, _| {
        v.prefs.motion = Motion::Snappy;
        v.pane_motion.clock = Some(slide);
    });
    t.click(1180., 773.);
    wait!(170);
    pointer!(WM_MOUSEMOVE, 350., 460., false);
    change!(|v: &mut FugueWorkspace, _, _| v.pane_motion.clock =
        Some(slide + Duration::from_millis(50)));
    shot!("sliding");
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&extra)));
    change!(|v: &mut FugueWorkspace, _, _| {
        v.pane_motion.clock = None;
        v.prefs.motion = Motion::Off;
    });
    shot!("remaining");
    shortcut!("ctrl-alt-m");
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&other)));
    shortcut!("ctrl-alt-shift-enter");
    assert!(inspect!(|v: &FugueWorkspace| {
        let layers = &v.active_session().unwrap().active_tab().unwrap().floating;
        v.terminal_focus.owns(&other) && layers[0].minimized && !layers[1].minimized
    }));
    t.click(1180., 773.);
    wait!(240);
    assert!(inspect!(|v: &FugueWorkspace| v.terminal_focus.owns(&agent)));
    eprintln!("Floating restore: tip, exit, corners, mixed buttons, drag-out, multi-group motion and keyboard focus passed");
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
