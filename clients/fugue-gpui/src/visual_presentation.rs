//! Exercise actual mirror and independent windows over one disposable server.
use super::*;

pub(super) struct Previous {
    server: host_roundtrip::Sandbox,
    sessions: Vec<SessionModel>,
    active: Uuid,
    local: Option<Arc<FugueClient>>,
    prefs: FuguePreferences,
}

pub(super) async fn prepare(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) -> Previous {
    let mut server = host_roundtrip::Sandbox::new();
    let client = server.start();
    let snap = client
        .create_session(Some("Development"), None, 110, 32)
        .unwrap();
    let mut s = SessionModel::from_server_snapshot(&snap, client.clone()).unwrap();
    s.new_tab().unwrap();
    s.tabs[0].label = Some("Editor".into());
    s.tabs[1].label = Some("Agent".into());
    let previous = view
        .update_in(cx, |v, w, cx| {
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.language = Language::English;
            let active = std::mem::replace(&mut v.active_session, s.id);
            let sessions = std::mem::replace(&mut v.sessions, vec![s]);
            let local = v.local_server.replace(client);
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            Previous {
                server,
                sessions,
                active,
                local,
                prefs,
            }
        })
        .unwrap();
    cx.background_executor()
        .timer(Duration::from_millis(1350))
        .await;
    previous
}

pub(super) async fn verify(
    mut previous: Previous,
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
    macro_rules! until {
        ($note:literal,$expr:expr) => {{
            let start = std::time::Instant::now();
            while !$expr {
                assert!(start.elapsed() < Duration::from_secs(6), "{}", $note);
                wait!(85);
            }
        }};
    }
    macro_rules! shot {
        ($hwnd:expr,$suffix:literal) => {{
            wait!(240);
            let hwnd = $hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("window-move-", $suffix)) })
                .await;
        }};
    }
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetLayeredWindowAttributes, GetWindowLongPtrW, GWL_EXSTYLE, WS_EX_LAYERED,
    };
    let main = cx.window_handle();
    let hwnd = cx.update(|w, _| own_handle(w)).unwrap();
    let (client, source_id, tab, pane) = view
        .update_in(cx, |v, w, cx| {
            v.prefs.motion = crate::config::Motion::Natural;
            let s = v.active_session().unwrap();
            let start = (
                s.client.clone().unwrap(),
                s.id,
                s.selected_tab,
                s.focused_pane().unwrap(),
            );
            let remaining: Vec<_> = s.tabs.iter().filter(|t| t.id != start.2)
                .map(|t| t.focused_pane).collect();
            for id in remaining {
                v.find_bars.entry(id).or_default().set_query("source");
            }
            v.open_find(start.3.id, w);
            v.insert_committed_text("移走");
            v.execute_command(AppCommand::OpenCommandPalette, w, cx);
            v.replace_text_in_range(None, "Move Tab to New Window", w, cx);
            cx.notify();
            start
        })
        .unwrap();
    shot!(hwnd, "palette");
    let animated = !crate::config::reduce_motion();
    if animated {
        tearoff::REVEAL_SAMPLE.set(Some(0.14));
    }
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
        .unwrap();
    wait!(730);
    let peer = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != main.window_id())
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("missing new workspace");
    // Hold the midpoint of the same window creation used by the rest
    // of this scenario. Only the native surface should be fading.
    let (handle, content_fade) = peer.update(cx, |v, w, _| {
        (own_handle(w), v.content_reveal_started.is_some())
    }).unwrap();
    let mut alpha = 0u8;
    let layered = unsafe {
        GetLayeredWindowAttributes(handle as _, std::ptr::null_mut(), &mut alpha, std::ptr::null_mut()) != 0
    };
    tearoff::REVEAL_SAMPLE.set(None);
    assert!(!content_fade);
    if animated {
        assert!(layered && alpha == 223, "menu window at 140 ms: {alpha}");
    } else {
        assert!(!layered);
    }
    until!("menu window became opaque", unsafe {
        GetWindowLongPtrW(handle as _, GWL_EXSTYLE) & WS_EX_LAYERED as isize == 0
    });
    let (target, sid, other_hwnd) = peer
        .update(cx, |v, w, cx| {
            assert_eq!(v.sessions.len(), 1);
            let s = v.active_session().unwrap();
            assert_eq!(s.name, "Development");
            assert_ne!(s.id, source_id);
            assert_eq!(s.tabs.len(), 1);
            assert_eq!(s.selected_tab, tab);
            assert!(Arc::ptr_eq(&s.focused_pane().unwrap(), &pane));
            assert_eq!(std::rc::Rc::strong_count(&v.mirrors), 1);
            assert!(!v.can_present_tab(tab));
            // This window's only tab cannot create another window but can
            // return to its original server session, even with the same name.
            assert_eq!(
                v.tab_destinations(s, cx),
                vec![(host_palette::TabDestination::Elsewhere(main.window_id(), source_id), "Development")]
            );
            assert!(
                !v.menu_items(crate::chrome::AppMenuCategory::File, w)
                    .iter()
                    .any(|m| m.command == Some(AppCommand::MoveTabToWindow))
            );
            assert!(v
                .palette_rows("Move Tab to New Window", w, cx)
                .iter()
                .all(|r| !matches!(
                    r.target,
                    palette_results::Target::Command(AppCommand::MoveTabToWindow)
                )));
            let metadata = (s.id, s.server_session_id.clone().unwrap(), own_handle(w));
            assert_eq!(v.find_bars.len(), 1);
            assert!(matches!(&v.overlay, ActiveOverlay::Find { pane: id, query }
                if *id == pane.id && query == "移走" && v.palette_query.selected(query) == (0..query.len())));
            assert!(v.palette_query.can_undo());
            v.replace_text_in_range(None, "changed", w, cx);
            assert!(matches!(&v.overlay, ActiveOverlay::Find { query, .. } if query == "changed"));
            v.close_find(pane.id);
            cx.notify();
            metadata
        })
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions.len(), 1);
        assert_eq!(v.active_session, source_id);
        assert_eq!(v.sessions[0].tabs.len(), 2);
        assert!(!v.sessions[0].panes.contains_key(&pane.id));
        assert!(!v.find_bars.contains_key(&pane.id));
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane: id, query }
            if *id == v.focused_pane().unwrap().id && query == "source"
                && v.palette_query.selected(query) == (0..query.len())));
        for id in v.find_bars.keys().copied().collect::<Vec<_>>() {
            v.close_find(id);
        }
        cx.notify();
        assert_eq!(std::rc::Rc::strong_count(&v.mirrors), 1);
    })
    .unwrap();
    let state = client.fetch_state().unwrap();
    assert_eq!(
        state
            .sessions
            .iter()
            .find(|s| s.session_id == sid)
            .unwrap()
            .windows
            .len(),
        1
    );
    assert!(state
        .sessions
        .iter()
        .any(|s| s.session_id != sid && s.windows.len() == 2));
    shot!(other_hwnd, "destination");
    shot!(hwnd, "source");
    client
        .call_rpc(
            "session.set_label",
            serde_json::json!({"session_id":sid,"label":"Review"}),
        )
        .unwrap();
    until!(
        "independent server notification",
        peer.update(cx, |v, _, _| v.sessions[0].name == "Review")
            .unwrap()
    );
    peer.update(cx, |v, w, cx| {
        assert_eq!(v.active_session, target);
        v.replace_text_in_range(None, "echo moved-$((9*7))", w, cx);
    })
    .unwrap();
    gpui::AnyWindowHandle::from(peer)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx)
        })
        .unwrap();
    until!("moved PTY responds", pane.search("moved-63").total() > 0);
    shot!(other_hwnd, "input");
    peer.update(cx, |v, w, cx| v.execute_command(AppCommand::NewTab, w, cx))
        .unwrap();
    until!("new tab in moved session", peer.update(cx, |v, _, _| {
        v.sessions[0].tabs.len() == 2 && !v.tab_strip.running()
    }).unwrap());
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.sessions[0].name, "Development");
        assert_eq!(v.sessions[0].tabs.len(), 2);
    })
    .unwrap();
    shot!(other_hwnd, "new-tab");
    peer.update(cx, |v, w, cx| {
        v.execute_command(AppCommand::CloseWindow, w, cx)
    })
    .unwrap();
    until!(
        "independent window closed",
        peer.update(cx, |_, _, _| ()).is_err()
    );
    assert!(client.is_connected());
    let here = view
        .update_in(cx, |v, w, cx| {
            w.activate_window();
            v.focus_handle.focus(w);
            let p = v.focused_pane().unwrap();
            v.replace_text_in_range(None, "echo original-$((8*8))", w, cx);
            p
        })
        .unwrap();
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
        .unwrap();
    until!(
        "source PTY survived close",
        here.search("original-64").total() > 0
    );
    shot!(hwnd, "closed");
    eprintln!("Window move preserved the live PTY and server events, isolated new tabs and survived destination close");
    view.update_in(cx, |v, _, cx| {
        for s in &mut v.sessions {
            s.detach_all();
        }
        v.sessions = previous.sessions;
        v.active_session = previous.active;
        v.local_server = previous.local;
        v.prefs = previous.prefs;
        cx.notify();
    })
    .unwrap();
    client.disconnect();
    previous.server.stop();
    wait!(300);

    // With no server there is no mirror. Dragging transfers the live local tab.
    let mut session = SessionModel::new_local("Local".into(), None).unwrap();
    session.new_tab().unwrap();
    let local_tab = session.selected_tab;
    let local_pane = session.focused_pane().unwrap();
    let (sessions, active, prefs) = view
        .update_in(cx, |v, w, cx| {
            let active = std::mem::replace(&mut v.active_session, session.id);
            let sessions = std::mem::replace(&mut v.sessions, vec![session]);
            let prefs = v.prefs.clone();
            v.prefs.tab_style = TabStyle::Above;
            assert!(!v.can_mirror_tabs());
            w.activate_window();
            v.focus_handle.focus(w);
            cx.notify();
            (sessions, active, prefs)
        })
        .unwrap();
    wait!(820);
    drag_out(view, cx).await;
    let peer = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != main.window_id())
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("missing local window");
    peer.update(cx, |v, w, cx| {
        assert_eq!(v.sessions.len(), 1);
        assert_eq!(v.sessions[0].tabs.len(), 1);
        assert_eq!(v.sessions[0].selected_tab, local_tab);
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &local_pane));
        v.replace_text_in_range(None, "echo local-$((5*11))", w, cx);
    })
    .unwrap();
    gpui::AnyWindowHandle::from(peer)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx)
        })
        .unwrap();
    until!(
        "local PTY responds",
        local_pane.search("local-55").total() > 0
    );
    peer.update(cx, |v, w, cx| {
        v.execute_command(AppCommand::CloseWindow, w, cx)
    })
    .unwrap();
    until!(
        "local window closed",
        peer.update(cx, |_, _, _| ()).is_err()
    );
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.sessions.len(), 1);
        assert_eq!(v.sessions[0].tabs.len(), 1);
        assert_ne!(v.sessions[0].selected_tab, local_tab);
        assert!(!v.sessions[0].panes.contains_key(&local_pane.id));
        v.sessions = sessions;
        v.active_session = active;
        v.prefs = prefs;
        cx.notify();
    })
    .unwrap();
    eprintln!("Window move via mouse preserved the local PTY and left only the original tab");
}

pub(super) async fn drag_out(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    // Tear off the selected tab using the same mouse path as a real drop.
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let (mirror, size) = view
        .update_in(cx, |v, w, cx| {
            let mirror = v.can_mirror_tabs();
            v.prefs.motion = if mirror {
                crate::config::Motion::Natural
            } else {
                crate::config::Motion::Off
            };
            v.prefs.pane_style = PaneStyle::Comfortable;
            cx.notify();
            (mirror, w.viewport_size())
        })
        .unwrap();
    cx.background_executor()
        .timer(Duration::from_millis(390))
        .await;
    let center = view
        .update_in(cx, |v, _, _| {
            let selected = v.active_session().unwrap().selected_tab;
            v.close_anchors
                .frame(selected)
                .expect("selected tab visible")
                .center()
        })
        .unwrap();
    // Hold 30 points left of centre. Placement must follow the centre of
    // the entire card, even when the mouse is near a label's leading edge.
    let (x, y) = (f32::from(center.x) - 30., f32::from(center.y));
    target.send(WM_MOUSEMOVE, x, y, false);
    target.send(WM_LBUTTONDOWN, x, y, true);
    cx.background_executor()
        .timer(Duration::from_millis(85))
        .await;
    target.send(WM_MOUSEMOVE, x + 8., y + 8., true);
    cx.background_executor()
        .timer(Duration::from_millis(100))
        .await;
    target.send(WM_MOUSEMOVE, 640., 230., true);
    cx.background_executor()
        .timer(Duration::from_millis(190))
        .await;
    assert!(
        view.update_in(cx, |v, _, _| v.tab_drag.detached()).unwrap(),
        "expected a tear-off card"
    );
    use windows_sys::Win32::{
        Foundation::POINT,
        UI::WindowsAndMessaging::{
            GetLayeredWindowAttributes, GetWindowLongPtrW, IsWindowVisible, GWL_EXSTYLE,
            WS_EX_LAYERED,
        },
    };
    cx.background_executor()
        .timer(Duration::from_millis(420))
        .await;
    let name = if mirror {
        "window-move-preview"
    } else {
        "window-move-local-preview"
    };
    cx.background_executor()
        .spawn(async move { capture(target.hwnd, name) })
        .await;
    let mut expected = POINT {
        x: (670. * target.scale).round() as i32,
        y: (230. * target.scale).round() as i32,
    };
    unsafe {
        assert_ne!(ClientToScreen(target.hwnd as _, &mut expected), 0);
    }
    let animated = mirror && !crate::config::reduce_motion();
    if animated {
        tearoff::REVEAL_SAMPLE.set(Some(0.));
    }
    target.send(WM_LBUTTONUP, 640., 230., false);
    let main = cx.window_handle().window_id();
    let start = std::time::Instant::now();
    let mut samples = Vec::new();
    let mut first = None;
    let (dest, active) = loop {
        assert!(start.elapsed() < Duration::from_secs(6), "missing tear-off");
        cx.background_executor()
            .timer(Duration::from_millis(12))
            .await;
        let peer = cx
            .update(|_, cx| {
                cx.windows()
                    .into_iter()
                    .filter(|win| win.window_id() != main)
                    .find_map(|win| win.downcast::<FugueWorkspace>())
            })
            .unwrap();
        let Some(peer) = peer else {
            continue;
        };
        let (t, active) = peer
            .update(cx, |_, w, _| (LightTarget::new(w), w.is_window_active()))
            .unwrap();
        unsafe {
            if IsWindowVisible(t.hwnd as _) == 0 {
                continue;
            }
            let mut alpha = 0;
            if GetLayeredWindowAttributes(
                t.hwnd as _,
                std::ptr::null_mut(),
                &mut alpha,
                std::ptr::null_mut(),
            ) != 0
            {
                samples.push(alpha);
            }
        }
        if first.is_none() && animated {
            for (age, expected_alpha, opacity, name) in [
                (0., 1., 1, "window-move-release"),
                (0.05, 0.421875, 114, "window-move-fading"),
                (0.20, 0., 249, "window-move-revealed"),
            ] {
                tearoff::REVEAL_SAMPLE.set(Some(age));
                cx.background_executor()
                    .timer(Duration::from_millis(145))
                    .await;
                let alpha = view
                    .update_in(cx, |v, _, _| v.retiring_tab.as_ref().map(|c| c.alpha))
                    .unwrap();
                assert_eq!(
                    alpha,
                    (expected_alpha > 0.).then_some(expected_alpha),
                    "retiring card at {age}"
                );
                let mut actual = 0u8;
                unsafe {
                    assert_ne!(
                        GetLayeredWindowAttributes(
                            t.hwnd as _,
                            std::ptr::null_mut(),
                            &mut actual,
                            std::ptr::null_mut()
                        ),
                        0
                    );
                }
                eprintln!("Window handoff {age:.3}s, preview {alpha:?}, destination {actual}");
                assert!((i32::from(actual) - opacity).abs() <= 1);
                cx.background_executor()
                    .spawn(async move { capture(target.hwnd, name) })
                    .await;
            }
            tearoff::REVEAL_SAMPLE.set(None);
        } else if !animated {
            view.update_in(cx, |v, _, _| assert!(v.retiring_tab.is_none()))
                .unwrap();
        }
        if first.get_or_insert_with(std::time::Instant::now).elapsed() >= Duration::from_millis(650)
        {
            break (t, active);
        }
    };
    let mut origin = POINT { x: 0, y: 0 };
    let mut client: RECT = unsafe { std::mem::zeroed() };
    unsafe {
        assert_ne!(ClientToScreen(dest.hwnd as _, &mut origin), 0);
        assert_ne!(GetClientRect(dest.hwnd as _, &mut client), 0);
        assert_eq!(
            GetWindowLongPtrW(dest.hwnd as _, GWL_EXSTYLE) & WS_EX_LAYERED as isize,
            0
        );
    }
    let card_h = ((f32::from(size.height) - 54.) / 4.).floor() + 42.;
    let dx = origin.x + client.right / 2 - expected.x;
    let dy = origin.y + (card_h * dest.scale * 0.5).round() as i32 - expected.y;
    eprintln!(
        "Tear-off mirror={mirror} position error ({dx},{dy}), active={active}, alpha {samples:?}"
    );
    assert!(
        dx.abs() <= 2 && dy.abs() <= 2,
        "incorrect top edge or horizontal grip"
    );
    assert!((client.right as f32 - f32::from(size.width) * dest.scale).abs() <= 1.);
    assert!((client.bottom as f32 - f32::from(size.height) * dest.scale).abs() <= 1.);
    assert!(active);
    if animated {
        assert!(
            samples.iter().any(|a| *a > 0 && *a < 240) && samples.windows(2).all(|p| p[0] <= p[1])
        );
    } else {
        assert!(samples.is_empty());
    }
}
