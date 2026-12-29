//! Cross-window session and tab discovery through the real palette and popover.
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
    macro_rules! until {
        ($label:literal, $ready:expr) => {{
            let start = std::time::Instant::now();
            while !($ready) {
                assert!(start.elapsed() < Duration::from_secs(8), "{}", $label);
                wait!(90);
            }
        }};
    }
    macro_rules! keys {
        ($keys:literal) => {{
            for key in $keys.split_whitespace() {
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                    .unwrap();
            }
            wait!(240);
        }};
    }
    macro_rules! shot {
        ($hwnd:expr, $name:literal) => {{
            wait!(300);
            let hwnd = $hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    let (here, local, seed, bounds) = view
        .update_in(cx, |v, w, cx| {
            (
                own_handle(w),
                v.active_session,
                v.seed(),
                FugueWorkspace::next_window_bounds(w, cx),
            )
        })
        .unwrap();
    let mirror = cx
        .update(|_, cx| desktop::open_peer(seed, Some(bounds), cx))
        .unwrap()
        .unwrap();
    wait!(430);
    let (seed, build, tab, pane) = view
        .update_in(cx, |v, _, _| {
            let mut s = SessionModel::new_local("Nimbus CI".into(), None).unwrap();
            let pane = s.focused_pane().unwrap();
            let tab = s.selected_tab;
            s.tabs[0].label =
                Some("Lighthouse 构建与测试 • release candidates for Windows and macOS".into());
            s.new_tab().unwrap();
            s.collapsed = true;
            s.remote_host_name = Some("Studio".into());
            let build = s.id;
            let active = SessionModel::new_local("Orbit".into(), None).unwrap();
            (v.independent_seed(vec![active, s]), build, tab, pane)
        })
        .unwrap();
    let peer = cx
        .update(|_, cx| desktop::open_peer(seed, Some(bounds), cx))
        .unwrap()
        .unwrap();
    wait!(580);
    let other = peer
        .update(cx, |v, w, cx| {
            assert_ne!(v.active_session, build);
            v.execute_command(AppCommand::OpenSettings, w, cx);
            cx.notify();
            own_handle(w)
        })
        .unwrap();
    until!(
        "peer settings presented",
        peer.update(cx, |v, _, _| v.settings_window.is_some()).unwrap()
    );
    let settings = peer.update(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
    until!(
        "settings became key",
        settings.update(cx, |_, w, _| w.is_window_active()).unwrap()
    );
    peer.update(cx, |v, _, cx| {
        v.focus_search(true);
        v.insert_search("font");
        cx.notify();
    })
    .unwrap();
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    until!(
        "source activated",
        cx.update(|w, _| w.is_window_active()).unwrap()
    );
    view.update_in(cx, |v, _, cx| {
        let all = v.open_sessions(cx);
        assert_eq!(
            all.iter().map(|s| s.name.as_str()).collect::<Vec<_>>(),
            ["regression", "Orbit", "Nimbus CI"]
        );
        assert_eq!(all[0].id, local);
    })
    .unwrap();
    keys!("ctrl-k");
    shot!(here, "directory-windows");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Nimbus CI", w, cx)
    })
    .unwrap();
    shot!(here, "directory-exact");
    keys!("enter");
    until!(
        "other session focused",
        peer.update(cx, |v, w, _| w.is_window_active()
            && v.active_session == build)
            .unwrap()
    );
    peer.update(cx, |v, w, _| {
        assert_ne!(v.active_session().unwrap().selected_tab, tab);
        assert_eq!(v.settings_window.unwrap().window_id(), settings.window_id());
        assert_eq!(v.search.query, "font");
        assert!(!v.destination_blocked());
        assert!(v.resize_context(w).is_some());
        w.minimize_window();
    })
    .unwrap();
    until!("target minimized", unsafe {
        windows_sys::Win32::UI::WindowsAndMessaging::IsIconic(other as _) != 0
    });
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    until!(
        "source restored",
        cx.update(|w, _| w.is_window_active()).unwrap()
    );
    keys!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Nimbus CI", w, cx);
        let rows = v.palette_rows("Nimbus CI", w, cx);
        assert_eq!(rows.len(), 1);
        assert_eq!(
            rows[0].target,
            palette_results::Target::Session(build, None)
        );
    })
    .unwrap();
    shot!(here, "directory-session");
    keys!("ctrl-a");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Lighthouse", w, cx);
        let rows = v.palette_rows("Lighthouse", w, cx);
        assert_eq!(rows.len(), 1);
        assert_eq!(
            rows[0].target,
            palette_results::Target::Session(build, Some(tab))
        );
        assert_eq!(rows[0].detail, "Nimbus CI");
        assert!(rows[0].subtitle.starts_with("Nimbus CI · "));
    })
    .unwrap();
    shot!(here, "directory-tab");
    keys!("enter");
    until!(
        "minimized tab received keyboard focus",
        peer.update(cx, |v, w, _| {
            let session = v.active_session().unwrap();
            w.is_window_active()
                && !session.collapsed
                && session.selected_tab == tab
                && v.terminal_focus.owns(&pane)
        })
        .unwrap()
    );
    peer.update(cx, |v, w, cx| {
        v.replace_text_in_range(None, "echo destination-$((7*8))", w, cx)
    })
    .unwrap();
    gpui::AnyWindowHandle::from(peer)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx)
        })
        .unwrap();
    until!(
        "keyboard input reached destination",
        pane.search("destination-56").total() > 0
    );
    shot!(other, "directory-restored");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.active_session, local);
        assert_eq!(v.sessions.len(), 1);
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(
            v.focused_pane().unwrap().search("destination-56").total(),
            0
        );
    })
    .unwrap();
    // Make another workspace the most recent one before closing Settings.
    // Its Ctrl-W must restore the owner, including the newly selected pane.
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    until!(
        "source active before closing settings",
        cx.update(|w, _| w.is_window_active()).unwrap()
    );
    settings.update(cx, |_, w, cx| hotkey::show(w, cx)).unwrap();
    until!(
        "same settings window reactivated",
        settings.update(cx, |_, w, _| w.is_window_active()).unwrap()
    );
    gpui::AnyWindowHandle::from(settings)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx)
        })
        .unwrap();
    until!(
        "closing settings restores its owner",
        peer.update(cx, |v, w, _| {
            v.settings_window.is_none()
                && w.is_window_active()
                && v.terminal_focus.owns(&pane)
                && v.search.query == "font"
        })
        .unwrap()
    );
    peer.update(cx, |_, w, cx| close_native(w, cx)).unwrap();
    until!(
        "independent window closed",
        peer.update(cx, |_, _, _| ()).is_err()
    );
    mirror.update(cx, |_, w, cx| close_native(w, cx)).unwrap();
    until!("mirror closed", mirror.update(cx, |_, _, _| ()).is_err());
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    until!(
        "source regained focus",
        cx.update(|w, _| w.is_window_active()).unwrap()
    );
    keys!("ctrl-shift-p");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.open_sessions(cx).len(), 1);
        assert!(v.palette_rows("Lighthouse", w, cx).is_empty());
        v.palette_select(palette_results::Target::Session(build, Some(tab)), w, cx);
        assert_eq!(v.active_session, local);
        assert!(matches!(v.overlay, ActiveOverlay::CommandPalette { .. }));
    })
    .unwrap();
    keys!("escape");
    eprintln!("Cross-window directory passed mirror deduplication, exact name, hidden session, minimized tab, PTY input and stale target");
}
