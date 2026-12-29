//! Run Quit against disposable terminals through the real dialog and tray dispatcher.
use super::*;
use windows_sys::Win32::UI::{
    Input::KeyboardAndMouse::IsWindowEnabled,
    WindowsAndMessaging::{IsWindowVisible, WM_CLOSE},
};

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
    macro_rules! alert {
        () => {
            cx.update(|_, cx| quit_alert::handle(cx))
                .unwrap()
                .expect("quit alert")
        };
    }
    macro_rules! key {
        ($k:literal) => {
            gpui::AnyWindowHandle::from(alert!())
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx)
                })
                .unwrap()
        };
    }
    macro_rules! tray {
        ($action:expr) => {{
            cx.update(|_, cx| cx.defer(|cx| desktop::dispatch($action, cx)))
                .unwrap();
            wait!(500);
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(200);
            let hwnd = alert!().update(cx, |_, w, _| own_handle(w)).unwrap();
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("quit-alert-", $name)) })
                .await;
        }};
    }
    let main = cx.window_handle();
    let hwnd = cx.update(|w, _| own_handle(w)).unwrap();
    let enabled = |hwnd: isize| unsafe { IsWindowEnabled(hwnd as _) != 0 };
    let visible = |hwnd: isize| unsafe { IsWindowVisible(hwnd as _) != 0 };
    let first = alert!();
    assert!(!enabled(hwnd));
    assert_eq!(first.update(cx, |a, _, _| a.test_lines()).unwrap().len(), 2);
    tray!(TrayAction::NewWindow);
    assert_eq!(first.window_id(), alert!().window_id());
    assert_eq!(
        cx.update(|_, cx| cx
            .windows()
            .into_iter()
            .filter(|h| h.downcast::<FugueWorkspace>().is_some())
            .count())
            .unwrap(),
        1
    );
    let target = first.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let pointer = tile_roundtrip::FixturePointer::new(target);
    target.send(WM_MOUSEMOVE, 76., 180., false);
    target.send(WM_LBUTTONDOWN, 76., 180., true);
    shot!("pressed");
    target.send(WM_MOUSEMOVE, 155., 115., true);
    target.send(WM_LBUTTONUP, 155., 115., false);
    wait!(210);
    assert_eq!(first.window_id(), alert!().window_id());
    // Never let another mouse button release a pending Quit press.
    target.send(WM_MOUSEMOVE, 246., 183., false);
    target.send(WM_LBUTTONDOWN, 246., 183., true);
    wait!(120);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{WM_MBUTTONDOWN, WM_MBUTTONUP};
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(
                unsafe { PostMessageW(target.hwnd as _, msg, flags, target.position(246., 183.)) },
                0
            );
        }
    }
    shot!("quit-held");
    assert_eq!(first.window_id(), alert!().window_id());
    target.send(WM_MOUSEMOVE, 76., 180., true);
    shot!("quit-out");
    target.send(WM_LBUTTONUP, 76., 180., false);
    wait!(130);
    assert_eq!(first.window_id(), alert!().window_id());
    target.send(WM_MOUSEMOVE, 246., 183., false);
    target.send(WM_LBUTTONDOWN, 246., 183., true);
    wait!(130);
    // The owner must stay disabled during a loss of activation. Exercise
    // GPUI's real activation handler without focusing the user's windows.
    for active in [false, true] {
        use windows_sys::Win32::UI::WindowsAndMessaging::WM_ACTIVATE;
        assert_ne!(
            unsafe { PostMessageW(target.hwnd as _, WM_ACTIVATE, active as usize, 0) },
            0
        );
        wait!(230);
        assert_eq!(
            first.update(cx, |_, w, _| w.is_window_active()).unwrap(),
            active
        );
        assert!(!enabled(hwnd));
    }
    target.send(WM_LBUTTONUP, 246., 183., false);
    shot!("refocused");
    assert_eq!(first.window_id(), alert!().window_id());
    drop(pointer);
    eprintln!(
        "Quit press survived a middle release, canceled on cross-button release and on deactivation"
    );
    key!("tab");
    key!("ctrl-space");
    key!("ctrl-enter");
    key!("alt-enter");
    wait!(140);
    assert_eq!(first.window_id(), alert!().window_id());
    assert!(!enabled(hwnd));
    shot!("cancel");
    key!("enter");
    wait!(600);
    assert!(enabled(hwnd));
    assert!(first.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, w, _| {
        assert!(v.close_prompt.is_none());
        assert!(v.focus_handle.is_focused(w));
        assert!(w.is_window_active());
    })
    .unwrap();
    eprintln!(
        "Quit alert isolated tray actions, Tab and Return cancelled and restored terminal focus"
    );

    // Quitting from the tray while hidden must not open the hidden workspace.
    cx.update(|w, cx| hotkey::set_visibility(w, cx, Some(false)))
        .unwrap();
    wait!(350);
    assert!(!visible(hwnd));
    tray!(TrayAction::Quit);
    assert!(!visible(hwnd));
    let hidden = alert!().update(cx, |_, w, _| own_handle(w)).unwrap();
    assert!(visible(hidden));
    assert_ne!(unsafe { PostMessageW(hidden as _, WM_CLOSE, 0, 0) }, 0);
    wait!(580);
    assert!(!visible(hwnd) && enabled(hwnd));
    assert!(
        view.update_in(cx, |v, _, _| v.close_prompt.is_none())
            .unwrap()
    );
    cx.update(|w, cx| hotkey::show(w, cx)).unwrap();
    wait!(360);
    eprintln!(
        "Quit alert remained visible while the workspace stayed hidden, native close cancelled"
    );

    let mut other = SessionModel::new_local("Build".into(), None).unwrap();
    for _ in 0..5 {
        other.new_tab().unwrap();
    }
    let remote = TerminalPane::fixture_focus();
    let mut report = BlockActivity::idle(0);
    report.phase = Phase::Blocked;
    *remote.0.activity.lock().unwrap() = Some(report.clone());
    let hosted = SessionModel::local_with_pane("Survives".into(), remote.0.clone()).unwrap();
    let (prefs, seed) = view
        .update_in(cx, |v, _, _| {
            let prefs = v.prefs.clone();
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            (prefs, v.independent_seed(vec![other, hosted]))
        })
        .unwrap();
    let peer = cx
        .update(|_, cx| desktop::open_peer(seed, None, cx).unwrap())
        .unwrap();
    wait!(1000);
    let (peer_hwnd, late) = peer
        .update(cx, |v, w, _| {
            let s = &v.sessions[0];
            assert_eq!(s.tabs.len(), 6);
            for t in &s.tabs[..5] {
                *s.panes[&t.focused_pane].activity.lock().unwrap() = Some(report.clone());
            }
            (own_handle(w), s.focused_pane().unwrap())
        })
        .unwrap();
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::QuitFugue, w, cx)
    })
    .unwrap();
    wait!(560);
    let alert = alert!();
    let lines = alert.update(cx, |a, _, _| a.test_lines()).unwrap();
    assert_eq!(lines.len(), 7);
    assert!(lines.last().unwrap().contains('1'), "{lines:?}");
    assert!(!enabled(peer_hwnd) && !enabled(hwnd));
    shot!("many");
    // A new busy program requires another decision instead of silently quitting.
    *late.activity.lock().unwrap() = Some(report);
    key!("enter");
    wait!(370);
    let lines = alert.update(cx, |a, _, _| a.test_lines()).unwrap();
    assert!(lines.last().unwrap().contains('2'), "{lines:?}");
    shot!("changed");
    // When several jobs finish and another changes state, the rechecked
    // alert should shrink to its remaining rows and keep Cancel selected.
    peer.update(cx, |v, _, _| {
        let s = &v.sessions[0];
        for t in &s.tabs[..5] {
            *s.panes[&t.focused_pane].activity.lock().unwrap() = None;
        }
    })
    .unwrap();
    late.activity.lock().unwrap().as_mut().unwrap().phase = Phase::Working;
    key!("tab");
    key!("enter");
    wait!(530);
    let lines = alert.update(cx, |a, _, _| a.test_lines()).unwrap();
    assert_eq!(lines.len(), 3);
    shot!("shorter");
    key!("escape");
    wait!(530);
    assert!(enabled(hwnd) && enabled(peer_hwnd));
    assert!(alert.update(cx, |_, _, _| ()).is_err());
    peer.update(cx, |v, w, cx| {
        for s in &v.sessions {
            for p in s.panes.values() {
                *p.activity.lock().unwrap() = None;
            }
        }
        v.execute_command(AppCommand::CloseWindow, w, cx)
    })
    .unwrap();
    wait!(530);
    assert!(peer.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, w, cx| {
        v.prefs = prefs;
        assert!(v.close_prompt.is_none());
        assert_eq!(main.window_id(), v.window_id);
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    wait!(400);
    eprintln!(
        "Quit alert counted local programs across both windows, excluded server PTY, rechecked new activity and unlocked both on Escape"
    );
}
