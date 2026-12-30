//! Check the green-button popup and native frame transitions on the fixture HWND.
use super::*;
use windows_sys::Win32::{
    Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS},
    UI::{
        Controls::WM_MOUSELEAVE,
        WindowsAndMessaging::{GetWindowRect, WM_NCMOUSELEAVE, WM_RBUTTONDOWN, WM_RBUTTONUP},
    },
};

fn frames(target: LightTarget) -> [[i32; 4]; 3] {
    let hwnd = target.hwnd as _;
    unsafe {
        let mut m: MONITORINFO = std::mem::zeroed();
        m.cbSize = std::mem::size_of::<MONITORINFO>() as u32;
        assert_ne!(
            GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mut m),
            0
        );
        let mut outer: RECT = std::mem::zeroed();
        assert_ne!(GetWindowRect(hwnd, &mut outer), 0);
        let mut visible = outer;
        assert_eq!(
            DwmGetWindowAttribute(
                hwnd,
                DWMWA_EXTENDED_FRAME_BOUNDS as u32,
                std::ptr::from_mut(&mut visible).cast(),
                std::mem::size_of::<RECT>() as u32
            ),
            0
        );
        // A shaped window may still report invisible resize strips in its
        // DWM bounds. Check the actual OS region against the client, then
        // compare that visible rectangle with the requested tile.
        use windows_sys::Win32::{
            Foundation::POINT,
            Graphics::Gdi::{ClientToScreen, GetWindowRgnBox, COMPLEXREGION},
            UI::WindowsAndMessaging::GetClientRect,
        };
        let mut region: RECT = std::mem::zeroed();
        if GetWindowRgnBox(hwnd, &mut region) == COMPLEXREGION {
            let mut origin = POINT { x: 0, y: 0 };
            let mut client: RECT = std::mem::zeroed();
            assert_ne!(ClientToScreen(hwnd, &mut origin), 0);
            assert_ne!(GetClientRect(hwnd, &mut client), 0);
            visible = RECT {
                left: outer.left + region.left,
                top: outer.top + region.top,
                right: outer.left + region.right,
                bottom: outer.top + region.bottom,
            };
            assert_eq!(
                (visible.left, visible.top, visible.right, visible.bottom),
                (origin.x, origin.y, origin.x + client.right, origin.y + client.bottom),
                "The tile includes an invisible margin or clips the client"
            );
        }
        [m.rcWork, outer, visible].map(|r| [r.left, r.top, r.right, r.bottom])
    }
}
// Posted client messages bypass the normal activation on mouse-down.
// Only switch the active window in this fixture's own input queue.
pub(super) async fn activate(t: LightTarget, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetActiveWindow, SetActiveWindow};
    unsafe {
        if GetActiveWindow() != t.hwnd as _ {
            SetActiveWindow(t.hwnd as _);
        }
    }
    wait(cx, 120).await;
}
async fn right_click(t: LightTarget, x: f32, y: f32, cx: &mut gpui::AsyncWindowContext) {
    activate(t, cx).await;
    for msg in [WM_MOUSEMOVE, WM_RBUTTONDOWN, WM_RBUTTONUP] {
        t.send(msg, x, y, false);
    }
}
async fn wait(cx: &mut gpui::AsyncWindowContext, ms: u64) {
    cx.background_executor()
        .timer(Duration::from_millis(ms))
        .await;
}
async fn shot(cx: &mut gpui::AsyncWindowContext, t: LightTarget, name: &'static str) {
    wait(cx, 300).await;
    cx.background_executor()
        .spawn(async move { capture(t.hwnd, name) })
        .await;
}
// Keep the captured press on the button that owns it. Post native events to
// this test window only, including a second button while the first is held.
async fn button_tracking(t: LightTarget, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetCapture;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        IsIconic, PostMessageW, ShowWindowAsync, SW_RESTORE, WM_MBUTTONDOWN, WM_MBUTTONUP,
    };
    let iconic = || unsafe { IsIconic(t.hwnd as _) != 0 };
    let chord = |x, down, up, flag: usize| unsafe {
        let pos = t.position(x, 23.);
        assert_ne!(PostMessageW(t.hwnd as _, down, 1 | flag, pos), 0);
        assert_ne!(PostMessageW(t.hwnd as _, up, 1, pos), 0);
    };
    t.expect_hit(23., 23., false, cx).await;
    t.send(WM_LBUTTONDOWN, 23., 23., true);
    wait(cx, 80).await;
    assert_eq!(unsafe { GetCapture() }, t.hwnd as _, "red did not capture the primary press");
    chord(23., WM_MBUTTONDOWN, WM_MBUTTONUP, 16);
    shot(cx, t, "lights-close-chord").await;
    assert_eq!(unsafe { GetCapture() }, t.hwnd as _, "middle release lost the primary press");
    t.send(WM_MOUSEMOVE, 46., 23., true);
    t.send(WM_LBUTTONUP, 46., 23., false);
    wait(cx, 240).await;
    assert!(!iconic(), "a press on red was transferred to yellow");

    t.send(WM_LBUTTONDOWN, 46., 23., true);
    wait(cx, 80).await;
    chord(46., WM_RBUTTONDOWN, WM_RBUTTONUP, 2);
    wait(cx, 220).await;
    assert!(!iconic(), "secondary release minimized during a primary press");
    assert_eq!(unsafe { GetCapture() }, t.hwnd as _, "right release lost the primary press");
    t.send(WM_MOUSEMOVE, 23., 23., true);
    shot(cx, t, "lights-minimize-cross").await;
    t.send(WM_MOUSEMOVE, 46., 23., true);
    wait(cx, 100).await;
    leave_window(t);
    shot(cx, t, "lights-held-leave").await;
    t.send(WM_MOUSEMOVE, 46., 23., true);
    shot(cx, t, "lights-minimize-reenter").await;
    assert!(!iconic(), "returning to yellow must wait for release");
    t.send(WM_LBUTTONUP, 46., 23., false);
    wait(cx, 560).await;
    assert!(iconic(), "release on the original button should minimize");
    unsafe { ShowWindowAsync(t.hwnd as _, SW_RESTORE); }
    wait(cx, 640).await;
    assert!(!iconic());
    activate(t, cx).await;
    eprintln!("Window button tracking passed mixed releases, cross-button cancellation, reentry and restore");
}

// Keep the pointer over red while focus changes. No intervening mouse
// move should be needed to redraw the symbol or disarm the previous click.
pub(super) async fn interrupted_close(
    cx: &mut gpui::AsyncWindowContext,
    main: LightTarget,
    panel: LightTarget,
    name: &'static str,
) {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::GetActiveWindow;
    activate(main, cx).await;
    assert_eq!(unsafe { GetActiveWindow() } as isize, main.hwnd);
    activate(panel, cx).await;
    assert_eq!(unsafe { GetActiveWindow() } as isize, panel.hwnd);
    shot(cx, panel, name).await;
    panel.send(WM_LBUTTONUP, 20., 20., false);
    wait(cx, 180).await;
    assert_eq!(unsafe { GetActiveWindow() } as isize, panel.hwnd);
}

pub(super) async fn verify(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let t = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let _pointer = FixturePointer::new(t);
    let check = |cx: &mut gpui::AsyncWindowContext, expected| {
        view.update_in(cx, |v, w, _| {
            assert_eq!(
                v.lights.tiles.showing(),
                expected,
                "green menu at {:?}, active={}, fullscreen={}",
                w.mouse_position(),
                w.is_window_active(),
                w.is_fullscreen()
            )
        })
        .unwrap()
    };
    let key = |cx: &mut gpui::AsyncWindowContext, k: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
            .unwrap()
    };
    activate(t, cx).await;
    let [work, original, _] = frames(t);
    button_tracking(t, cx).await;
    assert_eq!(frames(t)[1], original);
    // The two yellow button frames overlap here. Changing density must
    // cancel the old press even when the release still hits the button.
    t.send(WM_MOUSEMOVE, 46., 23., false);
    t.send(WM_LBUTTONDOWN, 46., 23., true);
    wait(cx, 100).await;
    let old_style = view.update_in(cx, |v, _, cx| {
        let style = v.prefs.pane_style;
        v.prefs.pane_style = PaneStyle::Compact;
        cx.notify();
        style
    }).unwrap();
    wait(cx, 270).await;
    t.send(WM_LBUTTONUP, 46., 23., false);
    wait(cx, 320).await;
    assert_eq!(unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsIconic(t.hwnd as _) }, 0);
    view.update_in(cx, |v, _, cx| {
        v.prefs.pane_style = old_style;
        cx.notify();
    }).unwrap();
    wait(cx, 240).await;
    eprintln!("A density change disarmed the overlapping minimize button");
    // The right edge of green at x=74 is outside the compact button.
    // No mouse move accompanies a layout change under a stationary cursor.
    t.send(WM_MOUSEMOVE, 74., 23., false);
    wait(cx, 110).await;
    let original_style = view
        .update_in(cx, |v, _, cx| {
            let style = v.prefs.pane_style;
            v.prefs.pane_style = PaneStyle::Compact;
            cx.notify();
            style
        })
        .unwrap();
    wait(cx, 600).await;
    check(cx, false);
    view.update_in(cx, |v, _, cx| {
        v.prefs.pane_style = original_style;
        cx.notify();
    })
    .unwrap();
    wait(cx, 140).await;
    assert_eq!(frames(t)[1], original);
    // A fast exit can deliver only WM_MOUSELEAVE. Moving directly back
    // onto the same button must start a new dwell, with no intervening move.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 130).await;
    leave_window(t);
    wait(cx, 610).await;
    check(cx, false);
    shot(cx, t, "lights-window-leave").await;
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 150).await;
    check(cx, false);
    wait(cx, 470).await;
    check(cx, true);
    leave_window(t);
    wait(cx, 320).await;
    check(cx, false);
    eprintln!("Window exit canceled green dwell, reentry armed a fresh timer and exit dismissed the open menu");
    let [l, u, r, b] = work;
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 90).await;
    t.send(WM_MOUSEMOVE, 120., 23., false);
    wait(cx, 600).await;
    check(cx, false);
    // Change Alt while stationary. No mouse move should be required to
    // cancel a pending reveal or to arm a fresh one when Alt is released.
    let option = |down| set_option(t, down);
    t.send(WM_MOUSEMOVE, 46., 23., false);
    t.send(WM_LBUTTONDOWN, 46., 23., true);
    shot(cx, t, "lights-minimize-held").await;
    t.send(WM_MOUSEMOVE, 120., 23., true);
    t.send(WM_LBUTTONUP, 120., 23., false);
    wait(cx, 100).await;
    assert_eq!(frames(t)[1], original);
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 100).await;
    option(true);
    wait(cx, 620).await;
    check(cx, false);
    assert!(cx.update(|w, _| w.modifiers().alt).unwrap());
    t.with_option(|| unsafe {
        SendMessageW(t.hwnd as _, WM_LBUTTONDOWN, 1, t.position(69., 23.));
    });
    wait(cx, 630).await;
    check(cx, false);
    shot(cx, t, "lights-option-held").await;
    t.send(WM_MOUSEMOVE, 120., 23., true);
    t.send(WM_LBUTTONUP, 120., 23., false);
    wait(cx, 120).await;
    option(false);
    assert_eq!(frames(t)[1], original);

    t.send(WM_MOUSEMOVE, 69., 23., false);
    t.send(WM_LBUTTONDOWN, 69., 23., true);
    wait(cx, 60).await;
    t.send(WM_MOUSEMOVE, 70., 23., true);
    // Do not encode a full PNG during the 480ms cancellation window.
    wait(cx, 70).await;
    check(cx, false);
    t.send(WM_MOUSEMOVE, 120., 23., true);
    wait(cx, 620).await;
    check(cx, false);
    shot(cx, t, "lights-drag-out").await;
    t.send(WM_LBUTTONUP, 120., 23., false);
    wait(cx, 180).await;
    assert_eq!(frames(t)[1], original);
    t.option_hover();
    option(true);
    wait(cx, 620).await;
    check(cx, false);
    option(false);
    wait(cx, 580).await;
    eprintln!("Green button Alt dwell, long press, drag cancellation and stationary rearm passed");
    shot(cx, t, "tile-menu").await;
    check(cx, true);
    t.expect_hit(45., 82., false, cx).await;
    shot(cx, t, "tile-highlight").await;
    check(cx, true);
    // Keep the cursor on the first tile while moving keyboard focus right.
    // A one-point move within that same tile must recover its highlight.
    key(cx, "right");
    shot(cx, t, "tile-keyboard-over-pointer").await;
    // Right -> Top Right -> Fill -> Top Right. Passing through a full-width
    // action must not jump to the bottom-right icon on the way back.
    for k in ["down", "down", "up"] {
        key(cx, k);
    }
    shot(cx, t, "tile-keyboard-column").await;
    // Up from the first row wraps through Full Screen, not the left icon.
    for k in ["up", "up"] {
        key(cx, k);
    }
    shot(cx, t, "tile-keyboard-wrap").await;
    key(cx, "down");
    shot(cx, t, "tile-keyboard-back").await;
    t.send(WM_MOUSEMOVE, 46., 82., false);
    shot(cx, t, "tile-pointer-return").await;
    check(cx, true);
    let highlighted = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.lights.tiles.highlighted()).unwrap()
    };
    assert!(highlighted(cx));
    key(cx, "right");
    t.send(WM_MOUSEMOVE, 46., 82., false);
    wait(cx, 90).await;
    assert!(highlighted(cx), "a stationary pointer must preserve keyboard selection");
    t.send(WM_MOUSEMOVE, 46., 51., false);
    wait(cx, 90).await;
    assert!(!highlighted(cx), "moving into the menu title must clear selection");
    t.send(WM_MOUSEMOVE, 46., 82., false);
    wait(cx, 90).await;
    assert!(highlighted(cx));
    // Skip the gap between the menu and green in one move. The menu's
    // exit handler runs after green and must not schedule a delayed close.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 390).await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 45., 82., false);
    wait(cx, 120).await;
    // A second button's release cannot commit a pending click. Moving to
    // an adjacent layout and releasing there must leave the frame intact.
    t.send(WM_LBUTTONDOWN, 45., 82., true);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP};
        for (msg, mask) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe { PostMessageW(t.hwnd as _, msg, mask, t.position(45., 82.)) }, 0);
        }
    }
    shot(cx, t, "tile-item-held").await;
    check(cx, true);
    assert_eq!(
        unsafe { windows_sys::Win32::UI::Input::KeyboardAndMouse::GetCapture() } as isize,
        t.hwnd,
        "middle release lost the layout item's primary press"
    );
    assert_eq!(frames(t)[1], original);
    t.send(WM_MOUSEMOVE, 98., 82., true);
    shot(cx, t, "tile-item-cross").await;
    assert!(!highlighted(cx), "A direct drag offered another layout");
    t.send(WM_LBUTTONUP, 98., 82., false);
    wait(cx, 150).await;
    check(cx, true);
    assert!(highlighted(cx), "A cancelled drag did not restore pointer hover");
    assert_eq!(frames(t)[1], original);
    shot(cx, t, "tile-item-released").await;
    t.send(WM_MOUSEMOVE, 400., 220., false);
    wait(cx, 65).await;
    key(cx, "home");
    key(cx, "right");
    shot(cx, t, "tile-keyboard-stay").await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 45., 82., false);
    wait(cx, 130).await;
    t.send(WM_MOUSEMOVE, 400., 220., false);
    wait(cx, 420).await;
    check(cx, false);

    // A captured release can jump straight outside without a move. A
    // quick return cancels the grace timer, but cannot resurrect the press.
    right_click(t, 69., 23., cx).await;
    wait(cx, 230).await;
    t.send(WM_MOUSEMOVE, 45., 82., false);
    wait(cx, 90).await;
    t.send(WM_LBUTTONDOWN, 45., 82., true);
    t.send(WM_LBUTTONUP, 400., 320., false);
    wait(cx, 75).await;
    check(cx, true);
    assert!(!highlighted(cx));
    t.send(WM_MOUSEMOVE, 45., 82., false);
    wait(cx, 350).await;
    check(cx, true);
    assert!(highlighted(cx));
    assert_eq!(frames(t)[1], original);

    // A direct hold may leave the popup for longer than its 240 ms
    // grace period. Releasing outside now starts dismissal.
    t.send(WM_LBUTTONDOWN, 45., 82., true);
    t.send(WM_MOUSEMOVE, 400., 320., true);
    wait(cx, 390).await;
    check(cx, true);
    assert!(!highlighted(cx));
    shot(cx, t, "tile-item-outside").await;
    t.send(WM_LBUTTONUP, 400., 320., false);
    wait(cx, 450).await;
    check(cx, false);
    assert_eq!(frames(t)[1], original);

    // No mouse move between the down and up, or after release. Neither
    // the original hover nor a repaint may open the layout menu.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 90).await;
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP};
        let position = t.position(69., 23.);
        unsafe {
            assert_ne!(PostMessageW(t.hwnd as _, WM_MBUTTONDOWN, 16, position), 0);
            assert_ne!(PostMessageW(t.hwnd as _, WM_MBUTTONUP, 0, position), 0);
        }
    }
    wait(cx, 360).await;
    shot(cx, t, "tile-middle-click").await;
    check(cx, false);
    assert_eq!(frames(t)[1], original);
    t.send(WM_MOUSEMOVE, 400., 220., false);

    // A cancelled hover has no mouse-down or capture to clean up.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    wait(cx, 100).await;
    t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
    wait(cx, 550).await;
    check(cx, false);
    t.send(WM_MOUSEMOVE, 400., 220., false);
    // Hold the source, dismiss with Escape, then release on the same
    // green light. The former press must not toggle full screen.
    t.send(WM_MOUSEMOVE, 69., 23., false);
    t.send(WM_LBUTTONDOWN, 69., 23., true);
    wait(cx, 770).await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 45., 82., true);
    wait(cx, 90).await;
    t.send(WM_MOUSEMOVE, 400., 320., true);
    wait(cx, 400).await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 69., 23., true);
    view.update_in(cx, |v, _, _| v.lights.tiles.fixture_close_at(Some(Duration::from_millis(30)))).unwrap();
    key(cx, "escape");
    check(cx, false);
    shot(cx, t, "tile-closing").await;
    t.send(WM_LBUTTONUP, 69., 23., false);
    wait(cx, 160).await;
    assert!(!cx.update(|w, _| w.is_fullscreen()).unwrap());
    assert_eq!(frames(t)[1], original);
    // The fading menu must no longer block the caption underneath.
    t.expect_hit(120., 43., true, cx).await;
    view.update_in(cx, |v, _, cx| {
        v.lights.tiles.fixture_close_at(None);
        cx.notify();
    }).unwrap();
    t.send(WM_MOUSEMOVE, 400., 220., false);
    shot(cx, t, "tile-dismissed").await;
    check(cx, false);
    eprintln!("Green menu mixed release, cross-item cancellation, keyboard takeover and Escape while held passed");

    // Queue a release directly behind the native cancellation. No intervening
    // animation frame should be needed to disarm either route to a layout.
    for from_green in [false, true] {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        if from_green {
            t.send(WM_MOUSEMOVE, 69., 23., false);
            t.send(WM_LBUTTONDOWN, 69., 23., true);
            wait(cx, 750).await;
            t.send(WM_MOUSEMOVE, 45., 82., true);
        } else {
            right_click(t, 69., 23., cx).await;
            wait(cx, 260).await;
            t.send(WM_MOUSEMOVE, 45., 82., false);
            t.send(WM_LBUTTONDOWN, 45., 82., true);
        }
        wait(cx, 90).await;
        check(cx, true);
        assert_ne!(unsafe { PostMessageW(t.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        t.send(WM_LBUTTONUP, 45., 82., false);
        wait(cx, 360).await;
        check(cx, false);
        assert_eq!(frames(t)[1], original, "cancelled layout changed the window");
    }

    let prefs = view
        .update_in(cx, |v, _, cx| {
            let prev = (v.prefs.dark_mode, v.prefs.language);
            v.prefs.dark_mode = true;
            v.prefs.language = Language::SimplifiedChinese;
            cx.notify();
            prev
        })
        .unwrap();
    wait(cx, 240).await;
    right_click(t, 69., 23., cx).await;
    wait(cx, 250).await;
    check(cx, true);
    for k in ["home", "right", "down"] {
        key(cx, k);
    }
    shot(cx, t, "tile-chinese").await;
    key(cx, "escape");
    check(cx, false);
    view.update_in(cx, |v, _, cx| {
        (v.prefs.dark_mode, v.prefs.language) = prefs;
        cx.notify();
    })
    .unwrap();
    wait(cx, 250).await;
    right_click(t, 69., 23., cx).await;
    wait(cx, 300).await;
    t.send(WM_MOUSEMOVE, 45., 82., false);
    wait(cx, 90).await;
    t.send(WM_LBUTTONDOWN, 45., 82., true);
    t.send(WM_MOUSEMOVE, 400., 320., true);
    wait(cx, 410).await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 45., 82., true);
    shot(cx, t, "tile-item-return").await;
    check(cx, true);
    assert!(highlighted(cx));
    assert_eq!(frames(t)[1], original);
    t.send(WM_LBUTTONUP, 45., 82., false);
    wait(cx, 450).await;
    shot(cx, t, "tile-left").await;
    check(cx, false);
    let min_w = (window_size::BASE.0 * t.scale).ceil() as i32;
    let min_h = (window_size::BASE.1 * t.scale).ceil() as i32;
    assert_eq!(
        frames(t)[2],
        [l, u, (l + ((r - l) / 2).max(min_w)).min(r), b]
    );
    activate(t, cx).await;
    t.send(WM_MOUSEMOVE, 69., 23., false);
    t.send(WM_LBUTTONDOWN, 69., 23., true);
    wait(cx, 50).await;
    t.send(WM_MOUSEMOVE, 70., 23., true);
    wait(cx, 60).await;
    cx.background_executor()
        .spawn(async move { capture(t.hwnd, "lights-zoom-held") })
        .await;
    wait(cx, 520).await;
    check(cx, true);
    t.send(WM_MOUSEMOVE, 200., 116., true);
    shot(cx, t, "tile-drag").await;
    t.send(WM_LBUTTONUP, 200., 116., false);
    wait(cx, 500).await;
    shot(cx, t, "tile-quarter").await;
    let quarter = frames(t)[2];
    assert_eq!(
        quarter,
        [
            (l + (r - l) / 2).min(r - min_w).max(l),
            (u + (b - u) / 2).min(b - min_h).max(u),
            r,
            b
        ]
    );
    right_click(t, 69., 23., cx).await;
    wait(cx, 270).await;
    t.click(85., 185.);
    wait(cx, 550).await;
    let x = l + (quarter[0] - l) / 2;
    let y = u + (quarter[1] - u) / 2;
    assert_eq!(frames(t)[2], [x, y, x + r - quarter[0], y + b - quarter[1]]);
    right_click(t, 69., 23., cx).await;
    wait(cx, 270).await;
    t.click(85., 158.);
    wait(cx, 550).await;
    assert_eq!(frames(t)[2], work);
    right_click(t, 69., 23., cx).await;
    wait(cx, 250).await;
    key(cx, "end");
    key(cx, "up");
    shot(cx, t, "tile-return").await;
    key(cx, "enter");
    wait(cx, 700).await;
    check(cx, false);
    assert_eq!(frames(t)[1], original);
    for (index, (x0, y0, x1, y1)) in [
        (l, u, l + (r - l) / 2, b),
        (l + (r - l) / 2, u, r, b),
        (l, u, r, u + (b - u) / 2),
        (l, u + (b - u) / 2, r, b),
        (l, u, l + (r - l) / 2, u + (b - u) / 2),
        (l + (r - l) / 2, u, r, u + (b - u) / 2),
        (l, u + (b - u) / 2, l + (r - l) / 2, b),
        (l + (r - l) / 2, u + (b - u) / 2, r, b),
    ]
    .into_iter()
    .enumerate()
    {
        right_click(t, 69., 23., cx).await;
        wait(cx, 250).await;
        t.click(
            44. + 53. * (index % 4) as f32,
            82. + 34. * (index / 4) as f32,
        );
        wait(cx, 400).await;
        let width = (x1 - x0).max(min_w).min(r - l);
        let height = (y1 - y0).max(min_h).min(b - u);
        let x = if x0 == l { l } else { r - width };
        let y = if y0 == u { u } else { b - height };
        assert_eq!(frames(t)[2], [x, y, x + width, y + height], "tile {index}");
    }
    let restore_history = view.update_in(cx, |v, _, _| {
        v.lights.tiles.fixture_split_controls()
    }).unwrap();
    right_click(t, 69., 23., cx).await;
    wait(cx, 280).await;
    t.click(88., 212.);
    wait(cx, 470).await;
    let [left, top, right, bottom] = frames(t)[2];
    assert_eq!((left, top), (l, u), "Restore left controls outside the usable desktop");
    assert!(right <= r && bottom <= b);
    t.send(WM_MOUSEMOVE, 23., 23., false);
    shot(cx, t, "tile-recovered").await;
    assert!(view.update_in(cx, |v, _, _| v.lights.hovered()).unwrap());
    restore_history();
    right_click(t, 69., 23., cx).await;
    wait(cx, 280).await;
    t.click(88., 212.);
    wait(cx, 470).await;
    assert_eq!(frames(t)[1], original);
    eprintln!("All half/quarter placements, drag, fill, center and previous frame passed");
    t.send(WM_MOUSEMOVE, 110., 23., false);
}
pub(super) async fn settings(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    right_click(t, 72., 26., cx).await;
    shot(cx, t, "tile-settings").await;
    // An inactive workspace must not claim the UI thread's green-button
    // watcher while the Settings layout menu is receiving input.
    let (handle, main, origin) = view
        .update_in(cx, |v, w, _| {
            assert!(!w.is_window_active());
            let origin = crate::chrome::light_origin(
                !v.prefs.tab_style.is_sidebar(),
                v.prefs.pane_style == PaneStyle::Compact,
            );
            (v.settings_window.unwrap(), LightTarget::new(w), origin)
        })
        .unwrap();
    main.send(WM_MOUSEMOVE, origin.0 + 53., origin.1 + 7., false);
    wait(cx, 560).await;
    view.update_in(cx, |v, w, _| {
        assert!(!w.is_window_active() && !v.lights.tiles.showing());
    }).unwrap();
    main.send(WM_MOUSEMOVE, 110., 23., false);
    handle
        .update(cx, |v, _, _| assert!(v.lights.tiles.showing()))
        .unwrap();
    gpui::AnyWindowHandle::from(handle)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
        })
        .unwrap();
    wait(cx, 200).await;
    handle
        .update(cx, |v, _, _| assert!(!v.lights.tiles.showing()))
        .unwrap();
    let [work, original, _] = frames(t);
    right_click(t, 72., 26., cx).await;
    wait(cx, 300).await;
    t.click(205., 119.);
    wait(cx, 600).await;
    let quarter = frames(t)[2];
    let [l, u, r, b] = work;
    let (min_w, min_h) = settings_split::MIN_FRAME;
    assert_eq!(
        quarter,
        [
            (l + (r - l) / 2)
                .min(r - (min_w * t.scale).ceil() as i32)
                .max(l),
            (u + (b - u) / 2)
                .min(b - (min_h * t.scale).ceil() as i32)
                .max(u),
            r,
            b
        ]
    );
    right_click(t, 72., 26., cx).await;
    wait(cx, 260).await;
    t.click(85., 215.);
    wait(cx, 600).await;
    assert_eq!(frames(t)[1], original);
    right_click(t, 72., 26., cx).await;
    wait(cx, 260).await;
    t.click(85., 242.);
    wait(cx, 600).await;
    handle
        .update(cx, |v, w, _| {
            assert!(w.is_fullscreen() && !v.lights.tiles.showing())
        })
        .unwrap();
    activate(t, cx).await;
    t.send(WM_MOUSEMOVE, 140., 1., false);
    wait(cx, 540).await;
    t.send(WM_MOUSEMOVE, 54., 14., false);
    shot(cx, t, "fullscreen-settings").await;
    handle
        .update(cx, |v, _, _| assert!(v.lights.hovered()))
        .unwrap();
    t.click(54., 14.);
    wait(cx, 600).await;
    handle
        .update(cx, |_, w, _| assert!(!w.is_fullscreen()))
        .unwrap();
    assert_eq!(frames(t)[1], original);
    eprintln!("Settings quarter screen, restore, fullscreen slide and exit passed");
    t.send(WM_MOUSEMOVE, 105., 26., false);
}

// Windows inserts genuine WM_MOUSEMOVE events as a window appears under
// the pointer or changes its bounds. Keep those out of the timed hover
// tests. The high bit is outside the low word used by MK_* flags. Only the
// disposable HWND is subclassed, and GPUI still processes actual messages.
pub(super) const TEST_MOVE: usize = 1 << 30;
pub(super) fn leave_window(t: LightTarget) {
    unsafe {
        SendMessageW(t.hwnd as _, WM_MOUSELEAVE, TEST_MOVE, 0);
    }
}

pub(super) struct FixturePointer(isize);
impl FixturePointer {
    pub(super) fn new(target: LightTarget) -> Self {
        use windows_sys::Win32::UI::Shell::SetWindowSubclass;
        unsafe {
            assert_ne!(
                SetWindowSubclass(target.hwnd as _, Some(pointer_message), TEST_MOVE, 0),
                0
            );
        }
        Self(target.hwnd)
    }
}
impl Drop for FixturePointer {
    fn drop(&mut self) {
        unsafe {
            windows_sys::Win32::UI::Shell::RemoveWindowSubclass(
                self.0 as _,
                Some(pointer_message),
                TEST_MOVE,
            );
        }
    }
}
unsafe extern "system" fn pointer_message(
    hwnd: windows_sys::Win32::Foundation::HWND,
    msg: u32,
    w: usize,
    l: isize,
    _: usize,
    _: usize,
) -> isize {
    use windows_sys::Win32::UI::{Shell::DefSubclassProc, WindowsAndMessaging::WM_NCMOUSEMOVE};
    match msg {
        WM_MOUSEMOVE | WM_MOUSELEAVE if w & TEST_MOVE != 0 => unsafe {
            DefSubclassProc(hwnd, msg, w & !TEST_MOVE, l)
        },
        WM_MOUSEMOVE | WM_NCMOUSEMOVE | WM_MOUSELEAVE | WM_NCMOUSELEAVE => 0,
        _ => unsafe { DefSubclassProc(hwnd, msg, w, l) },
    }
}

pub(super) async fn fullscreen(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    wait(cx, 650).await;
    activate(t, cx).await;
    let check = |cx: &mut gpui::AsyncWindowContext, over| {
        view.update_in(cx, |v, w, _| {
            assert!(w.is_fullscreen());
            assert_eq!(
                v.lights.hovered(),
                over,
                "fullscreen lights at {:?}",
                w.mouse_position()
            );
        })
        .unwrap()
    };
    let size = view
        .update_in(cx, |v, _, _| v.focused_pane().unwrap().fixture_cols())
        .unwrap();
    // The hidden overlay exposes the ordinary tab strip. Its empty
    // portion must not hand the fullscreen window to the system move loop.
    t.expect_hit(680., 23., false, cx).await;
    t.expect_locked_frame();
    // Brush the reveal edge and immediately return to the workspace.
    // After settling, moving over the old controls must not resurrect them.
    t.send(WM_MOUSEMOVE, 54., 1., false);
    t.send(WM_MOUSEMOVE, 300., 125., false);
    wait(cx, 500).await;
    t.send(WM_MOUSEMOVE, 54., 14., false);
    shot(cx, t, "fullscreen-hidden").await;
    check(cx, false);
    // A held gesture crossing the top edge must leave the tabs exposed.
    t.send(WM_MOUSEMOVE, 54., 1., true);
    wait(cx, 510).await;
    t.send(WM_MOUSEMOVE, 54., 14., false);
    wait(cx, 100).await;
    check(cx, false);
    for pass in 0..5 {
        let edge_x = if pass == 0 { 54. } else { 280. };
        t.send(WM_MOUSEMOVE, edge_x, 1., false);
        wait(cx, 550).await;
        t.expect_hit(54., 14., false, cx).await;
        wait(cx, 130).await;
        check(cx, true);
        if pass == 0 {
            // Return over the visible part, never touching the two-pixel
            // reveal edge. A fully hidden bar is tested separately above.
            if !crate::config::reduce_motion() {
                t.send(WM_MOUSEMOVE, 300., 125., false);
                t.send(WM_MOUSEMOVE, 54., 14., false);
                wait(cx, 510).await;
                check(cx, true);
                // A down without a move can catch the same animation.
                t.send(WM_MOUSEMOVE, 300., 125., false);
                t.send(WM_LBUTTONDOWN, 54., 14., true);
                wait(cx, 510).await;
                check(cx, true);
                t.send(WM_MOUSEMOVE, 14., 14., true);
                t.send(WM_LBUTTONUP, 14., 14., false);
                wait(cx, 120).await;
                check(cx, true);
                eprintln!("Fullscreen reentry by move and direct press preserved the controls");
            }
            t.send(WM_MOUSEMOVE, 54., 14., false);
            shot(cx, t, "fullscreen-reenter").await;
            check(cx, true);
            t.send(WM_MOUSEMOVE, 300., 125., false);
            wait(cx, 500).await;
            shot(cx, t, "fullscreen-away").await;
            check(cx, false);
        } else if pass == 1 {
            leave_window(t);
            wait(cx, 500).await;
            shot(cx, t, "fullscreen-leave").await;
            check(cx, false);
        } else if pass == 2 {
            t.send(WM_LBUTTONDOWN, 54., 14., true);
            wait(cx, 90).await;
            t.send(WM_MOUSEMOVE, 300., 125., true);
            shot(cx, t, "fullscreen-drag-held").await;
            t.send(WM_LBUTTONUP, 300., 125., false);
            wait(cx, 490).await;
            shot(cx, t, "fullscreen-drag-release").await;
            check(cx, false);
            eprintln!("Fullscreen controls hid on an outside release without another move");
        } else if pass == 3 {
            // Windows can end tracking without delivering another mouse event.
            // The bar must stay up through a repaint, then tuck away on cancel.
            t.send(WM_MOUSEMOVE, 280., 14., false);
            t.send(WM_LBUTTONDOWN, 280., 14., true);
            t.send(WM_MOUSEMOVE, 300., 125., true);
            wait(cx, 90).await;
            cx.update(|w, _| w.refresh()).unwrap();
            wait(cx, 480).await;
            shot(cx, t, "fullscreen-cancel-held").await;
            t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
            wait(cx, 540).await;
            shot(cx, t, "fullscreen-cancelled").await;
            check(cx, false);
            t.send(WM_LBUTTONUP, 300., 125., false);
            wait(cx, 80).await;
        } else {
            // Drag from empty toolbar space, force a repaint away from the
            // bar, then return directly over green. Only release restores
            // rollover, and this press cannot toggle fullscreen.
            t.send(WM_MOUSEMOVE, 280., 14., false);
            t.send(WM_LBUTTONDOWN, 280., 14., true);
            t.send(WM_MOUSEMOVE, 300., 125., true);
            wait(cx, 90).await;
            cx.update(|w, _| w.refresh()).unwrap();
            wait(cx, 480).await;
            t.send(WM_MOUSEMOVE, 54., 14., true);
            wait(cx, 100).await;
            check(cx, false);
            t.send(WM_LBUTTONUP, 54., 14., false);
            wait(cx, 160).await;
            check(cx, true);
        }
    }
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.focused_pane().unwrap().fixture_cols(), size)
    })
    .unwrap();
}

fn set_option(t: LightTarget, down: bool) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::VK_MENU,
        WindowsAndMessaging::{WM_SYSKEYDOWN, WM_SYSKEYUP},
    };
    unsafe {
        if down {
            t.with_option(|| {
                SendMessageW(t.hwnd as _, WM_SYSKEYDOWN, VK_MENU as _, 0x20380001);
            });
        } else {
            SendMessageW(t.hwnd as _, WM_SYSKEYUP, VK_MENU as _, 0xc0380001_u32 as isize);
        }
    };
}

pub(super) async fn file_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    use AppMenuCategory::File;
    let keys = |cx: &mut gpui::AsyncWindowContext, sequence: &str| {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    };
    keys(cx, "f10 right end");
    shot(cx, t, "app-menu-file").await;
    keys(cx, "home down");
    for (alt, name) in [
        (false, "app-menu-session"),
        (true, "app-menu-session-host"),
        (false, "app-menu-session-back"),
    ] {
        set_option(t, alt);
        shot(cx, t, name).await;
        view.update_in(cx, |v, w, _| {
            assert_eq!(w.modifiers().alt, alt, "{name}");
            assert!(matches!(v.overlay, ActiveOverlay::AppMenu(File, Some(1))));
            let expected = if alt { AppCommand::NewSessionOnHost } else { AppCommand::NewSession };
            assert_eq!(v.menu_items(File, w)[1].command, Some(expected));
        }).unwrap();
    }
    keys(cx, "escape");
}

pub(super) async fn help_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    let keys = |cx: &mut gpui::AsyncWindowContext, sequence: &str| {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    };
    for (language, name, page) in [
        (Language::English, "app-menu-help", "index.html"),
        (Language::SimplifiedChinese, "app-menu-help-zh", "zh-Hans.html"),
        (Language::English, "shortcut", "index.html"),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.language = language;
            cx.notify();
        }).unwrap();
        if name == "shortcut" {
            keys(cx, "ctrl-shift-/");
        } else {
            keys(cx, "f10 left");
            shot(cx, t, name).await;
            view.update_in(cx, |v, w, _| {
                assert!(matches!(v.overlay, ActiveOverlay::AppMenu(AppMenuCategory::Help, Some(0))));
                assert_eq!(v.menu_items(AppMenuCategory::Help, w)[0].command, Some(AppCommand::ShowHelp));
            }).unwrap();
            if language.is_chinese() {
                t.click(90., 99.);
            } else {
                keys(cx, "enter");
            }
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        loop {
            wait(cx, 40).await;
            let opened = view.update_in(cx, |v, _, cx| {
                let Some(delivered) = cx.try_global::<help::Delivered>() else { return false };
                let path = delivered.0.to_file_path().unwrap();
                matches!(v.overlay, ActiveOverlay::None) && path.ends_with(page)
                    && path.is_file() && path.with_file_name("macos/style.css").is_file()
            }).unwrap();
            if opened { break; }
            assert!(std::time::Instant::now() < deadline, "Help dispatch failed: {name}");
        }
    }
    t.send(WM_MOUSEMOVE, 1000., 710., false);
    eprintln!("Local Help: English Enter, Chinese click and Ctrl+Shift+/ verified without launching a browser");
}

pub(super) async fn view_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    use AppMenuCategory as Cat;
    let keys = |cx: &mut gpui::AsyncWindowContext, sequence: &str| {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    };
    activate(t, cx).await;
    keys(cx, "f10 left left left home down down down down right");
    for (seq, cat, row, name) in [
        ("", Cat::Customize, 0, "app-menu-customize"),
        ("down right", Cat::Scheme, 0, "app-menu-scheme"),
        ("left down right", Cat::Tabs, 0, "app-menu-tabs"),
        ("escape down enter", Cat::Panes, 0, "app-menu-panes"),
        ("left down space", Cat::Interface, 0, "app-menu-interface"),
    ] {
        keys(cx, seq);
        shot(cx, t, name).await;
        view.update_in(cx, |v, w, _| {
            assert!(matches!(v.overlay, ActiveOverlay::AppMenu(c, Some(i)) if c == cat && i == row), "{name}");
            let items = v.menu_items(cat, w);
            if cat != Cat::Customize {
                assert_eq!(items.iter().filter(|item| item.checked).count(),
                    1 + usize::from(cat == Cat::Interface && v.prefs.tint_with_theme));
            }
        }).unwrap();
    }
    // Escape backs out one level. Hover into the sibling and select Left Side.
    keys(cx, "escape escape");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::AppMenu(Cat::View, Some(6))));
    }).unwrap();
    for (x, y) in [(418., 235.), (520., 303.), (780., 332.)] {
        t.send(WM_MOUSEMOVE, x, y, false);
        wait(cx, 130).await;
    }
    shot(cx, t, "app-menu-tabs-hover").await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::AppMenu(Cat::Tabs, Some(1))));
    }).unwrap();
    t.click(780., 332.);
    wait(cx, 480).await;
    view.update_in(cx, |v, w, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.prefs.tab_style, TabStyle::Left);
        assert!(v.menu_items(Cat::Tabs, w)[1].checked);
    }).unwrap();
    t.send(WM_MOUSEMOVE, 1020., 700., false);
    keys(cx, "f10 left left left home down down down down right down down right");
    shot(cx, t, "app-menu-tabs-left").await;
    keys(cx, "enter");
    wait(cx, 490).await;
    view.update_in(cx, |v, w, _| {
        assert_eq!(v.prefs.tab_style, TabStyle::Above);
        assert!(v.menu_items(Cat::Tabs, w)[0].checked);
        assert!(matches!(v.overlay, ActiveOverlay::None));
    }).unwrap();
    eprintln!("View menus: nesting, arrows, Escape, pointer selection and layout restoration passed");
}

pub(super) async fn find_menu(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    use AppMenuCategory as Cat;
    let keys = |cx: &mut gpui::AsyncWindowContext, s: &str| {
        for k in s.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
                .unwrap();
        }
    };
    activate(t, cx).await;
    keys(cx, "f10 right right end right down");
    shot(cx, t, "app-menu-find").await;
    view.update_in(cx, |v, w, _| {
        assert!(matches!(
            v.overlay,
            ActiveOverlay::AppMenu(Cat::Find, Some(0))
        ));
        let items = v.menu_items(Cat::Edit, w);
        for i in [0, 1, 2, 3, 4, 6] {
            assert!(!items[i].enabled);
        }
        assert_eq!(items[8].command, Some(AppCommand::InsertPath));
        assert_eq!(items[9].submenu, Some(Cat::Find));
    })
    .unwrap();
    for k in ["left", "escape"] {
        keys(cx, k);
        view.update_in(cx, |v, _, _| {
            assert!(matches!(
                v.overlay,
                ActiveOverlay::AppMenu(Cat::Edit, Some(9))
            ))
        })
        .unwrap();
        keys(cx, "enter");
    }
    keys(cx, "enter");
    wait(cx, 200).await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::Find { .. }))
    })
    .unwrap();
    keys(cx, "escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify()
    })
    .unwrap();
    keys(cx, "f10 right right");
    wait(cx, 200).await;
    t.send(WM_MOUSEMOVE, 412., 341., false);
    wait(cx, 220).await;
    t.send(WM_MOUSEMOVE, 514., 341., false);
    shot(cx, t, "app-menu-find-zh").await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(
            v.overlay,
            ActiveOverlay::AppMenu(Cat::Find, Some(0))
        ))
    })
    .unwrap();
    t.click(514., 341.);
    wait(cx, 200).await;
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::Find { .. }));
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    keys(cx, "escape");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None))
    })
    .unwrap();
    t.send(WM_MOUSEMOVE, 500., 22., false);
}

pub(super) async fn window_list(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    t: LightTarget,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetWindow, IsIconic, GW_HWNDNEXT};
    let keys = |cx: &mut gpui::AsyncWindowContext, s: &str| {
        for k in s.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx))
                .unwrap();
        }
    };
    let main = cx.window_handle().window_id();
    let (old, sessions) = view.update_in(cx, |v, _, _| {
        (v.active_session, v.sessions.iter().map(|s| s.id).collect::<Vec<_>>())
    }).unwrap();
    keys(cx, "ctrl-n");
    wait(cx, 650).await;
    let other = cx
        .update(|_, cx| {
            cx.windows()
                .into_iter()
                .filter(|h| h.window_id() != main)
                .find_map(|h| h.downcast::<FugueWorkspace>())
        })
        .unwrap()
        .expect("second workspace");
    let (peer, new_session) = other
        .update(cx, |v, w, cx| {
            assert_ne!(v.active_session, old);
            assert_eq!(v.sessions.len(), 1, "New Window must start in its own workspace");
            v.active_session_mut()
                .unwrap()
                .active_tab_mut()
                .unwrap()
                .label = Some("Workspace review".into());
            cx.notify();
            (own_handle(w), v.active_session)
        })
        .unwrap();
    // The peer owns its session. Never inject its UUID into the source
    // workspace or send a second close command there during cleanup.
    let unchanged = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.active_session, old);
            assert!(!v.sessions.iter().any(|s| s.id == new_session));
            assert!(v.sessions.iter().map(|s| s.id).eq(sessions.iter().copied()));
        }).unwrap();
    };
    wait(cx, 250).await;
    unchanged(cx);
    activate(t, cx).await;
    keys(cx, "f10 left left end up up");
    shot(cx, t, "app-menu-windows").await;
    let peer_last = view
        .update_in(cx, |v, w, _| {
            let ActiveOverlay::AppMenu(cat, Some(row)) = v.overlay else {
                panic!("window list")
            };
            let items = v.menu_items(cat, w);
            assert_eq!(items[row].command, Some(AppCommand::BringAllToFront));
            assert_eq!(items.len() - row, 4);
            assert_eq!(
                items.iter().find(|i| i.checked).unwrap().command,
                Some(AppCommand::ActivateWindow(main))
            );
            let entry = v
                .menu_windows
                .iter()
                .find(|e| e.id == other.window_id())
                .unwrap();
            assert!(
                entry.title.starts_with("Workspace review - "),
                "{:?}",
                entry.title
            );
            assert!(!entry.minimized);
            v.menu_windows.last().unwrap().id == other.window_id()
        })
        .unwrap();
    keys(cx, "enter");
    wait(cx, 300).await;
    assert_eq!(
        unsafe { GetWindow(t.hwnd as _, GW_HWNDNEXT) } as isize,
        peer
    );
    other.update(cx, |_, w, _| w.minimize_window()).unwrap();
    wait(cx, 350).await;
    activate(t, cx).await;
    keys(cx, "f10 left left end up up enter");
    wait(cx, 250).await;
    assert_ne!(unsafe { IsIconic(peer as _) }, 0);
    keys(cx, "f10 left left end");
    if !peer_last {
        keys(cx, "up");
    }
    shot(cx, t, "app-menu-minimized").await;
    view.update_in(cx, |v, w, _| {
        let ActiveOverlay::AppMenu(cat, Some(row)) = v.overlay else {
            panic!("minimized window")
        };
        assert_eq!(
            v.menu_items(cat, w)[row].command,
            Some(AppCommand::ActivateWindow(other.window_id()))
        );
        assert!(
            v.menu_windows
                .iter()
                .find(|e| e.id == other.window_id())
                .unwrap()
                .minimized
        );
    })
    .unwrap();
    keys(cx, "enter");
    wait(cx, 500).await;
    assert_eq!(unsafe { IsIconic(peer as _) }, 0);
    other
        .update(cx, |v, w, cx| {
            v.execute_command(AppCommand::CloseWindow, w, cx)
        })
        .unwrap();
    wait(cx, 350).await;
    activate(t, cx).await;
    keys(cx, "f10 left left end");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.menu_windows.len(), 1);
        assert_eq!(v.menu_windows[0].id, main);
    })
    .unwrap();
    keys(cx, "escape");
    unchanged(cx);
    wait(cx, 250).await;
    eprintln!("Window menu: native titles, bring all, minimized state, restore and closed peer removal verified");
}
