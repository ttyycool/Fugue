//! Native local-pipe permissions, including server exit with the panel open.
use super::*;
use permissions::Report;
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
    macro_rules! shot {
        ($target:expr,$name:literal) => {{
            let hwnd = $target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! open {
        ($cmd:expr) => {{
            view.update_in(cx, |v, w, cx| {
                v.execute_command($cmd, w, cx);
                cx.notify();
            })
            .unwrap();
            wait!(450);
        }};
    }
    macro_rules! utility {
        () => {
            cx.update(|_, cx| permissions::handle(cx).expect("permission window"))
                .unwrap()
        };
    }
    let main = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! press {
        ($label:literal) => {{
            let (x, y) = onboarding::BUTTONS.with(|b| b.borrow()[$label]);
            main.click(x, y);
            wait!(450);
        }};
    }
    let _pointer = tile_roundtrip::FixturePointer::new(main);
    let (prefs, server, active) = view
        .update_in(cx, |v, w, cx| {
            let p = v.prefs.clone();
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.motion = Motion::Off;
            v.prefs.shortcuts = Default::default();
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.focus_handle.focus(w);
            cx.notify();
            (p, v.local_server.take(), v.active_session)
        })
        .unwrap();
    wait!(350);
    open!(AppCommand::OpenCommandPalette);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Grant System Permissions", w, cx)
    })
    .unwrap();
    wait!(220);
    shot!(main, "permissions-command");
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
        .unwrap();
    wait!(800);
    let handle = utility!();
    let panel = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    // The utility is a separate HWND. The workspace guard cannot keep
    // desktop mouse-leave messages out of its synthetic caption gestures.
    let _panel_pointer = tile_roundtrip::FixturePointer::new(panel);
    let status = |cx: &mut gpui::AsyncWindowContext| {
        handle
            .update(cx, |p, _, cx| p.source.read(cx).report.clone())
            .unwrap()
    };
    assert_eq!(status(cx), Report::Offline);
    panel.send(WM_MOUSEMOVE, 361., 254., false);
    wait!(210);
    shot!(panel, "permissions-offline");
    for (x, y, drag) in [
        (20., 20., false),
        (43., 20., false),
        (66., 20., false),
        (113., 20., true),
        (283., 20., true),
        (505., 20., true),
        (240., 105., false),
    ] {
        panel.expect_hit(x, y, drag, cx).await;
    }
    cursor_roundtrip::release_caption(panel, 283., 20., true, cx).await;
    cursor_roundtrip::release_caption(panel, 505., 20., true, cx).await;
    cursor_roundtrip::release_caption(panel, 240., 105., false, cx).await;
    cursor_roundtrip::fixed_caption(panel, handle.into(), 283., 20., cx).await;
    panel.click(43., 20.);
    panel.click(66., 20.);
    wait!(260);
    open!(AppCommand::GrantPermissions);
    assert_eq!(utility!().window_id(), handle.window_id());
    assert_eq!(
        cx.update(|_, cx| cx
            .windows()
            .into_iter()
            .filter(|w| w.downcast::<permissions::Panel>().is_some())
            .count())
            .unwrap(),
        1
    );
    let (mut sandbox, client) = cx
        .background_executor()
        .spawn(async move {
            let mut s = host_roundtrip::Sandbox::new();
            let c = s.start();
            (s, c)
        })
        .await;
    view.update_in(cx, |v, _, cx| {
        v.local_server = Some(client.clone());
        cx.notify();
    })
    .unwrap();
    for _ in 0..26 {
        if status(cx) == Report::NotNeeded("Windows") {
            break;
        }
        wait!(180);
    }
    assert_eq!(status(cx), Report::NotNeeded("Windows"));
    panel.send(WM_MOUSEMOVE, 316., 210., false);
    wait!(220);
    shot!(panel, "permissions-windows");
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(main.hwnd as _);
    }
    wait!(360);
    shot!(panel, "permissions-inactive");
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(panel.hwnd as _);
    }
    wait!(240);
    {
        let _pointer = tile_roundtrip::FixturePointer::new(panel);
        panel.send(WM_MOUSEMOVE, 20., 20., false);
        wait!(200);
        shot!(panel, "permissions-hover");
        panel.send(WM_LBUTTONDOWN, 20., 20., true);
        wait!(180);
        shot!(panel, "permissions-pressed");
        tile_roundtrip::interrupted_close(cx, main, panel, "permissions-refocused").await;
        panel.send(WM_LBUTTONDOWN, 20., 20., true);
        wait!(100);
        handle.update(cx, |_, w, _| assert!(w.is_window_hovered())).unwrap();
    }
    panel.send(WM_MOUSEMOVE, 254., 240., true);
    panel.send(WM_LBUTTONUP, 254., 240., false);
    wait!(210);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(420);
    shot!(panel, "permissions-dark-zh");
    sandbox.stop();
    for _ in 0..30 {
        if status(cx) == Report::Offline {
            break;
        }
        wait!(185);
    }
    assert_eq!(status(cx), Report::Offline);
    wait!(230);
    shot!(panel, "permissions-disconnected");
    handle
        .update(cx, |p, _, cx| {
            p.source
                .update(cx, |m, cx| m.fixture_pipe(sandbox.pipe.clone(), cx))
        })
        .unwrap();
    let client = cx
        .background_executor()
        .spawn(async move {
            let c = sandbox.start();
            (sandbox, c)
        })
        .await;
    let (_sandbox, client) = client;
    // No replacement workspace connection is supplied until after the panel closes.
    for _ in 0..28 {
        if status(cx) == Report::NotNeeded("Windows") {
            break;
        }
        wait!(185);
    }
    assert_eq!(status(cx), Report::NotNeeded("Windows"));
    wait!(240);
    shot!(panel, "permissions-reconnected");
    // A temporary pipe can supply the Server form even when the workspace
    // has no attached client. Reuse the live utility monitor, then release
    // the settings reference before closing the last observer.
    let monitor_id = handle.update(cx, |p, _, _| p.source.entity_id()).unwrap();
    view.update_in(cx, |v, _, cx| {
        let old = std::mem::take(&mut v.services);
        let old_page = std::mem::replace(&mut v.settings_page, SettingsTab::Server);
        v.local_server = None;
        v.load_settings_if_needed(cx);
        let monitor = v.services.permissions.as_ref().expect("settings permission source");
        assert_eq!(monitor.entity_id(), monitor_id);
        assert_eq!(monitor.read(cx).report, Report::NotNeeded("Windows"));
        v.services.disconnected();
        assert!(v.services.permissions.is_none());
        v.services = old;
        v.settings_page = old_page;
    }).unwrap();
    assert_eq!(status(cx), Report::NotNeeded("Windows"));
    gpui::AnyWindowHandle::from(handle)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
        })
        .unwrap();
    wait!(520);
    assert!(handle.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, _, cx| {
        assert!(v
            .permission_source
            .as_ref()
            .and_then(|m| m.upgrade())
            .is_none());
        v.local_server = Some(client.clone());
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    open!(AppCommand::GrantPermissions);
    let extra = utility!();
    gpui::AnyWindowHandle::from(extra)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx)
        })
        .unwrap();
    wait!(480);
    assert!(extra.update(cx, |_, _, _| ()).is_err());
    open!(AppCommand::OpenOnboarding);
    press!("Continue");
    press!("Continue");
    wait!(580);
    let source = view
        .update_in(cx, |v, _, cx| {
            let m = v.guide_permissions.as_ref().unwrap();
            assert_eq!(m.read(cx).report, Report::NotNeeded("Windows"));
            m.entity_id()
        })
        .unwrap();
    shot!(main, "permissions-badge");
    press!("Grant…");
    wait!(450);
    let handle = utility!();
    let panel = handle
        .update(cx, |p, w, _| {
            assert_eq!(source, p.source.entity_id());
            LightTarget::new(w)
        })
        .unwrap();
    panel.click(20., 20.);
    wait!(500);
    assert!(handle.update(cx, |_, _, _| ()).is_err());
    press!("←");
    press!("←");
    press!("Skip for now");
    view.update_in(cx, |v, w, _| {
        assert!(v.guide_permissions.is_none());
        assert_eq!(v.active_session, active);
        assert!(v.focused_pane().is_some());
        assert!(v.focus_handle.is_focused(w));
        v.local_server = server;
    })
    .unwrap();
    // The fixture implementation of server_request records the requested
    // integration in memory and refuses to send settings writes to the server.
    let (previous, previous_page) = view
        .update_in(cx, |v, _, _| {
            (std::mem::take(&mut v.services), v.settings_page)
        })
        .unwrap();
    open!(AppCommand::OpenCommandPalette);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Install Fugue for Agents", w, cx)
    })
    .unwrap();
    wait!(230);
    shot!(main, "agents-install-command");
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
        .unwrap();
    wait!(680);
    let settings = view
        .update_in(cx, |v, _, _| {
            assert_eq!(v.settings_page, SettingsTab::Integrations);
            assert!(v.services.report.is_none());
            v.settings_window.unwrap()
        })
        .unwrap();
    let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    shot!(target, "agents-installing");
    wait!(1420);
    view.update_in(cx, |v, _, _| {
        assert!(v
            .services
            .report
            .as_ref()
            .unwrap()
            .agents
            .as_ref()
            .unwrap()
            .enabled());
    })
    .unwrap();
    shot!(target, "agents-installed");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(530);
    shot!(target, "agents-installed-dark-zh");
    target.click(20., 20.);
    wait!(530);
    assert!(settings.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, _, cx| {
        v.services = previous;
        v.settings_page = previous_page;
        v.prefs = prefs;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    client.disconnect();
    eprintln!(
        "Permissions verified local server, polling, singleton, titlebar, onboarding and focus"
    );
}
