//! Act on a non-selected sidebar session with the actual context menu.
use super::*;
use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    macro_rules! wait {
        ($ms:literal) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let hwnd = target.hwnd;
    macro_rules! shot {
        ($name:literal) => {{
            wait!(310);
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("close-background-", $name)) })
                .await;
        }};
    }
    macro_rules! key {
        ($k:literal) => {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap()
        };
    }
    let (p, _wire) = TerminalPane::fixture_focus();
    *p.program_name.lock().unwrap() = "codex.exe".into();
    let mut activity = BlockActivity::idle(0);
    activity.phase = Phase::Working;
    *p.activity.lock().unwrap() = Some(activity);
    p.fixture_output(b"Background review in progress");
    let mut bg = SessionModel::local_with_pane("Review".into(), p.clone()).unwrap();
    bg.tabs[0].label = Some("Agent".into());
    let id = bg.id;
    let (prefs, active, terminal) = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.sessions.push(bg);
            w.activate_window();
            v.focus_handle.focus(w);
            cx.notify();
            (prefs, v.active_session, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(520);
    macro_rules! ask {
        () => {{
            let center = view
                .update_in(cx, |v, _, _| v.close_anchors.frame(id).unwrap().center())
                .unwrap();
            for msg in [WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_RBUTTONUP] {
                target.send(msg, 60., center.y.into(), false);
            }
            wait!(180);
            key!("end");
            wait!(100);
            key!("enter");
            wait!(300);
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.active_session, active);
                assert_eq!(
                    v.close_prompt.as_ref().expect("missing confirmation").scope,
                    CloseScope::Session(id)
                );
            })
            .unwrap();
        }};
    }
    ask!();
    shot!("prompt");
    macro_rules! protected {
        () => {{
            wait!(160);
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.active_session, active);
                assert!(v.sessions.iter().any(|s| s.id == id));
                assert_eq!(
                    v.close_prompt.as_ref().unwrap().scope,
                    CloseScope::Session(id)
                );
            })
            .unwrap();
        }};
    }
    // Both transparent corners and mismatched buttons must be inert.
    for (start, end) in [((132., 207.), (183., 218.)), ((183., 218.), (132., 207.))] {
        target.send(WM_MOUSEMOVE, start.0, start.1, false);
        target.send(WM_LBUTTONDOWN, start.0, start.1, true);
        target.send(WM_MOUSEMOVE, end.0, end.1, true);
        target.send(WM_LBUTTONUP, end.0, end.1, false);
        protected!();
    }
    target.send(WM_MOUSEMOVE, 183., 218., false);
    target.send(WM_LBUTTONDOWN, 183., 218., true);
    wait!(120);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{WM_MBUTTONDOWN, WM_MBUTTONUP};
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(
                unsafe { PostMessageW(hwnd as _, msg, flags, target.position(183., 218.)) },
                0
            );
        }
    }
    protected!();
    shot!("chord");
    target.send(WM_MOUSEMOVE, 70., 218., true);
    shot!("outside");
    target.send(WM_LBUTTONUP, 70., 218., false);
    protected!();
    target.send(WM_LBUTTONDOWN, 70., 218., true);
    shot!("cancel");
    target.send(WM_MOUSEMOVE, 183., 218., true);
    target.send(WM_LBUTTONUP, 183., 218., false);
    protected!();
    eprintln!("Close confirmation ignored transparent corners, middle release and crossed buttons");
    // The primary release is still inside the destructive button, but
    // Windows cancelled the gesture. Queue both without a frame between.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE;
        target.send(WM_MOUSEMOVE, 183., 218., false);
        target.send(WM_LBUTTONDOWN, 183., 218., true);
        wait!(80);
        target.send(WM_MOUSEMOVE, 70., 218., true);
        target.send(WM_MOUSEMOVE, 183., 218., true);
        assert_ne!(unsafe { PostMessageW(hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.send(WM_LBUTTONUP, 183., 218., false);
        protected!();
    }
    target.click(650., 480.);
    wait!(180);
    view.update_in(cx, |v, _, _| {
        assert!(v.close_prompt.is_none());
        assert_eq!(v.active_session, active);
        assert!(v.sessions.iter().any(|s| s.id == id));
    })
    .unwrap();
    ask!();
    // Exercise IME composition and commit while a transient prompt owns input.
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "预编辑", None, w, cx);
        v.replace_text_in_range(None, "echo must-not-reach-shell", w, cx);
        assert!(v.ime_preedit.is_none());
    })
    .unwrap();
    target.click(70., 218.);
    wait!(220);
    view.update_in(cx, |v, _, _| {
        assert!(v.close_prompt.is_none());
        assert_eq!(v.active_session, active);
        assert!(v.sessions.iter().any(|s| s.id == id));
    })
    .unwrap();
    assert_eq!(terminal.search("must-not-reach-shell").total(), 0);

    // No visible session label or tab row. The question sits just above
    // the bottom 44 points, with the arrow pointing down.
    let viewport = view
        .update_in(cx, |v, w, cx| {
            v.prefs.sidebar_visible = false;
            v.request_close(CloseScope::Session(id), w, cx);
            w.viewport_size()
        })
        .unwrap();
    wait!(300);
    let mid = f32::from(viewport.width) * 0.5;
    let question = f32::from(viewport.height) - 130.;
    target.click(mid, question);
    protected!();
    target.right_click(mid, question);
    protected!();
    target.right_click(mid, 120.);
    wait!(220);
    view.update_in(cx, |v, _, cx| {
        assert!(v.close_prompt.is_none());
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, active);
        assert!(v.sessions.iter().any(|s| s.id == id));
        v.prefs.sidebar_visible = true;
        cx.notify();
    })
    .unwrap();
    wait!(300);
    ask!();
    target.expect_hit(165., 185., false, cx).await;
    shot!("arrow");
    target.send(WM_LBUTTONDOWN, 165., 185., true);
    shot!("arrow-held");
    target.send(WM_MOUSEMOVE, 183., 218., true);
    target.send(WM_LBUTTONUP, 183., 218., false);
    protected!();
    target.click(165., 185.);
    wait!(250);
    view.update_in(cx, |v, w, _| {
        assert_eq!(v.active_session, id);
        assert!(v.focus_handle.is_focused(w));
        assert!(Arc::ptr_eq(&p, &v.focused_pane().unwrap()));
        assert!(v.close_prompt.is_none());
    })
    .unwrap();
    shot!("go");
    view.update_in(cx, |v, _, cx| {
        v.active_session = active;
        cx.notify();
    })
    .unwrap();
    wait!(320);
    // Scroll-free sidebar with the same background tab near the lower edge.
    let mut wires = vec![];
    let tab = view
        .update_in(cx, |v, _, cx| {
            let bg = v.sessions.pop().unwrap();
            let tab = bg.selected_tab;
            for i in 0..9 {
                let (stub, wire) = TerminalPane::fixture_focus();
                wires.push(wire);
                let mut session =
                    SessionModel::local_with_pane(format!("Project {}", i + 1), stub).unwrap();
                session.tabs[0].label = Some("Editor".into());
                v.sessions.push(session);
            }
            v.sessions.push(bg);
            cx.notify();
            tab
        })
        .unwrap();
    wait!(520);
    let button = view
        .update_in(cx, |v, _, _| v.close_controls.frame(tab).unwrap().center())
        .unwrap();
    let (x, y) = (f32::from(button.x), f32::from(button.y));
    assert!(
        y > 680. && y < 775.,
        "expected last tab near lower edge at {x},{y}"
    );
    target.expect_hit(x, y, false, cx).await;
    wait!(130);
    target.click(x, y);
    wait!(330);
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.close_prompt.as_ref().expect("tab X").scope,
            CloseScope::Tab(tab)
        );
        assert_eq!(v.active_session, active);
    })
    .unwrap();
    shot!("bottom");
    view.update_in(cx, |v, _, _| v.prefs.motion = Motion::Natural)
        .unwrap();
    key!("escape");
    view.update_in(cx, |v, _, cx| {
        assert!(v.close_prompt.is_none());
        v.closing_prompt.as_mut().unwrap().elapsed = Some(0.03);
        cx.notify();
    })
    .unwrap();
    shot!("fading");
    view.update_in(cx, |v, w, cx| {
        assert!(v.terminal_is_target(w));
        assert!(v.closing_prompt.is_some());
        v.prefs.motion = Motion::Off;
        cx.notify();
    })
    .unwrap();
    wait!(150);
    view.update_in(cx, |v, _, cx| {
        assert!(v.closing_prompt.is_none());
        eprintln!(
            "Close popover fading at 30 ms returned terminal focus and stopped with motion off"
        );
        v.sessions.retain(|s| s.id == id || s.id == active);
        cx.notify()
    })
    .unwrap();
    wait!(400);
    ask!();
    target.expect_hit(183., 218., false, cx).await;
    target.send(WM_LBUTTONDOWN, 183., 218., true);
    wait!(100);
    target.send(WM_MOUSEMOVE, 70., 218., true);
    wait!(110);
    target.send(WM_MOUSEMOVE, 183., 218., true);
    shot!("pressed");
    target.send(WM_LBUTTONUP, 183., 218., false);
    wait!(350);
    view.update_in(cx, |v, w, cx| {
        assert!(v.close_prompt.is_none());
        assert!(!v.sessions.iter().any(|s| s.id == id));
        assert_eq!(v.active_session, active);
        assert!(Arc::ptr_eq(&terminal, &v.focused_pane().unwrap()));
        assert!(v.focus_handle.is_focused(w));
        v.replace_text_in_range(None, "echo retained-$((7*8))", w, cx);
    })
    .unwrap();
    key!("enter");
    for _ in 0..60 {
        if terminal.search("retained-56").total() > 0 {
            break;
        }
        wait!(85);
    }
    assert!(terminal.search("retained-56").total() > 0);
    shot!("closed");
    // An idle session should take the same path without a confirmation.
    let idle = view
        .update_in(cx, |v, _, cx| {
            let (stub, wire) = TerminalPane::fixture_focus();
            wires.push(wire);
            let s = SessionModel::local_with_pane("Idle".into(), stub).unwrap();
            let idle = s.id;
            v.sessions.push(s);
            cx.notify();
            idle
        })
        .unwrap();
    wait!(270);
    view.update_in(cx, |v, w, cx| {
        v.apply_session_menu(idle, session_header::Command::Close, w, cx);
        assert!(v.close_prompt.is_none());
        assert!(!v.sessions.iter().any(|s| s.id == idle));
        assert_eq!(active, v.active_session);
        assert!(Arc::ptr_eq(&terminal, &v.focused_pane().unwrap()));
    })
    .unwrap();
    eprintln!(
        "Background close tested outside click, IME, Cancel, Go, bottom tab X, Escape, press, release and idle close"
    );
    eprintln!(
        "Background close preserved the active PTY, cancellation and Go to Codex returned keyboard focus"
    );
    // A pre-activity.v1 server only supplies process records. An error in
    // the same pane does not make the running worker safe to close.
    let (worker, _worker_wire) = TerminalPane::fixture_focus();
    let (neighbor, _neighbor_wire) = TerminalPane::fixture_focus();
    let records = [("tests", 4), ("build", 1)].map(|(name, state)| {
        (name.to_string(), fugue_protocol::ProgramStatusRecord {
            id: name.to_string(), state, seen: true, app: String::new(),
            message: String::new(), title: String::new(), progress: -1, kind: 0, updated_at_ms: 0,
        })
    });
    *worker.reports.lock().unwrap() = Some(records.into());
    *worker.activity.lock().unwrap() = None;
    let mut split = SessionModel::local_with_pane("Build".into(), worker.clone()).unwrap();
    let split_id = split.id;
    split.panes.insert(neighbor.id, neighbor.clone());
    split.tabs[0].split_at(
        worker.id,
        crate::model::Direction::Right,
        neighbor.id,
        uuid::Uuid::new_v4(),
    );
    split.tabs[0].focus(worker.id);
    split.tabs[0].zoomed_pane = Some(worker.id);
    view.update_in(cx, |v, w, cx| {
        let previous_tab = v.active_session().unwrap().selected_tab;
        v.sessions.push(split);
        v.request_close(CloseScope::Session(split_id), w, cx);
        assert_eq!(v.close_prompt.as_ref().unwrap().scope, CloseScope::Session(split_id));
        v.go_to_busy(0, w, cx);
        assert!(v.close_prompt.is_none());
        assert_eq!(v.active_session, split_id);
        assert_eq!(v.focused_pane().unwrap().id, worker.id);
        assert_eq!(v.active_session().unwrap().active_tab().unwrap().zoomed_pane, None);
        v.activate_sidebar_tab(active, previous_tab);
        v.sessions.retain(|s| s.id != split_id);
        v.focus_navigation_target(w);
        cx.notify();
    }).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.prefs = prefs;
        cx.notify();
    })
    .unwrap();
}
