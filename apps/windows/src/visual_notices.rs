//! Exercise the local byte stream and a server event without displaying user notifications.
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
    macro_rules! pending {
        () => {
            cx.update(|_, cx| terminal_notice::fixture(cx)).unwrap()
        };
    }
    let (old, prefs, id, local) = view
        .update_in(cx, |v, w, cx| {
            let s = SessionModel::new_local("Build".into(), None).unwrap();
            let id = std::mem::replace(&mut v.active_session, s.id);
            let old = std::mem::replace(&mut v.sessions, vec![s]);
            let prefs = std::mem::take(&mut v.prefs);
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.save();
            v.focus_handle.focus(w);
            cx.notify();
            (old, prefs, id, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(950);
    local.write_input(b"[Console]::Write(([char]27).ToString()+']777;notify;Build;Ready'+[char]7); echo probe-$((8*9))\r");
    for _ in 0..60 {
        wait!(100);
        if local.search("probe-72").total() > 0 {
            break;
        }
    }
    assert!(local.search("probe-72").total() > 0);
    wait!(300);
    eprintln!(
        "Terminal notices received from ConPTY: {}",
        pending!().len()
    );
    let posted = pending!();
    assert_eq!(posted.len(), 1);
    assert_eq!(posted[0].1, local.id);
    assert_eq!(posted[0].2.body, "Ready");
    view.update_in(cx, |v, _, _| v.sessions[0].tabs[0].muted = true)
        .unwrap();
    local.fixture_output(b"\x1b]9;Muted\x07");
    wait!(250);
    view.update_in(cx, |v, _, _| {
        v.sessions[0].tabs[0].muted = false;
        v.prefs.notifications.terminal_notifications = false;
    })
    .unwrap();
    local.fixture_output(b"\x1b]9;Disabled\x07");
    wait!(250);
    assert_eq!(pending!().len(), 1);
    let (remote, mut wire) = TerminalPane::fixture_focus();
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.terminal_notifications = true;
        let s = &mut v.sessions[0];
        s.tabs.push(crate::model::TabModel::single(remote.id));
        s.panes.insert(remote.id, remote.clone());
        remote.fixture_output(b"\x1b]9;History\x07");
        for host in [Some(Uuid::new_v4()), None] {
            let (publish, receiver) = tokio::sync::mpsc::unbounded_channel();
            forward_events(host, receiver, v.async_tx.clone(), Default::default());
            publish
                .send(ClientNotification::Event(fugue_protocol::ServerEvent {
                    seq: 1,
                    event: "terminal.notification".into(),
                    block_id: remote.block_id.clone(),
                    payload: serde_json::json!({"title":"Build","body":"编译完成"}),
                    session_id: None,
                    window_id: None,
                }))
                .unwrap();
        }
        cx.notify();
    })
    .unwrap();
    wait!(430);
    let posted = pending!();
    assert_eq!(posted.len(), 2);
    assert_eq!(posted[1].1, remote.id);
    assert_eq!(posted[1].2.body, "编译完成");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, local.id);
        terminal_notice::click(posted[1].0, cx);
    })
    .unwrap();
    wait!(320);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.focused_pane().unwrap().id, remote.id);
        v.replace_text_in_range(None, "k", w, cx);
    })
    .unwrap();
    remote.expect_input(&mut wire, &[b"k"]);
    cx.update(|_, cx| terminal_notice::click(posted[0].0, cx))
        .unwrap();
    wait!(350);
    assert!(pending!().is_empty());
    let (sender, rx) = tokio::sync::mpsc::unbounded_channel();
    let hwnd = view
        .update_in(cx, |v, w, cx| {
            v.prefs.notifications.terminal_notifications = false;
            v.prefs.tab_style = TabStyle::Left;
            v.prefs.sidebar_width = 252.;
            v.prefs.sidebar_visible = true;
            v.sessions[0].tabs[1].label = Some("Codex".into());
            v.sessions[0].tabs[0].label = Some("Shell".into());
            forward_events(None, rx, v.async_tx.clone(), Default::default());
            remote.fixture_output(b"\r\nBuild agent\r\nChecking project...\r\n");
            cx.notify();
            LightTarget::new(w).hwnd
        })
        .unwrap();
    let send = |rev: u64, turn: u64, phase: Phase, detail: &str| {
        let mut a = BlockActivity::idle(0);
        a.agent = Some(fugue_protocol::AgentId::Codex);
        a.rev = rev;
        a.turn = turn;
        a.phase = phase;
        a.seen = false;
        if phase == Phase::Error {
            a.error = Some(detail.into());
        }
        if phase == Phase::Blocked {
            a.blocked = Some(fugue_protocol::BlockedDetail {
                kind: fugue_protocol::BlockedKind::Question,
                detail: None,
                message: detail.into(),
            });
        }
        sender.send(ClientNotification::Event(fugue_protocol::ServerEvent{
            seq:rev,event:"block.activity_changed".into(),
            block_id:remote.block_id.clone(),session_id:None,window_id:None,
            payload:serde_json::json!({"block_id":remote.block_id,"session_id":"s","window_id":"w","activity":a,
                "prev":{"phase":"idle","turn":0,"since_ms":0}})
        })).unwrap();
    };
    send(1, 1, Phase::Done, "");
    wait!(530);
    assert_eq!(
        remote.activity.lock().unwrap().as_ref().unwrap().phase,
        Phase::Done
    );
    assert!(pending!().is_empty());
    send(2, 2, Phase::Blocked, "Review changes");
    wait!(145);
    assert_eq!(
        remote.activity.lock().unwrap().as_ref().unwrap().phase,
        Phase::Blocked
    );
    assert!(pending!().is_empty());
    cx.background_executor()
        .spawn(async move { capture(hwnd, "alert-blocked") })
        .await;
    send(3, 2, Phase::Idle, "");
    wait!(530);
    assert!(pending!().is_empty());
    cx.background_executor()
        .spawn(async move { capture(hwnd, "alert-idle") })
        .await;
    let started = std::time::Instant::now();
    send(4, 3, Phase::Error, "First message");
    wait!(115);
    assert!(pending!().is_empty());
    send(5, 3, Phase::Error, "Build failed");
    send(3, 2, Phase::Idle, "");
    for _ in 0..60 {
        wait!(20);
        if !pending!().is_empty() {
            break;
        }
    }
    let elapsed = started.elapsed().as_millis();
    let alerts = pending!();
    assert!(elapsed >= 350);
    assert_eq!(alerts.len(), 1);
    assert_eq!(alerts[0].1, remote.id);
    assert_eq!(alerts[0].2.title, "codex");
    assert_eq!(alerts[0].2.body, "Build failed");
    cx.background_executor()
        .spawn(async move { capture(hwnd, "alert-error") })
        .await;
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, local.id);
        terminal_notice::click(alerts[0].0, cx);
    })
    .unwrap();
    wait!(370);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.focused_pane().unwrap().id, remote.id);
        v.replace_text_in_range(None, "x", w, cx);
    })
    .unwrap();
    remote.expect_input(&mut wire, &[b"x"]);
    cx.background_executor()
        .spawn(async move { capture(hwnd, "alert-open") })
        .await;
    send(6, 4, Phase::Error, "Muted");
    wait!(115);
    view.update_in(cx, |v, _, _| v.sessions[0].tabs[1].muted = true)
        .unwrap();
    wait!(440);
    assert!(pending!().is_empty());
    view.update_in(cx, |v, _, cx| {
        v.sessions[0].tabs[1].muted = false;
        v.sessions[0].selected_tab = v.sessions[0].tabs[0].id;
        v.prefs.notifications.terminal_notifications = true;
        cx.notify();
    })
    .unwrap();
    wait!(220);
    assert!(pending!().is_empty());
    eprintln!("Activity alerts reached the target after {elapsed} ms, muted transition discarded");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, local.id);
        v.overlay = ActiveOverlay::Settings(Some(SettingsTab::Notifications));
        cx.notify();
    })
    .unwrap();
    wait!(600);
    let handle = view
        .update_in(cx, |v, _, cx| {
            v.search.target.set(Some("terminal-notifications"));
            cx.notify();
            v.settings_window.unwrap()
        })
        .unwrap();
    let t = handle
        .update(cx, |_, w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    t.send(WM_MOUSEMOVE, 19., 511., false);
    macro_rules! shot {
        ($name:expr) => {{
            wait!(470);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    shot!("notice-default");
    t.click(692., 501.);
    t.send(WM_MOUSEMOVE, 19., 511., false);
    shot!("notice-off");
    view.update_in(cx, |v, _, cx| {
        assert!(!v.prefs.notifications.terminal_notifications);
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(420);
    t.click(330., 491.);
    t.send(WM_MOUSEMOVE, 19., 511., false);
    shot!("notice-chinese");
    view.update_in(cx, |v, _, _| {
        assert!(v.prefs.notifications.terminal_notifications)
    })
    .unwrap();
    gpui::AnyWindowHandle::from(handle)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx)
        })
        .unwrap();
    wait!(300);
    terminal_notice::verify_native(cx).await;
    view.update_in(cx, |v, _, cx| {
        v.sessions = old;
        v.prefs = prefs;
        v.prefs.save();
        v.active_session = id;
        cx.notify();
    })
    .unwrap();
    eprintln!(
        "Terminal notices passed mute, disabled, replay, host routing, click focus and PTY input"
    );
}
