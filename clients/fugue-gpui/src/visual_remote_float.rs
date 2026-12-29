//! The last two tabs of the path fixture are clean, single-pane terminals.
use super::*;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    main: LightTarget,
    client: &Arc<FugueClient>,
    session_id: &str,
    directory: &std::path::Path,
) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = main.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! check {
        ($condition:expr) => {
            view.update_in(cx, |v, _, _| ($condition)(v)).unwrap()
        };
    }
    macro_rules! until {
        ($label:literal, $condition:expr) => {{
            let mut ok = false;
            for _ in 0..110 {
                if check!($condition) {
                    ok = true;
                    break;
                }
                wait!(50);
            }
            assert!(ok, $label);
        }};
    }
    let command = |cx: &mut gpui::AsyncWindowContext, action| {
        view.update_in(cx, |v, w, cx| v.execute_command(action, w, cx))
            .unwrap();
    };
    let key = |cx: &mut gpui::AsyncWindowContext, key: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
            .unwrap();
    };
    let snapshot = || {
        client
            .fetch_state()
            .unwrap()
            .sessions
            .into_iter()
            .find(|s| s.session_id == session_id)
            .unwrap()
    };
    let verify_window = |cx: &mut gpui::AsyncWindowContext, index: usize| {
        let state = snapshot();
        let window = &state.windows[index];
        view.update_in(cx, |v, _, _| {
            let tab = &v.active_session().unwrap().tabs[index];
            assert_eq!(tab.server_window_id.as_ref(), Some(&window.window_id));
            assert_eq!(tab.layout.to_protocol(), window.layout);
            assert_eq!(
                tab.floating,
                window
                    .floating
                    .iter()
                    .map(crate::floating::Layer::from_snapshot)
                    .collect::<Vec<_>>()
            );
            assert_eq!(
                crate::floating::block(tab.focused_pane),
                window.focused_block_id
            );
        })
        .unwrap();
    };

    // Exercise the structure refresh path while the server has the transient
    // split. The local view should never render this split as two tiled panes.
    key(cx, "ctrl-tab");
    key(cx, "ctrl-tab");
    wait!(380);
    let (release, hold) = tokio::sync::oneshot::channel();
    let source = view
        .update_in(cx, |v, _, _| {
            v.tab_launches.hold = Some(hold);
            let s = v.active_session().unwrap();
            assert_eq!(s.selected_tab, s.tabs[2].id);
            s.tabs[2].focused_pane
        })
        .unwrap();
    command(cx, AppCommand::NewFloatingPane);
    for _ in 0..80 {
        wait!(50);
        if snapshot().windows[2].blocks.len() == 2 {
            break;
        }
    }
    let split = snapshot();
    assert_eq!(split.windows[2].blocks.len(), 2);
    assert!(split.windows[2].floating.is_empty());
    view.update_in(cx, |v, _, cx| {
        assert!(v.tab_launches.placing_layer(v.active_session));
        v.structures.reattach(client, session_id, &v.sessions);
        cx.notify();
    })
    .unwrap();
    wait!(380);
    check!(|v: &FugueWorkspace| {
        assert_eq!(v.active_session().unwrap().tabs[2].pane_ids(), [source]);
    });
    key(cx, "ctrl-tab");
    let fourth = check!(|v: &FugueWorkspace| v.focused_pane().unwrap());
    release.send(()).unwrap();
    until!(
        "floating terminal on the original tab",
        |v: &FugueWorkspace| v.active_session().unwrap().tabs[2].floating.len() == 1
    );
    wait!(680);
    check!(|v: &FugueWorkspace| {
        let s = v.active_session().unwrap();
        let other = &s.tabs[2];
        assert_eq!(s.selected_tab, s.tabs[3].id);
        assert!(v.terminal_focus.owns(&fourth));
        assert_eq!(other.layout.pane_ids(), [source]);
        assert_eq!(other.focused_pane, source);
        let added = other.floating[0].layout.pane_ids()[0];
        assert_eq!(
            std::path::Path::new(&*s.panes[&added].cwd.lock().unwrap()),
            directory
        );
        assert!(v.float_motion.is_none());
    });
    verify_window(cx, 2);
    verify_window(cx, 3);

    // Sample the real transition at a fixed frame, then restore normal time.
    let start = std::time::Instant::now();
    if !crate::config::reduce_motion() {
        view.update_in(cx, |v, _, _| {
            v.pane_motion.clock = Some(start);
            v.pane_motion.samples.clear();
        })
        .unwrap();
    }
    command(cx, AppCommand::NewFloatingPane);
    until!("new foreground layer", |v: &FugueWorkspace| v
        .active_session()
        .unwrap()
        .tabs[3]
        .floating
        .len()
        == 1);
    let layer = check!(|v: &FugueWorkspace| v.focused_pane().unwrap());
    assert_ne!(layer.id, fourth.id);
    if !crate::config::reduce_motion() {
        wait!(140);
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = Some(start + Duration::from_millis(70));
            cx.notify();
        })
        .unwrap();
        wait!(230);
        check!(|v: &FugueWorkspace| {
            assert!(v
                .pane_motion
                .samples
                .iter()
                .any(|(id, _, alpha, ghost)| *id == layer.id
                    && !ghost
                    && *alpha > 0.3
                    && *alpha < 0.6));
        });
        shot!("remote-float-enter");
        view.update_in(cx, |v, _, cx| {
            v.pane_motion.clock = None;
            cx.notify();
        })
        .unwrap();
    }
    wait!(740);
    verify_window(cx, 3);
    shot!("remote-float");
    key(cx, "ctrl-alt-m");
    wait!(760);
    check!(|v: &FugueWorkspace| {
        assert!(v.terminal_focus.owns(&fourth));
        assert!(v.active_session().unwrap().tabs[3].floating[0].minimized);
    });
    verify_window(cx, 3);
    shot!("remote-float-minimized");
    main.click(1172., 765.);
    until!(
        "restore capsule returned keyboard focus",
        |v: &FugueWorkspace| v.terminal_focus.owns(&layer)
    );
    wait!(630);
    verify_window(cx, 3);
    shot!("remote-float-restored");

    // macOS splits inside the layer then docks just the new pane.
    command(cx, AppCommand::NewFloatingPane);
    until!(
        "new terminal docked beside original",
        |v: &FugueWorkspace| v.active_session().unwrap().tabs[3].layout.pane_ids().len() == 2
    );
    wait!(720);
    check!(|v: &FugueWorkspace| {
        let t = &v.active_session().unwrap().tabs[3];
        assert_eq!(t.floating.len(), 1);
        assert_eq!(t.floating[0].layout.pane_ids(), [layer.id]);
        assert_eq!(t.layout.pane_ids(), [fourth.id, t.focused_pane]);
    });
    verify_window(cx, 3);
    shot!("remote-float-docked");

    // Close one tiled pane, then close the whole tab while the other
    // terminal is minimized. Peers must see one window removal.
    let mut notifications = client.subscribe_events();
    let window_id = snapshot().windows[3].window_id.clone();
    let close = |cx: &mut gpui::AsyncWindowContext, stroke| {
        key(cx, stroke);
        view.update_in(cx, |v, w, cx| {
            if v.close_prompt.is_some() {
                v.confirm_close(w, cx);
            }
        })
        .unwrap();
    };
    close(cx, "ctrl-w");
    wait!(700);
    check!(|v: &FugueWorkspace| {
        let t = &v.active_session().unwrap().tabs[3];
        assert_eq!(t.layout.pane_ids(), [fourth.id]);
        assert_eq!(t.floating[0].layout.pane_ids(), [layer.id]);
        assert!(v.terminal_focus.owns(&fourth));
    });
    verify_window(cx, 3);
    key(cx, "ctrl-alt-m");
    wait!(680);
    assert!(snapshot().windows[3].floating[0].minimized);
    close(cx, "ctrl-alt-w");
    wait!(680);
    let mut closed = Vec::new();
    for _ in 0..50 {
        while let Ok(ClientNotification::Event(event)) = notifications.try_recv() {
            if event.window_id.as_ref() == Some(&window_id)
                && matches!(event.event.as_str(), "block.closed" | "window.closed")
            {
                closed.push(event.event);
            }
        }
        if closed.len() >= 2 {
            break;
        }
        wait!(60);
    }
    assert_eq!(closed, ["block.closed", "window.closed"]);
    let after = snapshot();
    assert_eq!(after.windows.len(), 3);
    assert!(!after.windows.iter().any(|w| w.window_id == window_id));
    check!(|v: &FugueWorkspace| {
        let s = v.active_session().unwrap();
        assert_eq!(s.tabs.len(), 3);
        assert_eq!(s.selected_tab, s.tabs[2].id);
        assert_eq!(v.focused_pane().unwrap().id, source);
        assert!(!s.panes.contains_key(&layer.id) && !s.panes.contains_key(&fourth.id));
    });
    verify_window(cx, 2);
    shot!("remote-float-closed");
    eprintln!("Ctrl+W closed one block. Ctrl+Alt+W closed the remaining tiled and minimized terminals in one window.closed event.");
    eprintln!("Floating launch, delayed snapshot, tab switch, layer motion, minimize, capsule restore and docking matched the server");
}
