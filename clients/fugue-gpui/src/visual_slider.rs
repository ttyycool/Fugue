//! Exercise the two real settings sliders with native client coordinates.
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
    view.update_in(cx, |v, w, cx| {
        v.prefs.language = Language::English;
        v.prefs.follow_system = false;
        v.prefs.dark_mode = false;
        v.prefs.tab_style = TabStyle::Above;
        v.prefs.max_tab_icons = 3;
        v.prefs.sidebar_text_size = None;
        v.prefs.save();
        v.execute_command(AppCommand::OpenSettings, w, cx);
        cx.notify();
    })
    .unwrap();
    wait!(650);
    let settings = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    macro_rules! check {
        ($icons:expr,$size:expr) => {{
            wait!(150);
            let current = view
                .update_in(cx, |v, _, _| {
                    (v.prefs.max_tab_icons, v.prefs.sidebar_text_size)
                })
                .unwrap();
            assert_eq!(current, ($icons, $size));
            let saved = FuguePreferences::load();
            assert_eq!((saved.max_tab_icons, saved.sidebar_text_size), current);
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!(140);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    // A press originating on the label must never claim the control.
    target.send(WM_LBUTTONDOWN, 340., 415., true);
    target.send(WM_MOUSEMOVE, 536., 415., true);
    target.send(WM_LBUTTONUP, 536., 415., false);
    check!(3, None);
    target.send(WM_LBUTTONDOWN, 628., 415., true);
    wait!(95);
    target.send(WM_MOUSEMOVE, 330., 259., true);
    check!(0, None);
    shot!("slider-minimum");
    target.send(WM_MOUSEMOVE, 599., 215., true);
    check!(2, None);
    target.send(WM_MOUSEMOVE, 735., 462., true);
    check!(5, None);
    target.send(WM_LBUTTONUP, 735., 462., false);
    shot!("slider-maximum");
    // A secondary release while holding a segment must not commit it.
    // Dragging to a neighbor cancels, returning to the original restores feedback.
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    target.send(WM_MOUSEMOVE, 559., 331., false);
    wait!(820);
    shot!("slider-segment-tip");
    target.send(WM_LBUTTONDOWN, 559., 331., true);
    target.send(WM_RBUTTONDOWN, 559., 331., true);
    target.send(WM_RBUTTONUP, 559., 331., true);
    shot!("slider-segment-held");
    assert_eq!(FuguePreferences::load().tab_style, TabStyle::Above);
    target.send(WM_MOUSEMOVE, 650., 331., true);
    shot!("slider-segment-out");
    target.send(WM_LBUTTONUP, 650., 331., false);
    target.send(WM_MOUSEMOVE, 402., 331., false);
    shot!("slider-segment-cancel");
    assert_eq!(FuguePreferences::load().tab_style, TabStyle::Above);
    target.send(WM_LBUTTONDOWN, 559., 331., true);
    target.send(WM_MOUSEMOVE, 402., 331., true);
    target.send(WM_MOUSEMOVE, 559., 331., true);
    shot!("slider-segment-return");
    target.send(WM_LBUTTONUP, 559., 331., false);
    wait!(370);
    assert_eq!(FuguePreferences::load().tab_style, TabStyle::Left);
    target.click(688., 377.);
    target.click(502., 547.);
    check!(5, None);
    shot!("slider-limited");
    target.send(WM_MOUSEMOVE, 353., 377., false);
    wait!(820);
    shot!("slider-icons-tip");
    target.click(650., 331.);
    wait!(300);
    target.send(WM_MOUSEMOVE, 407., 331., false);
    shot!("slider-right");
    assert_eq!(FuguePreferences::load().tab_style, TabStyle::Right);
    check!(5, None);
    // Switch edges in Settings while the old sidebar is still closing.
    // The new edge must not inherit either the old spring or a visible strip.
    let motion = view.update_in(cx, |v, _, cx| {
        let motion = v.prefs.motion;
        v.prefs.motion = Motion::Natural;
        v.prefs.sidebar_visible = false;
        v.prefs.save_sidebar_visibility();
        v.footer.elapsed = Some(0.07);
        v.sidebar_motion = Some((std::time::Instant::now(), 1.));
        cx.notify();
        motion
    }).unwrap();
    wait!(120);
    target.click(559., 331.);
    wait!(250);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.prefs.tab_style, TabStyle::Left);
        assert_eq!(v.prefs.last_sidebar_style, TabStyle::Left);
        assert!(!v.prefs.sidebar_visible);
        assert!(v.sidebar_motion.is_none());
        assert_eq!(v.sidebar_fraction, 0.);
        v.footer.elapsed = None;
        v.prefs.motion = motion;
        cx.notify();
    }).unwrap();
    assert!(!FuguePreferences::load().sidebar_visible);
    target.click(462., 331.);
    wait!(300);
    target.send(WM_MOUSEMOVE, 407., 331., false);
    shot!("slider-above-again");
    assert_eq!(FuguePreferences::load().tab_style, TabStyle::Above);
    assert!(view.update_in(cx, |v, _, _| v.prefs.sidebar_visible).unwrap());
    check!(5, None);
    target.click(559., 331.);
    wait!(300);
    target.click(588., 377.);
    check!(1, None);
    // A drag over the icon slider must still update the sidebar text size.
    target.send(WM_LBUTTONDOWN, 502., 547., true);
    wait!(100);
    target.send(WM_MOUSEMOVE, 653., 377., true);
    check!(1, Some(15));
    shot!("slider-drag");
    target.send(WM_MOUSEMOVE, 576., 377., true);
    check!(1, Some(14));
    target.send(WM_LBUTTONUP, 576., 377., false);
    shot!("slider-size");
    target.click(701., 547.);
    check!(1, None);
    target.send(WM_LBUTTONDOWN, 588., 377., true);
    wait!(150);
    view.update_in(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(320);
    assert!(!settings.update(cx, |_, w, _| w.is_window_active()).unwrap());
    shot!("slider-inactive");
    settings.update(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(260);
    target.send(WM_MOUSEMOVE, 685., 377., true);
    target.send(WM_LBUTTONUP, 685., 377., false);
    check!(1, None);
    target.click(462., 331.);
    wait!(340);
    target.click(628., 415.);
    check!(3, None);
    shot!("slider-restored");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("slider-dark");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.tab_style = TabStyle::Right;
        v.prefs.dark_mode = false;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(320);
    target.click(502., 547.);
    check!(3, None);
    target.click(602., 547.);
    check!(3, Some(14));
    shot!("slider-zh");
    target.click(701., 547.);
    check!(3, None);
    eprintln!(
        "Sliders passed native capture, limits, System reset, activation and persisted values"
    );
}
