//! Search, pointer, keyboard and shared updater state in the settings window.
use super::*;
use crate::config::UpdateAutomation::{Download, Install, Notify};

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    target: LightTarget,
) {
    let (settings, saved) = view
        .update_in(cx, |v, _, _| (v.settings_window.unwrap(), v.prefs.clone()))
        .unwrap();
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! key {
        ($key:literal) => {{
            gpui::AnyWindowHandle::from(settings)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                })
                .unwrap();
            wait!(140);
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = target.hwnd;
            wait!(170);
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! mode {
        ($mode:expr) => {{
            view.update_in(cx, |v, _, _| {
                assert!(v.interface.menu.is_none());
                assert_eq!(v.prefs.update_automation, $mode);
                assert_eq!(FuguePreferences::load().update_automation, $mode);
            })
            .unwrap();
        }};
    }

    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.prefs.update_automation, Download);
        v.focus_search(true);
        v.insert_search("automatic updates");
        cx.notify();
    })
    .unwrap();
    shot!("settings-search-updates");
    target.click(330., 116.);
    target.send(WM_MOUSEMOVE, 205., 35., false);
    shot!("settings-updates");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, SettingsTab::Interface);
        assert!(v.search.target.get().is_none());
        assert!(v.search.scroll.offset().y < px(-400.));
        assert!(!update_notice::visible(cx));
    })
    .unwrap();

    // The same button must anchor at its centre regardless of which
    // edge was pressed. Tracking an option cannot persist it until up.
    for cancel in [true, false] {
        let y = if cancel { 455. } else { 471. };
        target.send(WM_MOUSEMOVE, 692., y, false);
        target.send(WM_LBUTTONDOWN, 692., y, true);
        wait!(150);
        target.send(WM_MOUSEMOVE, 626., 485., true);
        wait!(140);
        view.update_in(cx, |v, _, _| {
            let (kind, row, center) = v.interface.menu.expect("open while dragging");
            assert_eq!(kind, interface_ui::Picker::Updates);
            assert_eq!(row, 2);
            assert!((center - 463.).abs() <= 1.);
            assert_eq!(v.prefs.update_automation, Download);
            assert_eq!(FuguePreferences::load().update_automation, Download);
        })
        .unwrap();
        if cancel {
            shot!("settings-updates-drag-top");
            target.send(WM_MOUSEMOVE, 380., 490., true);
            target.send(WM_LBUTTONUP, 380., 490., false);
            wait!(140);
            mode!(Download);
        } else {
            shot!("settings-updates-drag-bottom");
            target.send(WM_LBUTTONUP, 626., 485., false);
            wait!(140);
            mode!(Install);
        }
    }
    target.click(692., 459.);
    wait!(160);
    key!("d");
    key!("space");
    mode!(Download);
    // A second press on an open popup should be reversible too.
    target.click(692., 459.);
    wait!(150);
    target.send(WM_LBUTTONDOWN, 620., 433., true);
    wait!(130);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.prefs.update_automation, Download)
    })
    .unwrap();
    target.send(WM_MOUSEMOVE, 380., 430., true);
    target.send(WM_LBUTTONUP, 380., 430., false);
    wait!(160);
    mode!(Download);
    eprintln!(
        "Update menu: tracked both edges, drag release, cancel, secondary press and prefix search"
    );
    target.click(692., 459.);
    target.send(WM_MOUSEMOVE, 205., 35., false);
    // The native mouse messages are posted. Do not dispatch End synchronously
    // until the settings window has processed the click and mounted its menu.
    for _ in 0..40 {
        wait!(25);
        if view
            .update_in(cx, |v, _, _| v.interface.menu.is_some())
            .unwrap()
        {
            break;
        }
    }
    wait!(80);
    key!("end");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(
            v.interface.menu,
            Some((interface_ui::Picker::Updates, 2, _))
        ));
    })
    .unwrap();
    shot!("settings-updates-menu");
    key!("escape");
    mode!(Download);
    target.click(692., 459.);
    wait!(100);
    key!("home");
    key!("enter");
    mode!(Notify);
    shot!("settings-updates-notify");
    target.click(692., 459.);
    wait!(150);
    // The menu now opens with the first row aligned to the picker.
    target.click(629., 511.);
    target.send(WM_MOUSEMOVE, 205., 35., false);
    wait!(160);
    mode!(Install);
    shot!("settings-updates-install");

    target.send(WM_MOUSEMOVE, 650., 503., false);
    target.send(WM_LBUTTONDOWN, 650., 503., true);
    shot!("settings-updates-held");
    target.send(WM_MOUSEMOVE, 390., 503., true);
    target.send(WM_LBUTTONUP, 390., 503., false);
    wait!(130);
    view.update_in(cx, |_, _, cx| assert!(!update_notice::visible(cx)))
        .unwrap();
    target.click(650., 503.);
    target.send(WM_MOUSEMOVE, 205., 35., false);
    shot!("settings-updates-error");
    let first = view
        .update_in(cx, |_, _, cx| update_notice::started(cx).unwrap())
        .unwrap();
    key!("alt-left");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, SettingsTab::Search);
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.focus_search(true);
        v.insert_search("检查更新");
        cx.notify();
    })
    .unwrap();
    wait!(180);
    key!("enter");
    shot!("settings-updates-zh");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.settings_page, SettingsTab::Interface);
        assert!(v.search.target.get().is_none());
    })
    .unwrap();
    target.click(662., 503.);
    wait!(180);
    let retry = view
        .update_in(cx, |_, _, cx| update_notice::started(cx).unwrap())
        .unwrap();
    assert!(retry > first);
    wait!(Duration::from_millis(6200)
        .saturating_sub(first.elapsed())
        .as_millis() as u64);
    view.update_in(cx, |_, _, cx| {
        assert_eq!(update_notice::started(cx), Some(retry))
    })
    .unwrap();
    wait!(Duration::from_millis(6250)
        .saturating_sub(retry.elapsed())
        .as_millis() as u64);
    view.update_in(cx, |_, _, cx| assert!(!update_notice::visible(cx)))
        .unwrap();
    shot!("settings-updates-restored");
    view.update_in(cx, |v, _, cx| {
        v.prefs = saved;
        v.prefs.save();
        v.clear_search();
        v.settings_back.clear();
        v.settings_forward.clear();
        v.search.reset_scroll();
        v.focus_search(false);
        cx.notify();
    })
    .unwrap();
    wait!(200);
    eprintln!("Update settings passed both languages, popup, persistence, cancelled press, retry and timeout");
}

pub(super) async fn blink(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    target: LightTarget,
    at: gpui::Point<gpui::Pixels>,
) {
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    let (x, y) = (f32::from(at.x), f32::from(at.y));
    for (dy, index, speed) in [(28., 3, 250), (-28., 2, 500)] {
        target.send(WM_MOUSEMOVE, x, y, false);
        target.send(WM_LBUTTONDOWN, x, y, true);
        wait(180).await;
        let offset = dy;
        target.send(WM_MOUSEMOVE, 618., y + offset, true);
        wait(140).await;
        view.update_in(cx, |v, _, _| {
            let (menu, row, _) = v.font_ui.menu.expect("tracking Blink speed");
            assert_eq!((menu, row), (font_ui::Menu::Blink, index));
            assert_ne!(v.prefs.blink_ms, speed);
        })
        .unwrap();
        if index == 3 {
            cx.background_executor()
                .spawn(async move { capture(target.hwnd, "settings-blink-drag") })
                .await;
        }
        target.send(WM_LBUTTONUP, 618., y + offset, false);
        wait(170).await;
        view.update_in(cx, |v, _, _| {
            assert!(v.font_ui.menu.is_none());
            assert_eq!(v.prefs.blink_ms, speed);
            assert_eq!(FuguePreferences::load().blink_ms, speed);
        })
        .unwrap();
    }
    eprintln!("Cursor speed: Normal -> Fast -> Normal on release");
}
