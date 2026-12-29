//! Settings flow both ways across independent workspace windows.
use super::*;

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
    macro_rules! shot {
        ($hwnd:expr,$name:literal) => {{
            wait!(350);
            let hwnd = $hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, concat!("shared-", $name)) })
                .await;
        }};
    }
    let main = cx.window_handle();
    let (prefs, first, hwnd) = view
        .update_in(cx, |v, w, cx| {
            let original = (v.prefs.clone(), v.active_session, own_handle(w));
            v.prefs.motion = Motion::Off;
            v.prefs.language = Language::English;
            v.prefs.preserve_sidebar_width = true;
            v.execute_command(AppCommand::TabStyleAbove, w, cx);
            v.execute_command(AppCommand::FontReset, w, cx);
            v.execute_command(AppCommand::SetColorScheme(Some(false)), w, cx);
            v.execute_command(AppCommand::NewWindow, w, cx);
            original
        })
        .unwrap();
    wait!(800);
    let peer = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| w.window_id() != main.window_id())
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("independent workspace");
    let (other, second, pane) = peer
        .update(cx, |v, w, cx| {
            assert_ne!(v.active_session, first);
            assert_eq!(std::rc::Rc::strong_count(&v.mirrors), 1);
            v.execute_command(AppCommand::TabStyleRight, w, cx);
            v.execute_command(AppCommand::ToggleColorScheme, w, cx);
            for _ in 0..4 {
                v.execute_command(AppCommand::FontLarger, w, cx);
            }
            v.prefs.sidebar_width = 277.;
            v.prefs.save_sidebar_width();
            (own_handle(w), v.active_session, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(300);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.active_session, first);
        assert!(
            v.prefs.dark_mode && v.prefs.font_size == 16. && v.prefs.tab_style == TabStyle::Right
        );
        assert_ne!(v.prefs.sidebar_width, 277.);
        assert!(v.prefs.sidebar_visible);
        v.execute_command(AppCommand::ToggleSidebar, w, cx);
    })
    .unwrap();
    shot!(hwnd, "collapsed");
    shot!(other, "expanded");
    peer.update(cx, |v, w, cx| {
        assert!(v.prefs.sidebar_visible && v.prefs.sidebar_width == 277.);
        let action = *crate::shortcuts::ACTIONS
            .iter()
            .find(|a| a.command == AppCommand::ToggleTabStyle)
            .unwrap();
        v.prefs.shortcuts = v.prefs.shortcuts.edited(
            action,
            crate::shortcuts::Edit::Bind(None, "alt-shift-j".into()),
        );
        v.execute_command(AppCommand::FontLarger, w, cx);
    })
    .unwrap();
    wait!(200);
    let disk = FuguePreferences::load();
    assert!(!disk.sidebar_visible && disk.sidebar_width == 277. && disk.font_size == 17.);
    // Width was last edited in the second window. Create a third from the
    // first one, which still has its own 240 point sidebar.
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::NewWindow, w, cx)
    })
    .unwrap();
    wait!(720);
    let third = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|w| {
                    w.window_id() != main.window_id()
                        && w.window_id() != gpui::AnyWindowHandle::from(peer).window_id()
                })
                .find_map(|w| w.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("third workspace");
    third
        .update(cx, |v, w, cx| {
            assert!(v.active_session != first && v.active_session != second);
            assert!(!v.prefs.sidebar_visible && v.prefs.sidebar_width == 277.);
            assert_eq!(v.prefs.font_size, 17.);
            v.execute_command(AppCommand::CloseWindow, w, cx);
        })
        .unwrap();
    wait!(500);
    assert!(third.update(cx, |_, _, _| ()).is_err());
    eprintln!(
        "Third window used the most recently saved width and visibility from different workspaces"
    );
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.prefs.font_size, 17.);
        assert!(!v.prefs.sidebar_visible);
        v.focus_handle.focus(w);
        w.activate_window();
        v.execute_command(AppCommand::ToggleColorScheme, w, cx);
    })
    .unwrap();
    macro_rules! toggle {
        () => {{
            wait!(240);
            cx.update(|w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse("alt-shift-j").unwrap(), cx)
            })
            .unwrap();
            wait!(260);
        }};
    }
    toggle!();
    peer.update(cx, |v, _, _| {
        assert_eq!(v.active_session, second);
        assert_eq!(v.prefs.tab_style, TabStyle::Above);
        assert!(!v.prefs.dark_mode);
    })
    .unwrap();
    assert_eq!(FuguePreferences::load().last_sidebar_style, TabStyle::Right);
    shot!(other, "above");
    toggle!();
    view.update_in(cx, |v, _, _| {
        assert!(v.prefs.sidebar_visible && v.prefs.tab_style == TabStyle::Right);
        assert_eq!(v.active_session, first);
    })
    .unwrap();
    shot!(hwnd, "restored");
    peer.update(cx, |v, w, cx| {
        assert!(
            v.prefs.sidebar_visible
                && v.prefs.tab_style == TabStyle::Right
                && v.prefs.sidebar_width == 277.
        );
        w.activate_window();
        v.focus_handle.focus(w);
        v.replace_text_in_range(None, "echo shared-$((8*9))", w, cx);
    })
    .unwrap();
    gpui::AnyWindowHandle::from(peer)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx)
        })
        .unwrap();
    let start = std::time::Instant::now();
    while pane.search("shared-72").total() == 0 {
        assert!(
            start.elapsed() < Duration::from_secs(8),
            "PTY echo after shared font and tab style update"
        );
        wait!(110);
    }
    shot!(other, "input");
    peer.update(cx, |v, w, cx| {
        v.execute_command(AppCommand::CloseWindow, w, cx)
    })
    .unwrap();
    wait!(550);
    assert!(peer.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.active_session, first);
        v.prefs = prefs;
        v.prefs.save_sidebar_width();
        v.prefs.save_sidebar_visibility();
        v.focus_handle.focus(w);
        cx.notify();
    })
    .unwrap();
    eprintln!("Independent sessions kept local sidebar sizes and visibility, shared shortcut, font and scheme, restored the right side and echoed PTY input");
}
