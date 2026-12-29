//! Exercise the welcome tab through the command palette and native pointer events.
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
    macro_rules! key {
        ($k:literal) => {{
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx))
                .unwrap();
            wait!(145);
        }};
    }
    macro_rules! inspect {
        ($f:expr) => {
            view.update_in(cx, |v, _, _| ($f)(v)).unwrap()
        };
    }
    wait!(400);
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    unsafe {
        windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(t.hwnd as _);
    }
    t.send(WM_MOUSEMOVE, 620., 360., false);
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = t.hwnd;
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
            wait!(290);
        }};
    }
    use onboarding::Page::*;
    let (active, prefs, server) = view
        .update_in(cx, |v, _, cx| {
            let prefs = v.prefs.clone();
            v.prefs.language = Language::English;
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.motion = crate::config::Motion::Off;
            v.prefs.tab_style = TabStyle::Above;
            v.prefs.pane_style = PaneStyle::Comfortable;
            v.prefs.light_theme_id = "lavender-postcard".into();
            v.prefs.dark_theme_id = "merino-dark".into();
            v.prefs.shortcuts = Default::default();
            cx.notify();
            (v.active_session, prefs, v.local_server.take())
        })
        .unwrap();
    let page = |v: &FugueWorkspace| v.guide_tab().map(|id| v.guides[&id].page);
    macro_rules! click {
        ($x:expr,$y:expr) => {{
            t.click($x as f32, $y as f32);
            wait!(340);
        }};
    }
    open!(AppCommand::OpenCommandPalette);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "Open Onboarding Session", w, cx)
    })
    .unwrap();
    wait!(210);
    shot!("onboarding-command");
    key!("enter");
    wait!(450);
    assert_eq!(inspect!(page), Some(Welcome));
    assert!(inspect!(|v: &FugueWorkspace| v.focused_pane().is_none()));
    key!("ctrl-enter");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.active_session().unwrap().panes.len()),
        1
    );
    shot!("onboarding-welcome");
    macro_rules! press {
        ($label:expr) => {{
            let (x, y) = onboarding::BUTTONS.with(|b| b.borrow()[$label]);
            eprintln!("Guide {} at {x}, {y}", $label);
            click!(x, y);
        }};
    }
    let (next_x, next_y) = onboarding::BUTTONS.with(|b| b.borrow()["Continue"]);
    let (skip_x, skip_y) = onboarding::BUTTONS.with(|b| b.borrow()["Skip for now"]);
    t.send(WM_LBUTTONDOWN, next_x, next_y, true);
    t.send(WM_MOUSEMOVE, skip_x, skip_y, true);
    t.send(WM_LBUTTONUP, skip_x, skip_y, false);
    wait!(180);
    assert_eq!(inspect!(page), Some(Welcome));
    // Freeze a real rendered frame so the check is independent of GPU and capture latency.
    let animate = !crate::config::reduce_motion();
    if animate {
        view.update_in(cx, |v, _, cx| {
            let id = v.guide_tab().unwrap();
            v.prefs.motion = crate::config::Motion::Snappy;
            v.guides.get_mut(&id).unwrap().fixture_elapsed = Some(Duration::from_millis(60));
            cx.notify();
        })
        .unwrap();
    }
    press!("Continue");
    if animate {
        shot!("onboarding-crossfade");
        click!(next_x, next_y);
        assert_eq!(inspect!(page), Some(Appearance));
        assert_eq!(
            inspect!(|v: &FugueWorkspace| v.prefs.tab_style),
            TabStyle::Above
        );
        view.update_in(cx, |v, _, cx| {
            let id = v.guide_tab().unwrap();
            v.guides.get_mut(&id).unwrap().fixture_elapsed = None;
            v.prefs.motion = crate::config::Motion::Off;
            cx.notify();
        })
        .unwrap();
        wait!(240);
    }
    shot!("onboarding-appearance");
    assert_eq!(inspect!(page), Some(Appearance));
    t.send(WM_LBUTTONDOWN, 624., 356., true);
    t.send(WM_MOUSEMOVE, 538., 356., true);
    t.send(WM_LBUTTONUP, 538., 356., false);
    wait!(190);
    assert!(!inspect!(|v: &FugueWorkspace| v.prefs.dark_mode));
    click!(515, 630);
    assert_ne!(
        inspect!(|v: &FugueWorkspace| v.prefs.light_theme_id.clone()),
        "lavender-postcard"
    );
    click!(761, 630);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.prefs.light_theme_id.clone()),
        "lavender-postcard"
    );
    click!(624, 356);
    assert!(inspect!(|v: &FugueWorkspace| v.prefs.dark_mode));
    shot!("onboarding-appearance-dark");
    // Leave the strip while held. A mouse-up with no final move still
    // determines the offset, and dragging must never apply a theme.
    t.send(WM_MOUSEMOVE, 508., 643., false);
    wait!(180);
    let (x, y, offset, _) = inspect!(|v: &FugueWorkspace| v.theme_thumb(true));
    assert_eq!(offset, 0.);
    t.left_down(x, y);
    t.send(WM_MOUSEMOVE, 918., y + 33., true);
    wait!(190);
    let (_, _, offset, held) = inspect!(|v: &FugueWorkspace| v.theme_thumb(true));
    assert!(held && offset == 1.);
    shot!("onboarding-theme-grip");
    t.left_up(918., y + 33.);
    wait!(195);
    shot!("onboarding-theme-end");
    t.send(WM_MOUSEMOVE, 782., 643., false);
    wait!(150);
    let (x, y, _, _) = inspect!(|v: &FugueWorkspace| v.theme_thumb(true));
    t.left_down(x, y);
    t.left_up(365., y);
    wait!(195);
    let (_, _, offset, held) = inspect!(|v: &FugueWorkspace| v.theme_thumb(true));
    assert!(!held && offset == 0.);
    assert_eq!(inspect!(|v: &FugueWorkspace| v.prefs.dark_theme_id.clone()), "merino-dark");
    click!(791, 505);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.prefs.tab_style),
        TabStyle::Right
    );
    t.expect_hit(470., 24., true, cx).await;
    t.expect_hit(470., 505., false, cx).await;
    shot!("onboarding-right");
    open!(AppCommand::TabStyleAbove);
    click!(538, 356);
    assert!(!inspect!(|v: &FugueWorkspace| v.prefs.dark_mode));
    press!("←");
    assert_eq!(inspect!(page), Some(Welcome));
    press!("Continue");
    press!("Continue");
    shot!("onboarding-integrations");
    assert_eq!(inspect!(page), Some(Integrations));
    // The corner is within the 30pt bounding box, outside the painted circle.
    let (bx, by) = onboarding::BUTTONS.with(|b| b.borrow()["←"]);
    let corner = (bx - 13., by - 13.);
    t.left_down(corner.0, corner.1);
    t.left_up(bx, by);
    wait!(160);
    assert_eq!(inspect!(page), Some(Integrations));
    t.left_down(bx, by);
    wait!(160);
    shot!("onboarding-back-held");
    t.send(WM_MOUSEMOVE, corner.0, corner.1, true);
    wait!(160);
    shot!("onboarding-back-corner");
    t.left_up(corner.0, corner.1);
    wait!(160);
    assert_eq!(inspect!(page), Some(Integrations));
    press!("Install");
    shot!("onboarding-offline");
    press!("Continue");
    shot!("onboarding-migration");
    assert_eq!(inspect!(page), Some(Migration));
    press!("Continue");
    assert_eq!(inspect!(page), Some(Migration));
    let (_, y) = onboarding::BUTTONS.with(|b| b.borrow()["Continue"]);
    t.send(WM_LBUTTONDOWN, 534., y - 203., true);
    wait!(170);
    shot!("onboarding-agent-held");
    t.send(WM_MOUSEMOVE, 840., y - 203., true);
    wait!(170);
    shot!("onboarding-agent-out");
    t.send(WM_LBUTTONUP, 840., y - 203., false);
    wait!(150);
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.guides[&v.guide_tab().unwrap()].agent),
        None
    );
    t.send(WM_LBUTTONDOWN, 534., y - 203., true);
    t.send(WM_MOUSEMOVE, 840., y - 203., true);
    t.send(WM_MOUSEMOVE, 534., y - 203., true);
    t.send(WM_LBUTTONUP, 534., y - 203., false);
    wait!(240);
    shot!("onboarding-codex");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.guides[&v.guide_tab().unwrap()].agent),
        Some(1)
    );
    click!(840, y - 203.);
    shot!("onboarding-skip");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.guides[&v.guide_tab().unwrap()].agent),
        Some(4)
    );
    press!("Continue");
    assert_eq!(inspect!(page), Some(Done));
    shot!("onboarding-done");
    press!("Return to Migration");
    assert_eq!(inspect!(page), Some(Migration));
    click!(534, y - 203.);
    press!("Copy Prompt");
    shot!("onboarding-copied");
    press!("Continue");
    assert_eq!(inspect!(page), Some(Done));
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.active_session().unwrap().tabs.len()),
        2
    );
    press!("Apply Key Bindings");
    shot!("onboarding-missing");
    let draft = inspect!(|v: &FugueWorkspace| v.guides[&v.guide_tab().unwrap()].draft.clone());
    assert_eq!(draft.parent(), FuguePreferences::config_path().parent());
    std::fs::write(&draft, r#"{"splitBestFit":"ctrl-alt-f8"}"#).unwrap();
    press!("Apply Key Bindings");
    assert_eq!(
        inspect!(|v: &FugueWorkspace| v.prefs.shortcuts.display(AppCommand::SplitBestFit, "")),
        "Ctrl+Alt+F8"
    );
    shot!("onboarding-applied");
    press!("Start Using Fugue");
    assert!(inspect!(|v: &FugueWorkspace| v.focused_pane().is_some()
        && v.active_session()
            .unwrap()
            .active_tab()
            .unwrap()
            .label
            .as_deref()
            == Some("Migrate with Codex")));
    shot!("onboarding-retained");
    view.update_in(cx, |v, w, cx| {
        v.close_session_or_window(v.active_session, w, cx);
        v.active_session = active;
        cx.notify();
    })
    .unwrap();
    assert_eq!(inspect!(page), None);
    open!(AppCommand::OpenOnboarding);
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    wait!(360);
    eprintln!("Guide interactions verified. Crossfade {animate}, cross-button release, disabled button, drag out, reentry, skip, draft and retained tab.");
    shot!("onboarding-welcome-zh");
    press!("Skip for now");
    assert_eq!(inspect!(|v: &FugueWorkspace| v.active_session), active);
    view.update_in(cx, |v, _, cx| {
        v.prefs = prefs;
        v.prefs.save();
        v.local_server = server;
        v.active_session = active;
        cx.notify();
    })
    .unwrap();
}
