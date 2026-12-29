//! Drive the session commands from a remote window. Both ends are disposable
//! servers. Check their session IDs in addition to what the window selected.
use super::*;

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (_local_server, local, _remote_server, remote, host, source, remote_root, _messages) = cx
        .background_executor()
        .spawn(async move {
            let mut desktop = host_roundtrip::Sandbox::new();
            let local = desktop.start();
            let mut studio = host_roundtrip::Sandbox::new();
            let remote = studio.start();
            let record = studio.sidebar_record();
            let root = studio.dir.path().to_string_lossy().into_owned();
            let snapshot = remote
                .create_session(Some("Studio"), Some(&root), 100, 30)
                .unwrap();
            let (client, messages) = FugueClient::connect_remote(&record).unwrap();
            let source = SessionModel::from_server_snapshot(&snapshot, client.clone()).unwrap();
            let host = RemoteHostRuntime {
                record,
                client: Some(client),
                status: RemoteHostStatus::Connected(remote.fetch_info().unwrap()),
            };
            (desktop, local, studio, remote, host, source, root, messages)
        })
        .await;
    let origin = source.id;
    let host_id = host.record.id;
    assert_eq!(source.remote_host_id, Some(host_id));
    let (saved, target, width) = view
        .update_in(cx, |v, w, cx| {
            assert!(v.remote_hosts.is_empty() && v.local_server.is_none());
            let old = (
                std::mem::replace(&mut v.sessions, vec![source]),
                v.active_session,
                v.prefs.clone(),
            );
            v.local_server = Some(local.clone());
            v.remote_hosts.push(host);
            v.active_session = origin;
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Off;
            v.prefs.dark_mode = false;
            v.prefs.follow_system = false;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.fill_tabs = false;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.hidden_tab_buttons.clear();
            v.prefs.sidebar_visible = true;
            v.prefs.sidebar_width = 240.;
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (old, LightTarget::new(w), f32::from(w.viewport_size().width))
        })
        .unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(230);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("target-", $name)) })
                .await;
        }};
    }
    let keys = |cx: &mut gpui::AsyncWindowContext, sequence: &str| {
        for k in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
                .unwrap();
        }
    };
    macro_rules! select {
        ($sequence:literal, $title:literal) => {{
            wait!(190);
            keys(cx, $sequence);
            view.update_in(cx, |v, _, _| {
                let ActiveOverlay::TabMenu(m) = &v.overlay else {
                    panic!("expected menu for {}", $title)
                };
                assert_eq!(m.selected_title(), Some($title));
                assert_eq!(v.active_session, origin);
            })
            .unwrap();
        }};
    }
    let (mut desktops, mut studios) = (0usize, 1usize);
    macro_rules! created {
        ($remote:expr, $name:literal) => {{
            if $remote {
                studios += 1;
            } else {
                desktops += 1;
            }
            for _ in 0..100 {
                wait!(60);
                if view
                    .update_in(cx, |v, _, _| {
                        v.session_launches.idle() && v.active_session != origin
                    })
                    .unwrap()
                {
                    break;
                }
            }
            let desktop_state = local.fetch_state().unwrap();
            let studio_state = remote.fetch_state().unwrap();
            assert_eq!(desktop_state.sessions.len(), desktops, "{} local", $name);
            assert_eq!(studio_state.sessions.len(), studios, "{} remote", $name);
            let created = view
                .update_in(cx, |v, _, cx| {
                    assert!(v.session_launches.idle() && matches!(v.overlay, ActiveOverlay::None));
                    let s = v.active_session().unwrap();
                    assert_ne!(s.id, origin);
                    assert_eq!(s.remote_host_id, ($remote).then_some(host_id), "{}", $name);
                    let state = if $remote {
                        &studio_state
                    } else {
                        &desktop_state
                    };
                    let actual = state
                        .sessions
                        .iter()
                        .find(|snap| Some(&snap.session_id) == s.server_session_id.as_ref())
                        .unwrap();
                    if !$remote {
                        assert_ne!(actual.cwd, remote_root);
                    }
                    if $name == "named" {
                        assert_eq!(actual.label, "Named local");
                    }
                    let id = s.id;
                    v.active_session = origin;
                    cx.notify();
                    id
                })
                .unwrap();
            eprintln!("{} verified local={} remote={}", $name, desktops, studios);
            wait!(230);
            created
        }};
    }
    wait!(420);
    // The footer is host-relative even though creating a named row in
    // the same popup invokes the local factory.
    keys(cx, "ctrl-k");
    shot!("popup");
    target.click(119., 148.);
    created!(true, "popup");
    keys(cx, "ctrl-k");
    wait!(210);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Named local", w, cx);
    })
    .unwrap();
    shot!("named");
    keys(cx, "enter");
    let first_local = created!(false, "named");

    target.right_click(123., 22.);
    select!("home down down", "New Session");
    shot!("title");
    keys(cx, "enter");
    created!(false, "title");
    target.right_click(660., 23.);
    select!("home down", "New Session");
    shot!("strip");
    keys(cx, "enter");
    created!(false, "strip");
    target.left_down(width - 23., 23.);
    wait!(510);
    target.left_up(width - 23., 23.);
    select!("end", "New Session");
    shot!("hold");
    keys(cx, "enter");
    created!(false, "hold");

    for side in [TabStyle::Left, TabStyle::Right] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.tab_style = side;
            cx.notify();
        })
        .unwrap();
        wait!(340);
        let left = side == TabStyle::Left;
        let x = if left { 107. } else { width - 25. };
        target.right_click(x, 25.);
        select!("home down down down", "New Session");
        if left {
            shot!("left");
        } else {
            shot!("right");
        }
        keys(cx, "enter");
        created!(true, "sidebar");

        target.right_click(x, 25.);
        select!("home down down down down right", "This PC");
        if left {
            shot!("this-pc");
            keys(cx, "enter");
            created!(false, "this-pc");
        } else {
            keys(cx, "down");
            shot!("studio");
            keys(cx, "enter");
            created!(true, "studio");
        }
    }

    target.right_click(width - 25., 25.);
    select!("home down", "Rename Session…");
    view.update_in(cx, |v, _, _| v.active_session = first_local)
        .unwrap();
    keys(cx, "enter");
    wait!(210);
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, first_local);
        assert_eq!(v.active_session().unwrap().name, "Named local");
        for s in &mut v.sessions {
            s.detach_all();
        }
        v.remote_hosts.clear();
        v.local_server = None;
        (v.sessions, v.active_session, v.prefs) = saved;
        cx.notify();
    })
    .unwrap();
}
