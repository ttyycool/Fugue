//! Sidebar exercises against one disposable loopback server.
use super::*;
use sidebar_footer::Hosts;
use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};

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
    macro_rules! until {
        ($name:literal, $f:expr) => {{
            let start = std::time::Instant::now();
            while !inspect!($f) {
                assert!(
                    start.elapsed() < Duration::from_secs(8),
                    "Timed out: {}",
                    $name
                );
                wait!(75);
            }
        }};
    }
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(150);
        }};
    }
    let (mut server, client, record) = cx
        .background_executor()
        .spawn(async move {
            let mut server = host_roundtrip::Sandbox::new();
            let client = server.start();
            let record = server.sidebar_record();
            (server, client, record)
        })
        .await;
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    macro_rules! shot {
        ($name:literal) => {{
            wait!(220);
            let hwnd = t.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("offline-", $name)) })
                .await;
        }};
    }
    macro_rules! menu {
        () => {
            menu!(80., 155.)
        };
        ($x:expr, $y:expr) => {{
            t.send(WM_MOUSEMOVE, $x, $y, false);
            t.send(WM_RBUTTONDOWN, $x, $y, true);
            t.send(WM_RBUTTONUP, $x, $y, false);
            // Mouse messages are posted, but the key dispatcher is synchronous.
            // Wait for the actual menu so Home cannot reach the terminal.
            until!("host menu", |v: &FugueWorkspace| matches!(
                v.overlay,
                ActiveOverlay::TabMenu(_)
            ));
        }};
    }
    let (pane, mut wire) = TerminalPane::fixture_focus();
    let local = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
    let session = local.id;
    let id = record.id;
    let (prefs, sessions, active) = view
        .update_in(cx, |v, w, cx| {
            assert!(
                v.remote_hosts.is_empty()
                    && v.settings_window.is_none()
                    && v.local_server.is_none()
            );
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
            v.prefs.motion = Motion::Off;
            v.prefs.blink_ms = 0;
            let active = std::mem::replace(&mut v.active_session, session);
            let sessions = std::mem::replace(&mut v.sessions, vec![local]);
            v.remote_hosts.push(RemoteHostRuntime {
                record,
                client: None,
                status: RemoteHostStatus::Disconnected(String::new()),
            });
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (prefs, sessions, active)
        })
        .unwrap();
    wait!(400);
    pane.fixture_output(b"Local session");
    t.send(WM_MOUSEMOVE, 450., 330., false);
    shot!("idle");
    t.send(WM_MOUSEMOVE, 66., 61., false);
    shot!("local-header");
    t.click(66., 61.);
    shot!("local-folded");
    assert!(inspect!(
        |v: &FugueWorkspace| v.host_sections.closed(None) && v.active_session == session
    ));
    t.click(66., 61.);
    wait!(200);
    assert!(inspect!(|v: &FugueWorkspace| !v.host_sections.closed(None)));
    menu!(66., 61.);
    key!("home");
    shot!("local-menu");
    key!("escape");
    t.send(WM_MOUSEMOVE, 65., 154., false);
    shot!("hover");
    t.send(WM_MOUSEMOVE, 208., 155., false);
    t.send(WM_LBUTTONDOWN, 208., 155., true);
    shot!("reconnect-held");
    wait!(220);
    t.send(WM_MOUSEMOVE, 80., 155., true);
    t.send(WM_LBUTTONUP, 80., 155., false);
    wait!(300);
    assert!(inspect!(|v: &FugueWorkspace| v.remote_hosts[0]
        .status
        .is_disconnected()));
    menu!();
    key!("home");
    shot!("menu");
    key!("end");
    shot!("remove");
    key!("escape");
    key!("down");
    pane.expect_input(&mut wire, &[b"\x1b[B"]);
    // Find is a pane editor, not a blocking sheet. All of the sidebar
    // headers must still work and preserve the two selection endpoints.
    view.update_in(cx, |v, w, cx| {
        v.open_find(pane.id, w);
        v.replace_text_in_range(None, "local-测", w, cx);
        v.palette_query.move_key("local-测", "left", false, true);
        cx.notify();
    }).unwrap();
    let check_find = |v: &FugueWorkspace| {
        let ActiveOverlay::Find {pane: owner, query} = &v.overlay else {panic!("Find lost focus")};
        assert_eq!((*owner, query.as_str()), (pane.id, "local-测"));
        assert_eq!(v.palette_query.selected(query), 6..9);
        assert!(v.palette_query.platform_selection(query).reversed);
    };
    t.send(WM_MOUSEMOVE, 66., 61., false);
    until!("Find host hover", |v: &FugueWorkspace| v.host_sections.hover == Some(None));
    shot!("find-header");
    t.click(66., 61.);
    until!("fold with Find", |v: &FugueWorkspace| v.host_sections.closed(None));
    inspect!(check_find);
    shot!("find-folded");
    t.click(66., 61.);
    until!("expand with Find", |v: &FugueWorkspace| !v.host_sections.closed(None));
    menu!(66., 61.);
    key!("escape");
    inspect!(check_find);
    menu!();
    key!("home");
    shot!("find-menu");
    key!("escape");
    inspect!(check_find);
    view.update_in(cx, |v, w, cx| {
        let mut activity = BlockActivity::idle(0);
        activity.phase = Phase::Working;
        activity.since_ms = sidebar_activity::now_ms();
        *pane.activity.lock().unwrap() = Some(activity);
        v.show_activity(Some(sidebar_activity::Mode::Priority), w, cx);
        cx.notify();
    }).unwrap();
    wait!(300);
    t.click(55., 62.);
    until!("activity fold with Find", |v: &FugueWorkspace|
        v.activity_sidebar.collapsed[fugue_protocol::Group::Working as usize]);
    inspect!(check_find);
    shot!("find-activity");
    view.update_in(cx, |v, w, cx| {
        *pane.activity.lock().unwrap() = None;
        v.show_activity(None, w, cx);
        v.activity_sidebar = Default::default();
        cx.notify();
    }).unwrap();
    wait!(300);
    // Reconnect by mouse. An empty host must stay empty and leave the PTY selected.
    t.click(208., 155.);
    until!("reconnect button", |v: &FugueWorkspace| v.remote_hosts[0]
        .status
        .is_connected());
    assert!(inspect!(
        |v: &FugueWorkspace| v.active_session == session && v.sessions.len() == 1
    ));
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    view.update_in(cx, |v, _, cx| {
        v.footer.hosts = Hosts::Selected([Some(id)].into());
        cx.notify()
    })
    .unwrap();
    shot!("empty");
    t.send(WM_MOUSEMOVE, 50., 61., false);
    shot!("empty-hover");
    inspect!(check_find);
    t.click(50., 61.);
    wait!(140);
    assert!(!inspect!(|v: &FugueWorkspace| v
        .host_sections
        .closed(Some(id))));
    t.send(WM_MOUSEMOVE, 221., 61., false);
    wait!(120);
    t.send(WM_LBUTTONDOWN, 221., 61., true);
    shot!("create-held");
    t.send(WM_MOUSEMOVE, 55., 61., true);
    t.send(WM_LBUTTONUP, 55., 61., false);
    wait!(140);
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    menu!(55., 61.);
    key!("home");
    shot!("remote-menu");
    key!("escape");
    inspect!(check_find);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "保持", w, cx);
        assert!(matches!(&v.overlay, ActiveOverlay::Find {query, ..} if query == "local-保持"));
        v.close_find(pane.id);
        cx.notify();
    }).unwrap();
    eprintln!("Find retained reverse selection across host folds, activity, menus and reconnect");
    pane.expect_input(&mut wire, &[]);
    eprintln!("Host headers: local fold, empty remote, cancel create and context menus passed");
    // Uncheck the last host in the two-host picker.
    t.click(25., 775.);
    wait!(260);
    t.click(184., 734.);
    wait!(220);
    assert!(inspect!(
        |v: &FugueWorkspace| matches!(&v.footer.hosts,Hosts::Selected(keys) if keys.is_empty())
    ));
    key!("escape");
    t.send(WM_MOUSEMOVE, 450., 330., false);
    shot!("none");
    view.update_in(cx, |v, _, cx| {
        v.footer.hosts = Hosts::All;
        v.disconnect_remote_host(id);
        cx.notify()
    })
    .unwrap();
    wait!(300);
    key!("ctrl-shift-r");
    assert!(inspect!(|v: &FugueWorkspace| {
        matches!(v.remote_hosts[0].status, RemoteHostStatus::Disconnected(_))
            && v.remote_hosts[0].client.is_none()
            && v.active_session == session
    }));
    menu!();
    key!("home");
    key!("enter");
    until!("reconnect menu", |v: &FugueWorkspace| v.remote_hosts[0]
        .status
        .is_connected());
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    // Only the explicit creation button on the connected empty machine
    // should start a session. Destroy only the session on this sandbox.
    t.send(WM_MOUSEMOVE, 221., 153., false);
    wait!(240);
    t.click(221., 153.);
    until!("create on empty machine", |v: &FugueWorkspace| v
        .active_session()
        .is_some_and(|s| s.remote_host_id == Some(id)));
    let created = inspect!(|v: &FugueWorkspace| v
        .active_session()
        .unwrap()
        .server_session_id
        .clone()
        .unwrap());
    assert_eq!(client.fetch_info().unwrap().session_count, 1);
    assert!(inspect!(|v: &FugueWorkspace| v.sessions.len() == 2));
    let (connection, refreshed_session, terminal) = inspect!(|v: &FugueWorkspace| (
        v.remote_hosts[0].client.clone().unwrap(),
        v.active_session,
        v.focused_pane().unwrap(),
    ));
    view.update_in(cx, |v, w, cx| {
        // Check the pending request in the same UI turn, even on a fast loopback.
        v.execute_command(AppCommand::RefreshSessions, w, cx);
        assert!(v.registry.borrow().refreshing(id));
    })
    .unwrap();
    until!("online refresh", |v: &FugueWorkspace| !v.registry.borrow().refreshing(id));
    assert!(inspect!(|v: &FugueWorkspace| {
        v.sessions.len() == 2 && v.active_session == refreshed_session
            && v.focused_pane().is_some_and(|p| p.shares_terminal(&terminal))
            && Arc::ptr_eq(&connection, v.remote_hosts[0].client.as_ref().unwrap())
            && v.status_toast.is_none()
    }));
    drop((connection, terminal));
    client.destroy_session(&created);
    until!(
        "sandbox close restores local terminal",
        |v: &FugueWorkspace| v.active_session == session && v.sessions.len() == 1
    );
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    eprintln!("Created exactly one session on the empty host and restored the local terminal");
    // Capture an actual retry before the backoff timer next fires.
    server.stop();
    until!("lost connection", |v: &FugueWorkspace| matches!(
        v.remote_hosts[0].status,
        RemoteHostStatus::Reconnecting(1)
    ));
    t.send(WM_MOUSEMOVE, 450., 330., false);
    key!("ctrl-shift-r");
    assert!(inspect!(|v: &FugueWorkspace| v.status_toast.is_none()
        && matches!(v.remote_hosts[0].status, RemoteHostStatus::Reconnecting(1))
        && !v.registry.borrow().refreshing(id)));
    shot!("retry");
    menu!();
    key!("end");
    let (next, client) = cx
        .background_executor()
        .spawn(async move {
            let client = server.start();
            (server, client)
        })
        .await;
    server = next;
    until!("automatic retry", |v: &FugueWorkspace| v.remote_hosts[0]
        .status
        .is_connected());
    key!("enter");
    assert!(inspect!(|v: &FugueWorkspace| v.remote_hosts.len() == 1
        && v.remote_hosts[0].status.is_connected()
        && v.active_session == session));
    view.update_in(cx, |v, w, cx| {
        // A host disappearing while selected restores the existing Find
        // editor, even without a mouse or keyboard event on the local pane.
        v.open_find(pane.id, w);
        v.replace_text_in_range(None, "retained", w, cx);
        v.blur_find();
        let (other, _wire) = TerminalPane::fixture_focus();
        let mut disappearing = SessionModel::local_with_pane("Remote".into(), other).unwrap();
        disappearing.remote_host_id = Some(id);
        v.active_session = disappearing.id;
        v.sessions.push(disappearing);
        v.disconnect_remote_host(id);
        assert_eq!(v.active_session, session);
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane: owner, query }
            if *owner == pane.id && query == "retained"));
        assert_eq!(v.palette_query.selected("retained"), 0..8);
        v.close_find(pane.id);
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.pane_style = PaneStyle::Compact;
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.remote_hosts[0].record.label =
            "Studio — Production build machine in Singapore — 07".into();
        v.remote_hosts[0].status = RemoteHostStatus::Reconnecting(4);
        cx.notify()
    })
    .unwrap();
    wait!(320);
    assert!(inspect!(|v: &FugueWorkspace| v.status_toast.is_none()));
    shot!("compact");
    view.update_in(cx, |v, _, cx| {
        v.remote_hosts[0].status = RemoteHostStatus::Disconnected("Connection lost".into());
        cx.notify()
    })
    .unwrap();
    shot!("lost");
    view.update_in(cx, |v, w, cx| {
        v.open_find(pane.id, w);
        v.replace_text_in_range(None, "retained", w, cx);
        cx.notify();
    }).unwrap();
    wait!(180);
    menu!(1160., 143.);
    wait!(200);
    key!("home");
    key!("down");
    shot!("edit");
    key!("enter");
    until!("workspace edit sheet", |v: &FugueWorkspace| v.fixture_editing_host(id));
    wait!(300);
    view.update_in(cx, |v, w, _| {
        assert!(v.settings_window.is_none() && !v.terminal_is_target(w));
        assert_eq!(v.workspace_host_line().unwrap().1, v.remote_hosts[0].record.display_name());
    }).unwrap();
    shot!("edit-sheet");
    // The sheet overlays an existing Find field. Both the editable name and
    // the selectable validation message must keep their gestures in the sheet.
    let name = inspect!(|v: &FugueWorkspace| {
        let (line, value, _) = v.workspace_host_line().unwrap();
        line.platform_bounds(value, 0..6).unwrap()
    });
    t.select_label((name.left() - px(1.)).into(), name.right().into(), name.center().y.into());
    wait!(150);
    assert_eq!(inspect!(|v: &FugueWorkspace| {
        let (line, value, _) = v.workspace_host_line().unwrap();
        assert!(!line.dragging());
        line.selected(value)
    }), 0..6);
    key!("tab");
    view.update_in(cx, |v, w, cx| {
        let (line, value, _) = v.workspace_host_line().unwrap();
        assert_eq!(line.selected(value), 0..value.len());
        v.replace_text_in_range(None, "bad host:17777", w, cx);
    }).unwrap();
    key!("enter");
    shot!("edit-error");
    let error = inspect!(|v: &FugueWorkspace| {
        assert_eq!(v.workspace_host_line().unwrap().1, "bad host:17777");
        v.workspace_host.as_ref().unwrap().fixture_host_error_bounds()
    });
    t.select_label((error.left() + px(1.)).into(), (error.left() + px(46.)).into(), error.center().y.into());
    wait!(130);
    key!("ctrl-c");
    let portion = view.update_in(cx, |v, _, _| v.workspace_host.as_mut().unwrap().take_host_selection()).unwrap();
    let expected = "主机地址不能包含空格。";
    assert!(!portion.is_empty() && portion != expected && expected.contains(portion.as_str()));
    key!("ctrl-a");
    key!("ctrl-c");
    assert_eq!(view.update_in(cx, |v, _, _| v.workspace_host.as_mut().unwrap().take_host_selection()).unwrap(), expected);
    shot!("edit-error-selected");
    key!("escape");
    assert!(inspect!(|v: &FugueWorkspace| v.fixture_editing_host(id)));
    key!("escape");
    until!("closed workspace editor", |v: &FugueWorkspace| v.workspace_host.is_none()
        && matches!(&v.overlay, ActiveOverlay::Find {pane: owner, query}
            if *owner == pane.id && query == "retained"));
    assert_eq!(inspect!(|v: &FugueWorkspace| v.palette_query.selected("retained")), 0..8);
    key!("ctrl-z");
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find {query, ..} if query.is_empty())));
    key!("ctrl-y");
    assert!(inspect!(|v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Find {query, ..} if query == "retained")));
    shot!("edit-return");
    pane.expect_input(&mut wire, &[]);
    eprintln!("Workspace host sheet returned to the original Find editor with undo and redo");
    view.update_in(cx, |v, w, cx| {
        v.close_find(pane.id);
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.pane_style = PaneStyle::Comfortable;
        w.activate_window();
        cx.notify()
    })
    .unwrap();
    wait!(350);
    menu!();
    key!("end");
    key!("enter");
    until!("removed", |v: &FugueWorkspace| v.remote_hosts.is_empty());
    assert_eq!(client.fetch_info().unwrap().session_count, 0);
    server.stop();
    view.update_in(cx, |v, _, cx| {
        v.sessions = sessions;
        v.active_session = active;
        v.prefs = prefs;
        v.prefs.save();
        v.footer = Default::default();
        cx.notify()
    })
    .unwrap();
    eprintln!("Offline hosts passed canceled click, manual and automatic reconnect, stale removal, empty selection, edit and remove");
    wait!(250);
}
