//! Boot the real client five times in the same disposable profile.
use super::*;
use gpui::WindowHandle;

fn handles(cx: &App) -> Vec<WindowHandle<FugueWorkspace>> {
    cx.windows()
        .into_iter()
        .filter_map(|w| w.downcast::<FugueWorkspace>())
        .collect()
}

fn saved() -> Snapshot {
    serde_json::from_slice(&std::fs::read(file()).unwrap()).unwrap()
}

fn server_roundtrip(mut snapshot: Snapshot) -> anyhow::Result<()> {
    diagnostics::with_test_server(move |client| {
        let mut restored = vec![];
        let n = snapshot.recover(&mut restored, Some(client));
        anyhow::ensure!(n == 2, "Only {n} sessions were restored");
        let state = client.fetch_state()?;
        anyhow::ensure!(state.sessions.len() == 2);
        let first = &restored[0];
        anyhow::ensure!(first.tabs.len() == 2 && first.panes.len() == 4);
        anyhow::ensure!(first.tabs[0].floating[0].minimized);
        anyhow::ensure!(first.tabs[0].label.as_deref() == Some("Editor"));
        let durable = first.server_session_id.clone();
        anyhow::ensure!(snapshot.sessions[0].server == durable);
        anyhow::ensure!(
            first.panes[&first.tabs[0].focused_pane]
                .label
                .lock()
                .unwrap()
                .as_deref()
                == Some("Build")
        );
        anyhow::ensure!(
            Path::new(&*first.panes[&first.tabs[1].focused_pane].cwd.lock().unwrap())
                .ends_with("工程 demo")
        );
        snapshot.windows[0].selected = vec![(first.id, first.tabs[1].id)];
        restored.clear();
        LaunchArgs::default().attach_sessions(client, &mut restored, true)?;
        restored.reverse();
        anyhow::ensure!(snapshot.recover(&mut restored, Some(client)) == 2);
        anyhow::ensure!(restored[0].server_session_id == durable);
        anyhow::ensure!(
            client.fetch_state()?.sessions.len() == 2,
            "Reconnect duplicated a server session"
        );
        Ok(())
    })
}

pub(in crate::workspace_view) fn exercise(cx: &mut App) {
    let mode = std::env::var("FUGUE_GPUI_RESTORE_TEST").unwrap();
    cx.spawn(async move |cx| run(mode, cx).await).detach();
}

async fn run(mode: String, cx: &mut gpui::AsyncApp) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    wait!(1200);
    let primary = cx.update(|cx| desktop::workspace(cx).unwrap()).unwrap();
    let marker = file().with_file_name(format!("restore-{mode}.txt"));
    if mode == "separate" {
        primary
            .update(cx, |v, w, cx| {
                assert!(!v.prefs.restore_sessions_on_launch);
                v.execute_command(AppCommand::ToggleRestoreSessions, w, cx);
                let s = v.active_session_mut().unwrap();
                s.name = "Development".into();
                s.tabs[0].label = Some("Source".into());
                s.new_tab().unwrap();
                s.active_tab_mut().unwrap().label = Some("Moved".into());
                let id = s.selected_tab;
                v.present_tab(id, w, cx);
            })
            .unwrap();
        wait!(850);
        let other = cx
            .update(|cx| {
                handles(cx)
                    .into_iter()
                    .find(|w| w.window_id() != primary.window_id())
                    .unwrap()
            })
            .unwrap();
        other
            .update(cx, |v, w, cx| {
                assert_eq!(v.sessions.len(), 1);
                assert_eq!(v.sessions[0].tabs.len(), 1);
                assert_eq!(v.sessions[0].name, "Development");
                v.open_replica(w, cx);
            })
            .unwrap();
        wait!(4000);
        let state = saved();
        assert_eq!((state.windows.len(), state.sessions.len()), (3, 2));
        assert_eq!(
            state
                .windows
                .iter()
                .map(|v| v.group)
                .collect::<std::collections::HashSet<_>>()
                .len(),
            2
        );
        std::fs::write(marker, "ok").unwrap();
        primary
            .update(cx, |v, w, cx| {
                v.execute_command(AppCommand::QuitFugue, w, cx)
            })
            .unwrap();
    } else if mode == "separate-reopen" {
        let windows = cx.update(|cx| handles(cx)).unwrap();
        assert_eq!(windows.len(), 3);
        let mut source = None;
        let mut moved = Vec::new();
        for h in windows {
            let (name, terminal, hwnd) = h
                .update(cx, |v, w, _| {
                    assert_eq!(v.sessions.len(), 1);
                    let s = v.active_session().unwrap();
                    assert_eq!(s.tabs.len(), 1);
                    (
                        s.tabs[0].label.clone().unwrap(),
                        s.focused_pane().unwrap(),
                        visual_tests::own_handle(w),
                    )
                })
                .unwrap();
            if name == "Source" {
                assert!(source.is_none());
                source = Some((h, terminal));
                cx.background_executor()
                    .spawn(async move { visual_tests::capture(hwnd, "window-move-reopen-source") })
                    .await;
            } else {
                assert_eq!(name, "Moved");
                if moved.is_empty() {
                    cx.background_executor()
                        .spawn(
                            async move { visual_tests::capture(hwnd, "window-move-reopen-moved") },
                        )
                        .await;
                }
                moved.push((h, terminal));
            }
        }
        let (first, original) = source.unwrap();
        assert_eq!(moved.len(), 2);
        assert!(!original.shares_terminal(&moved[0].1));
        assert!(moved[0].1.shares_terminal(&moved[1].1));
        first
            .update(cx, |v, w, cx| {
                v.request_close(CloseScope::WindowClose, w, cx)
            })
            .unwrap();
        wait!(620);
        assert_eq!(cx.update(|cx| handles(cx).len()).unwrap(), 2);
        assert_eq!(saved().sessions.len(), 1);
        moved[0].1.write_input(b"echo \"still-alive-$((6*7))\"\r");
        for _ in 0..60 {
            if moved[1].1.search("still-alive-42").total() > 0 {
                break;
            }
            wait!(90);
        }
        assert!(moved[1].1.search("still-alive-42").total() > 0);
        eprintln!("Restored separate session lists, preserved mirror identity and input after closing source");
        moved[0]
            .0
            .update(cx, |v, w, cx| {
                v.execute_command(AppCommand::ToggleRestoreSessions, w, cx);
                assert!(!file().exists());
                std::fs::write(marker, "ok").unwrap();
                v.execute_command(AppCommand::QuitFugue, w, cx)
            })
            .unwrap();
    } else if mode == "seed" {
        let folder = file().with_file_name("工程 demo");
        std::fs::create_dir_all(&folder).unwrap();
        primary
            .update(cx, |v, w, cx| {
                assert!(!v.prefs.restore_sessions_on_launch);
                v.execute_command(AppCommand::ToggleRestoreSessions, w, cx);
                let s = v.active_session_mut().unwrap();
                s.name = "Development".into();
                s.split_focused(SplitAxis::Columns).unwrap();
                s.split_focused(SplitAxis::Rows).unwrap();
                let tab = s.active_tab_mut().unwrap();
                tab.label = Some("Editor".into());
                assert!(tab.toggle_float(Rect::new(0., 0., 1200., 640.), 8., 12.));
                tab.toggle_minimize(false);
                if let PaneLayout::Split { ratio, .. } = &mut tab.layout {
                    *ratio = 0.36;
                } else {
                    panic!("Split expected")
                };
                *s.focused_pane().unwrap().label.lock().unwrap() = Some("Build".into());
                s.new_tab_at(Some(folder.to_string_lossy().into_owned()))
                    .unwrap();
                s.active_tab_mut().unwrap().label = Some("Logs".into());
                let mut session = SessionModel::new_local("Review".into(), None).unwrap();
                session.active_tab_mut().unwrap().label = Some("Review".into());
                v.sessions.push(session);
                v.open_replica(w, cx);
                v.sessions[0].selected_tab = v.sessions[0].tabs[0].id;
                cx.notify();
            })
            .unwrap();
        wait!(3800);
        let snapshot = saved();
        assert!(snapshot.valid());
        assert_eq!((snapshot.windows.len(), snapshot.sessions.len()), (2, 2));
        assert_ne!(snapshot.windows[0].selected, snapshot.windows[1].selected);
        eprintln!("Autosave captured independent mirror selections");
        std::fs::write(marker, "ok").unwrap();
        primary
            .update(cx, |v, w, cx| {
                v.execute_command(AppCommand::QuitFugue, w, cx)
            })
            .unwrap();
    } else if mode == "reopen" {
        let list = cx.update(|cx| handles(cx)).unwrap();
        assert_eq!(list.len(), 2);
        let mut editor = None;
        let mut log = None;
        for h in list {
            let (name, hwnd) = h
                .update(cx, |v, w, _| {
                    assert_eq!(v.sessions.len(), 2);
                    assert_eq!(v.active_session, v.sessions[0].id);
                    let s = v.active_session().unwrap();
                    assert_eq!(s.name, "Development");
                    assert_eq!(s.panes.len(), 4);
                    let tab = &s.tabs[0];
                    assert!(tab.floating[0].minimized);
                    assert!(
                        matches!(tab.layout,PaneLayout::Split{ratio,..} if (ratio-0.36).abs()<0.001)
                    );
                    assert_eq!(
                        s.panes[&tab.focused_pane].label.lock().unwrap().as_deref(),
                        Some("Build")
                    );
                    assert!(
                        Path::new(&*s.panes[&s.tabs[1].focused_pane].cwd.lock().unwrap())
                            .ends_with("工程 demo")
                    );
                    (
                        s.active_tab().unwrap().label.clone().unwrap(),
                        visual_tests::own_handle(w),
                    )
                })
                .unwrap();
            let shot = match name.as_str() {
                "Logs" => {
                    log = Some(h);
                    "restore-logs"
                }
                "Editor" => {
                    editor = Some(h);
                    "restore-editor"
                }
                _ => panic!("Unexpected selection {name}"),
            };
            cx.background_executor()
                .spawn(async move { visual_tests::capture(hwnd, shot) })
                .await;
        }
        let editor = editor.unwrap();
        let log = log.unwrap();
        cx.update(|cx| {
            let a = &log.read(cx).unwrap().sessions[0];
            let b = &editor.read(cx).unwrap().sessions[0];
            assert!(a
                .panes
                .iter()
                .all(|(id, pane)| pane.shares_terminal(&b.panes[id])));
        })
        .unwrap();
        let snapshot = saved();
        assert_eq!(snapshot.unconfirmed, 1);
        for (handle, name) in [(editor, "Editor"), (log, "Logs")] {
            handle
                .update(cx, |v, w, _| {
                    let placement = snapshot
                        .windows
                        .iter()
                        .find(|p| p.selected[0].1 == v.sessions[0].selected_tab)
                        .unwrap();
                    let actual = Frame::read(w).unwrap();
                    let expected = placement.frame;
                    eprintln!("Restored {name} window at {actual:?}, saved {expected:?}");
                    assert!(
                        (actual.w - expected.w).abs() <= 2. && (actual.h - expected.h).abs() <= 2.
                    );
                    assert!(
                        (actual.x - expected.x).abs() <= 2. && (actual.y - expected.y).abs() <= 2.
                    );
                })
                .unwrap();
        }
        cx.background_executor()
            .spawn(async move { server_roundtrip(snapshot) })
            .await
            .unwrap();
        eprintln!("Reopened shared terminals and rebuilt sessions on isolated server");
        log.update(cx, |v, w, cx| {
            v.request_close(CloseScope::WindowClose, w, cx)
        })
        .unwrap();
        wait!(550);
        assert_eq!(cx.update(|cx| handles(cx).len()).unwrap(), 1);
        std::fs::write(marker, "ok").unwrap();
        editor
            .update(cx, |v, w, cx| {
                v.request_close(CloseScope::WindowClose, w, cx)
            })
            .unwrap();
    } else {
        assert_eq!(cx.update(|cx| handles(cx).len()).unwrap(), 1);
        primary
            .update(cx, |v, w, cx| {
                assert_eq!(v.sessions.len(), 2);
                assert_eq!(
                    v.active_session()
                        .unwrap()
                        .active_tab()
                        .unwrap()
                        .label
                        .as_deref(),
                    Some("Editor")
                );
                assert!(v.prefs.restore_sessions_on_launch);
                v.execute_command(AppCommand::ToggleRestoreSessions, w, cx);
                assert!(!file().exists());
                std::fs::write(marker, "ok").unwrap();
                v.execute_command(AppCommand::QuitFugue, w, cx);
            })
            .unwrap();
    }
}
