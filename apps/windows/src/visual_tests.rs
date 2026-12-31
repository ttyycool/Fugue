//! Opt-in debug fixture. Capture only this GPUI window, without desktop input.
use super::*;
#[path="visual_command_notice.rs"]
mod command_notice_roundtrip;
#[path="visual_updates.rs"]
mod updates_roundtrip;
#[path="visual_session_start.rs"]
mod session_start_roundtrip;
#[path="visual_web.rs"]
mod web_roundtrip;
#[path="visual_server_labels.rs"]
mod server_labels;
#[path="visual_themes.rs"]
mod schemes_roundtrip;
#[path="visual_permissions.rs"]
mod permissions_roundtrip;
#[path="visual_onboarding.rs"]
mod onboarding_roundtrip;
#[path="visual_pickers.rs"]
mod picker_roundtrip;
#[path="visual_directory.rs"]
mod directory_roundtrip;
#[path="visual_values.rs"]
mod value_roundtrip;
#[path="visual_outside.rs"]
mod outside_roundtrip;
#[path="visual_tab_input.rs"]
mod tab_input_roundtrip;
#[path="visual_strip_scroll.rs"]
mod strip_scroll;
#[path="visual_peers.rs"]
mod peer_roundtrip;
#[path="visual_sessions.rs"]
mod groups_roundtrip;
#[path="visual_toolbar.rs"]
mod toolbar_roundtrip;
#[path="visual_preview.rs"]
mod preview_roundtrip;
#[path="visual_keymap.rs"]
mod keymap_roundtrip;
#[path="visual_panel.rs"]
mod panel_roundtrip;
#[path="visual_session_targets.rs"]
mod session_targets;
#[path="visual_offline.rs"]
mod offline_roundtrip;
#[path="visual_shortcut_groups.rs"]
mod shortcut_groups_roundtrip;
#[path="visual_tab_keys.rs"]
mod tab_keys_roundtrip;
#[path="visual_pane_keys.rs"]
mod pane_keys_roundtrip;
#[path="visual_float_drag.rs"]
mod float_drag_roundtrip;
#[path="visual_divider.rs"]
mod divider_roundtrip;
#[path="visual_sidebar_resize.rs"]
mod sidebar_resize_roundtrip;
#[path="visual_footer.rs"]
mod footer_roundtrip;
#[path="visual_activity.rs"]
mod activity_roundtrip;
#[path="visual_attention.rs"]
mod attention_roundtrip;
#[path="visual_lift.rs"]
mod lift_roundtrip;
#[path="visual_pane_motion.rs"]
mod pane_motion_roundtrip;
#[path="visual_prompts.rs"]
mod prompts_roundtrip;
#[path="visual_focus.rs"]
mod focus_roundtrip;
#[path="visual_presentation.rs"]
mod presentation_roundtrip;
#[path="visual_close.rs"]
mod close_roundtrip;
#[path = "visual_viewport.rs"]
mod viewport_roundtrip;
#[path = "visual_titles.rs"]
mod titles_roundtrip;
#[path = "visual_cursor.rs"]
mod cursor_roundtrip;
#[path = "visual_dpi.rs"]
mod dpi_roundtrip;
#[path = "visual_ime.rs"]
mod ime_roundtrip;
#[path = "visual_slider.rs"]
mod slider_roundtrip;
#[path = "visual_badge.rs"]
mod badge_roundtrip;
#[path="visual_status.rs"]
mod status_roundtrip;
#[path="visual_notices.rs"]
mod notice_roundtrip;
#[path="visual_catalog.rs"]
mod catalog_roundtrip;
#[path="visual_shared.rs"]
mod shared_roundtrip;
#[path="visual_quit.rs"]
mod quit_roundtrip;
#[path="visual_reconnect.rs"]
mod reconnect_roundtrip;
#[path="visual_deck_tabs.rs"]
mod deck_tabs;
#[path="visual_drop.rs"]
mod native_drop;
#[path="visual_hosts.rs"]
mod host_roundtrip;
#[path="visual_composer.rs"]
mod composer_roundtrip;

pub(super) fn tray_server() -> (impl Drop, Arc<FugueClient>) {
    let mut server = host_roundtrip::Sandbox::new();
    let client = server.start();
    (server, client)
}
#[path="visual_tiles.rs"]
mod tile_roundtrip;
use raw_window_handle::{HasWindowHandle, RawWindowHandle};
use windows_sys::Win32::{
    Foundation::RECT, Graphics::Gdi::*, Storage::Xps::PrintWindow,
    UI::WindowsAndMessaging::GetClientRect,
};

pub(super) fn own_handle(window: &Window) -> isize {
    let RawWindowHandle::Win32(handle) = HasWindowHandle::window_handle(window).unwrap().as_raw()
    else {
        unreachable!()
    };
    handle.hwnd.get()
}

// Let the native close path deliver activation changes before GPUI removes
// the peer. The HWND can outlive its GPUI handle by another dispatcher tick.
async fn close_peer_window(peer: gpui::WindowHandle<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::WindowsAndMessaging::IsWindow;
    let hwnd = peer.update(cx, |_, w, cx| {
        let hwnd = own_handle(w);
        close_native(w, cx);
        hwnd
    }).unwrap();
    let deadline = std::time::Instant::now() + Duration::from_secs(2);
    while peer.update(cx, |_, _, _| ()).is_ok() || unsafe { IsWindow(hwnd as _) != 0 } {
        assert!(std::time::Instant::now() < deadline, "Peer workspace did not close");
        cx.background_executor().timer(Duration::from_millis(20)).await;
    }
}

// PrintWindow captures only the client area. Verify the actual compositor
// attributes as well, on both the active window and its inactive owner.
fn verify_frame(window: &Window, dark: bool, name: &str, settings: bool) {
    use windows_sys::Win32::Graphics::Dwm::*;
    let hwnd = own_handle(window);
    let read = |attr: i32| {
        let mut value = 0u32;
        let status = unsafe {
            DwmGetWindowAttribute(
                hwnd as _,
                attr as u32,
                std::ptr::from_mut(&mut value).cast(),
                std::mem::size_of::<u32>() as u32,
            )
        };
        (status == 0).then_some(value)
    };
    let square = window.is_maximized() || window.is_fullscreen();
    let corner = read(DWMWA_WINDOW_CORNER_PREFERENCE);
    let immersive = read(DWMWA_USE_IMMERSIVE_DARK_MODE);
    if let Some(value) = corner {
        assert_eq!(value as i32, if square { DWMWCP_DONOTROUND } else { DWMWCP_ROUND }, "{name}");
    }
    if let Some(value) = immersive {
        assert_eq!(value != 0, dark, "{name}");
    }
    // Inspect the real client-to-frame offset. PrintWindow does not show
    // clipping by the window manager, and the DWM preference alone cannot
    // distinguish the workspace from the wider settings curve.
    unsafe {
        use windows_sys::Win32::UI::Accessibility::{HIGHCONTRASTW, HCF_HIGHCONTRASTON};
        use windows_sys::Win32::{Foundation::POINT, Graphics::Gdi::*, UI::{HiDpi::GetDpiForWindow, WindowsAndMessaging::*}};
        let h = hwnd as _;
        let mask = CreateRectRgn(0, 0, 0, 0);
        assert!(!mask.is_null());
        let present = GetWindowRgn(h, mask) != 0;
        let mut contrast: HIGHCONTRASTW = std::mem::zeroed();
        contrast.cbSize = std::mem::size_of_val(&contrast) as u32;
        let normal = SystemParametersInfoW(SPI_GETHIGHCONTRAST, contrast.cbSize,
            std::ptr::from_mut(&mut contrast).cast(), 0) != 0 && contrast.dwFlags & HCF_HIGHCONTRASTON == 0;
        if normal {
            assert_eq!(present, !square, "unexpected region at {name}");
        }
        if present && !square && normal {
            let mut outer: RECT = std::mem::zeroed();
            let mut client: RECT = std::mem::zeroed();
            let mut pt = POINT { x: 0, y: 0 };
            assert_ne!(GetWindowRect(h, &mut outer), 0);
            assert_ne!(GetClientRect(h, &mut client), 0);
            assert_ne!(ClientToScreen(h, &mut pt), 0);
            let (x, y) = (pt.x - outer.left, pt.y - outer.top);
            let dpi = GetDpiForWindow(h) as i32;
            let sample = ((if settings { 5 } else { 2 }) * dpi + 48) / 96;
            for (a, sx) in [(x, 1), (x + client.right - 1, -1)] {
                for (b, sy) in [(y, 1), (y + client.bottom - 1, -1)] {
                    assert_eq!(PtInRegion(mask, a + sx*sample, b + sy*sample), 0, "{name} exposed corner");
                    let inside = 12*dpi/96;
                    assert_ne!(PtInRegion(mask, a + sx*inside, b + sy*inside), 0, "{name} clipped content");
                }
            }
            let mut visible:RECT=std::mem::zeroed();
            assert_ne!(GetRgnBox(mask,&mut visible),0);
            assert_eq!((visible.left,visible.top,visible.right,visible.bottom),
                (x,y,x+client.right,y+client.bottom),"{name} non-client rim");
            // Do not SendMessage(WM_NCHITTEST) inside this GPUI update.
            // The real pointer driver checks all eight native directions
            // from outside the render callback in check_caption_drag.py.
            assert_ne!(PtInRegion(mask, x + client.right/2, y), 0, "{name} clipped title");
            assert_eq!(PtInRegion(mask, x + 6*dpi/96, y + 6*dpi/96) == 0, settings, "{name} wrong corner profile");
        }
        DeleteObject(mask);
    }
    eprintln!("Native frame {name} corner={corner:?} dark={immersive:?} settings={settings}");
}

pub(super) fn capture(handle: isize, name: &str) {
    let path = FuguePreferences::config_path().with_file_name(format!("{name}.png"));
    window_pixels(handle).save(path).unwrap();
}

// Exercise the same point on the button in both hosts. It is inside a
// six-point rounded rectangle and outside a capsule of the same dimensions.
pub(super) async fn history_close_tracking(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncApp,
) {
    let (settings, standalone) = view.update(cx, |v, _| {
        (v.settings_window.unwrap(), v.search.server_only)
    }).unwrap();
    let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let executor = cx.background_executor().clone();
    let wait = |ms| executor.timer(Duration::from_millis(ms));
    let hwnd = target.hwnd;
    let prefix = if standalone { "server-settings" } else { "settings-schedules" };
    let shot = |state| {
        let name = format!("{prefix}-history-close-{state}");
        executor.spawn(async move { capture(hwnd, &name) })
    };
    shot("idle").await;
    target.left_down(584., 491.);
    wait(140).await;
    view.update(cx, |v, _| assert!(v.switches.pressed.has_active_press())).unwrap();
    shot("held").await;
    target.send(WM_MOUSEMOVE, 608., 482., true);
    wait(145).await;
    view.update(cx, |v, _| {
        assert_eq!(v.switches.pressed.has_active_press(), !standalone);
    }).unwrap();
    shot("edge").await;
    target.left_up(610., 480.);
    wait(215).await;
    view.update(cx, |v, _| {
        assert!(!v.switches.pressed.has_active_press());
        v.check_schedule_dialog("settings-schedules-runs-empty");
    }).unwrap();
    shot("cancel").await;
    target.click(608., 482.);
    wait(260).await;
    if standalone {
        view.update(cx, |v, _| v.check_schedule_dialog("settings-schedules-runs-empty")).unwrap();
        target.click(584., 491.);
        wait(260).await;
    }
    view.update(cx, |v, _| assert!(v.schedule_dialog_closed())).unwrap();
    shot("dismissed").await;
    eprintln!("{prefix} history button respected the host outline on drag, release and click");
}

// PrintWindow on an owner does not include separate owned windows.
// Keep both captures and check the popup's real non-activating hit test.
async fn capture_tip_popup(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    name: &str,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    let (owner, popup) = view.update_in(cx, |v, w, cx| {
        (own_handle(w), v.tips.popup_probe(w, v.theme(), cx))
    }).unwrap();
    let Some((hwnd, expected)) = popup else { return };
    unsafe {
        assert_eq!(GetWindow(hwnd as _, GW_OWNER) as isize, owner);
        assert_ne!(IsWindowVisible(hwnd as _), 0);
        assert_ne!(GetForegroundWindow() as isize, hwnd);
        let flags = WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_LAYERED;
        assert_eq!(GetWindowLongPtrW(hwnd as _, GWL_EXSTYLE) as u32 & flags, flags);
        assert_eq!(SendMessageW(hwnd as _, WM_NCHITTEST, 0, 0), HTTRANSPARENT as isize);
        let mut bounds: RECT = std::mem::zeroed();
        assert_ne!(GetWindowRect(hwnd as _, &mut bounds), 0);
        let actual = [bounds.left, bounds.top, bounds.right - bounds.left, bounds.bottom - bounds.top];
        assert!(actual.iter().zip(expected).all(|(&a, b)| a.abs_diff(b) <= 1),
            "{name} native tip bounds {actual:?}, expected {expected:?}");
        assert_eq!(
            windows_sys::Win32::UI::Input::KeyboardAndMouse::GetActiveWindow() as isize, owner,
            "{name} changed the active window"
        );
    }
    let name = format!("{name}-popup");
    cx.background_executor().spawn(async move { capture(hwnd, &name) }).await;
}

fn window_pixels(handle: isize) -> image::RgbaImage {
    let hwnd = handle as *mut _;
    // All handles belong to this window. Restore the selected bitmap before
    // reading it back and release GDI resources before writing to disk.
    unsafe {
        let mut rect: RECT = std::mem::zeroed();
        assert_ne!(GetClientRect(hwnd, &mut rect), 0);
        let (w, h) = (rect.right, rect.bottom);
        let dc = GetDC(hwnd);
        let mem = CreateCompatibleDC(dc);
        let bmp = CreateCompatibleBitmap(dc, w, h);
        let old = SelectObject(mem, bmp);
        let printed = PrintWindow(hwnd, mem, 3);
        SelectObject(mem, old);
        let mut info: BITMAPINFO = std::mem::zeroed();
        info.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
        info.bmiHeader.biWidth = w;
        info.bmiHeader.biHeight = -h;
        info.bmiHeader.biPlanes = 1;
        info.bmiHeader.biBitCount = 32;
        let mut data = vec![0u8; w as usize * h as usize * 4];
        let lines = GetDIBits(
            mem,
            bmp,
            0,
            h as u32,
            data.as_mut_ptr().cast(),
            &mut info,
            DIB_RGB_COLORS,
        );
        DeleteObject(bmp);
        DeleteDC(mem);
        ReleaseDC(hwnd, dc);
        assert_ne!(printed, 0);
        assert_eq!(lines, h);
        for pixel in data.chunks_exact_mut(4) {
            pixel.swap(0, 2);
            pixel[3] = 255;
        }
        image::RgbaImage::from_raw(w as u32, h as u32, data).unwrap()
    }
}

use windows_sys::Win32::UI::WindowsAndMessaging::{
    PostMessageW, SendMessageW, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEMOVE,
};

impl FugueWorkspace {
    fn open_pane_menu(
        &mut self,
        pane: Uuid,
        position: Point<Pixels>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let event = MouseDownEvent { button: MouseButton::Right, position, ..Default::default() };
        self.pane_context_down(pane, &event, w, cx);
    }

    fn open_tab_menu(
        &mut self,
        owner: uuid::Uuid,
        tab: uuid::Uuid,
        position: gpui::Point<gpui::Pixels>,
        w: &mut Window,
        cx: &mut gpui::Context<Self>,
    ) {
        let event = gpui::MouseDownEvent {
            button: gpui::MouseButton::Right,
            position,
            ..Default::default()
        };
        self.tab_context_down(owner, tab, &event, w, cx);
    }
}

#[derive(Clone, Copy)]
pub(super) struct LightTarget {
    hwnd: isize,
    scale: f32,
}

impl LightTarget {
    pub(super) fn new(window: &Window) -> Self {
        Self {
            hwnd: own_handle(window),
            scale: window.scale_factor(),
        }
    }

    fn position(self, x: f32, y: f32) -> isize {
        let word = |p: f32| (p * self.scale).round() as i32 as u16 as isize;
        (word(y) << 16) | word(x)
    }

    fn send(self, msg: u32, x: f32, y: f32, held: bool) {
        let pos = self.position(x, y);
        unsafe {
            let tag=if msg==WM_MOUSEMOVE {tile_roundtrip::TEST_MOVE} else {0};
            assert_ne!(PostMessageW(self.hwnd as _, msg, held as usize | tag, pos), 0);
        }
    }

    pub(super) fn right_click(self, x: f32, y: f32) {
        use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
        self.send(WM_MOUSEMOVE, x, y, false);
        // MK_RBUTTON only. MK_LBUTTON would turn this into a chord.
        unsafe {
            assert_ne!(PostMessageW(self.hwnd as _, WM_RBUTTONDOWN, 2, self.position(x, y)), 0);
        }
        self.send(WM_RBUTTONUP, x, y, false);
    }

    async fn ensure_active(self, cx: &mut gpui::AsyncWindowContext) {
        // Posted client messages bypass the activation that comes with
        // a physical click. Let the focus observer run before testing hover.
        if !cx.update(|w, _| w.is_window_active()).unwrap() {
            cx.update(|w, _| w.activate_window()).unwrap();
            unsafe { windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(self.hwnd as _); }
            for _ in 0..30 {
                cx.background_executor().timer(Duration::from_millis(40)).await;
                if cx.update(|w, _| w.is_window_active()).unwrap() {
                    return;
                }
            }
            panic!("test window inactive before pointer input");
        }
    }

    pub(super) fn left_down(self, x: f32, y: f32) {
        self.send(WM_MOUSEMOVE, x, y, false);
        self.send(WM_LBUTTONDOWN, x, y, true);
    }

    pub(super) fn left_up(self, x: f32, y: f32) {
        self.send(WM_LBUTTONUP, x, y, false);
    }

    pub(super) fn click(self, x: f32, y: f32) {
        self.left_down(x, y);
        self.left_up(x, y);
    }

    pub(super) fn select_label(self, x: f32, end: f32, y: f32) {
        self.send(WM_MOUSEMOVE, x, y, false);
        self.send(WM_LBUTTONDOWN, x, y, true);
        self.send(WM_MOUSEMOVE, end, y, true);
        self.send(WM_LBUTTONUP, end, y, false);
    }

    // Taskbar and system-menu actions bypass the mouse hit test. Address
    // only the fixture HWND and check each command before issuing the next.
    fn expect_locked_frame(self) {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetWindowRect, IsIconic, IsZoomed, SC_MAXIMIZE, SC_MINIMIZE, SC_RESTORE, WM_SYSCOMMAND,
        };
        let hwnd = self.hwnd as _;
        let frame = || unsafe {
            let mut rect: windows_sys::Win32::Foundation::RECT = std::mem::zeroed();
            assert_ne!(GetWindowRect(hwnd, &mut rect), 0);
            assert_eq!(IsIconic(hwnd), 0, "locked window was minimized");
            (rect.left, rect.top, rect.right, rect.bottom, IsZoomed(hwnd) != 0)
        };
        let original = frame();
        for command in [SC_MINIMIZE, SC_MAXIMIZE, SC_RESTORE] {
            unsafe { SendMessageW(hwnd, WM_SYSCOMMAND, command as usize, 0) };
            assert_eq!(frame(), original, "system command {command:#x} changed a locked window");
        }
    }

    // Direct client mouse messages alone also reach a control hidden behind
    // HTCAPTION. Exercise Windows' real non-client hit test after each move.
    async fn expect_hit(self, x: f32, y: f32, drag: bool, cx: &mut gpui::AsyncWindowContext) {
        use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::*};
        // Use exactly the same device pixel as WM_MOUSEMOVE. The caption
        // guard rejects a stale position even if it differs by just one pixel.
        let location = self.position(x, y);
        let mut p = POINT {
            x: location as i16 as i32,
            y: (location >> 16) as i16 as i32,
        };
        unsafe {
            assert_ne!(ClientToScreen(self.hwnd as _, &mut p), 0);
        }
        let pos = (((p.y as u16) as isize) << 16) | (p.x as u16) as isize;
        let expected = if drag { HTCAPTION } else { HTCLIENT } as isize;
        let mut hits = [0isize; 6];
        for hit in &mut hits {
            self.send(WM_MOUSEMOVE, x, y, false);
            cx.background_executor()
                .timer(Duration::from_millis(70))
                .await;
            *hit = unsafe { SendMessageW(self.hwnd as _, WM_NCHITTEST, 0, pos) };
            if *hit == expected {
                return;
            }
        }
        panic!("Native hit test at {x},{y} expected {expected}, got {hits:?}");
    }

    // SetKeyboardState is private to the calling input queue. Restore it before
    // yielding, with no system-wide keystrokes, cursor moves or focus changes.
    fn option_hover(self) {
        self.with_option(|| unsafe {
            SendMessageW(self.hwnd as _, WM_MOUSEMOVE, tile_roundtrip::TEST_MOVE, self.position(69., 23.));
        });
    }

    async fn option_click(self, cx: &mut gpui::AsyncWindowContext) {
        use windows_sys::Win32::UI::{
            Input::KeyboardAndMouse::VK_MENU,
            WindowsAndMessaging::{WM_SYSKEYDOWN, WM_SYSKEYUP},
        };
        let timer = cx.background_executor().clone();
        self.send(WM_MOUSEMOVE, 69., 23., false);
        timer.timer(Duration::from_millis(80)).await;
        self.with_option(|| unsafe {
            SendMessageW(self.hwnd as _, WM_SYSKEYDOWN, VK_MENU as _, 0x20380001);
        });
        self.option_hover();
        timer.timer(Duration::from_millis(85)).await;
        // The input queue has restored the real modifier state during the
        // frame wait. Reapply Alt to the simulated pointer before pressing.
        self.option_hover();
        assert!(cx.update(|w,_|w.modifiers().alt).unwrap(), "Alt down before zoom");
        let pos = self.position(69., 23.);
        self.with_option(|| unsafe {
            SendMessageW(self.hwnd as _, WM_LBUTTONDOWN, 1, pos);
        });
        timer.timer(Duration::from_millis(70)).await;
        self.with_option(|| unsafe {
            SendMessageW(self.hwnd as _, WM_LBUTTONUP, 0, pos);
        });
        unsafe {
            SendMessageW(self.hwnd as _, WM_SYSKEYUP, VK_MENU as _, 0xc0380001_u32 as isize);
        }
    }

    fn control_down(self, x: f32, y: f32) {
        self.control_press(x, y, false);
    }

    fn control_click(self, x: f32, y: f32) {
        self.control_press(x, y, true);
    }

    fn control_press(self, x: f32, y: f32, release: bool) {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{VK_CONTROL, VK_LCONTROL};
        let pos = self.position(x, y);
        self.with_modifier([VK_CONTROL, VK_LCONTROL], || unsafe {
            SendMessageW(self.hwnd as _, WM_MOUSEMOVE, tile_roundtrip::TEST_MOVE, pos);
            SendMessageW(self.hwnd as _, WM_LBUTTONDOWN, 1, pos);
            if release {
                SendMessageW(self.hwnd as _, WM_LBUTTONUP, 0, pos);
            }
        });
    }

    fn with_option(self, run: impl FnOnce()) {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{VK_LMENU, VK_MENU};
        self.with_modifier([VK_MENU, VK_LMENU], run);
    }

    fn with_modifier<const N: usize>(self, keys: [u16; N], run: impl FnOnce()) {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetKeyboardState, SetKeyboardState};
        let mut original = [0u8; 256];
        unsafe {
            assert_ne!(GetKeyboardState(original.as_mut_ptr()), 0);
            let mut state = original;
            for key in keys {
                state[key as usize] = 0x80;
            }
            assert_ne!(SetKeyboardState(state.as_ptr()), 0);
            run();
            assert_ne!(SetKeyboardState(original.as_ptr()), 0);
        }
    }
}

async fn restore_preferences(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("restore", 202.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    shot!("settings-restore");
    let top = view
        .update_in(cx, |v, _, _| {
            f32::from(v.font_ui.sections.borrow()["restore"])
        })
        .unwrap();
    eprintln!("Restore section at {top}");
    target.click(692., top + 44.);
    shot!("settings-restore-on");
    assert!(FuguePreferences::load().restore_sessions_on_launch);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(200);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("restore", 202.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-restore-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.restore_sessions_on_launch = false;
        restore::forget(cx);
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(300);
}

async fn restore_palette(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    for (enabled, shot) in [
        (false, "palette-restore-sessions"),
        (true, "palette-restore-disable"),
    ] {
        let hwnd = view
            .update_in(cx, |v, w, cx| {
                v.execute_command(AppCommand::OpenCommandPalette, w, cx);
                v.replace_text_in_range(None,"restore sessions",w,cx);
                let row = &v.palette_rows("restore sessions", w, cx)[0];
                assert_eq!(
                    row.target,
                    palette_results::Target::Command(AppCommand::ToggleRestoreSessions)
                );
                assert_eq!(
                    row.title.as_ref(),
                    if enabled {
                        "Disable Restore Sessions on Launch"
                    } else {
                        "Enable Restore Sessions on Launch"
                    }
                );
                cx.notify();
                own_handle(w)
            })
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(300))
            .await;
        cx.background_executor()
            .spawn(async move { capture(hwnd, shot) })
            .await;
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx))
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(180))
            .await;
        assert_eq!(
            FuguePreferences::load().restore_sessions_on_launch,
            !enabled
        );
        assert!(view
            .update_in(cx, |v, _, _| matches!(v.overlay, ActiveOverlay::None))
            .unwrap());
    }
}

async fn path_preferences(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("path-browser", 184.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    shot!("settings-path-browser");
    let top = view
        .update_in(cx, |v, _, _| f32::from(v.font_ui.sections.borrow()["path-browser"]))
        .unwrap();
    target.click(692., top + 44.);
    shot!("settings-path-browser-off");
    assert!(!FuguePreferences::load().show_recent_paths);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(200);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("path-browser", 212.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-path-browser-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.show_recent_paths = true;
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(300);
}

#[path = "visual_session_launch.rs"]
mod session_launch_live;

#[path = "visual_remote_float.rs"]
mod remote_float;

async fn path_states(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! open {
        () => {{
            cx.update(|w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-i").unwrap(), cx)
            })
            .unwrap();
            wait!(450);
            let handle = view
                .update_in(cx, |v, _, _| {
                    assert!(!v.accepts_pane_header());
                    v.path_panel.expect("Insert Path should open")
                })
                .unwrap();
            let target = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
            (handle, target)
        }};
    }
    macro_rules! keys {
        ($handle:expr,$keys:expr) => {{
            for stroke in $keys.split_whitespace() {
                gpui::AnyWindowHandle::from($handle)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse(stroke).unwrap(), cx)
                    })
                    .unwrap();
            }
            wait!(160);
        }};
    }
    macro_rules! shot {
        ($target:expr,$name:expr) => {{
            wait!(200);
            let hwnd = $target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    let base = FuguePreferences::config_path().with_file_name("Fugue Paths");
    std::fs::create_dir_all(base.join("Alpha folder")).unwrap();
    let file = base.join("Alpha folder").join("report 2.txt");
    for name in [
        "Alpha folder/report 2.txt",
        "Alpha folder/report 10.txt",
        ".hidden",
        "Archive.txt",
        "Build.log",
        "notes.md",
        "工作.txt",
    ] {
        std::fs::write(base.join(name), "fixture").unwrap();
    }
    for i in 0..15 {
        std::fs::create_dir_all(base.join(format!("Project {i}"))).unwrap();
    }
    // Exercise the full catalogue limit without changing the first rows.
    let wide = "Suggestion-完整字符-".repeat(6);
    std::fs::write(base.join(format!("{wide}.txt")), "fixture").unwrap();
    for i in 0..500 {
        std::fs::write(base.join(format!("sample-{i:03}.log")), "fixture").unwrap();
    }
    let (tab, pane, main) = view
        .update_in(cx, |v, w, cx| {
            v.active_session_mut()
                .unwrap()
                .new_tab_at(Some(base.to_string_lossy().into_owned()))
                .unwrap();
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            (
                v.active_session().unwrap().selected_tab,
                v.focused_pane().unwrap(),
                LightTarget::new(w),
            )
        })
        .unwrap();
    wait!(800);
    pane.write_input(b"cls; function prompt { 'demo> ' }\r");
    wait!(380);
    pane.write_input(b"Split-Path -Leaf ");
    wait!(280);
    let (h, t) = open!();
    shot!(t, "path-browser");
    h.update(cx, |v, w, _| {
        eprintln!(
            "Path panel bounds {:?}, scale {}, active {}",
            w.bounds(),
            w.scale_factor(),
            w.is_window_active()
        );
        assert!(w.is_window_active() && !v.loading);
        assert_eq!(v.rows[0].name, "Alpha folder");
        assert!(!v.rows.iter().any(|r| r.name == ".hidden"));
    })
    .unwrap();
    keys!(h, "a l");
    shot!(t, "path-browser-complete");
    assert_eq!(h.update(cx, |v, _, _| v.suffix()).unwrap(), "pha folder\\");
    keys!(h, "left");
    assert!(h.update(cx, |v, _, _| v.suffix().is_empty()).unwrap());
    shot!(t, "path-browser-middle");
    keys!(h, "right shift-left");
    assert!(h.update(cx, |v, _, _| v.suffix().is_empty()).unwrap());
    shot!(t, "path-browser-selection");
    keys!(h, "right");
    assert_eq!(h.update(cx, |v, _, _| v.suffix()).unwrap(), "pha folder\\");
    keys!(h, "right");
    shot!(t, "path-browser-folder");
    h.update(cx, |v, _, _| {
        assert_eq!(v.rows[0].name, "Alpha folder");
        assert_eq!(v.rows[1].name, "report 2.txt");
        assert_eq!(v.rows[2].name, "report 10.txt");
    })
    .unwrap();
    keys!(h, "down tab");
    shot!(t, "path-browser-file");
    keys!(h, "enter");
    wait!(400);
    assert_eq!(path_catalog::recent(), vec![file.clone()]);
    assert!(
        cx.update(|w, _| w.is_window_active()).unwrap(),
        "Insertion must restore terminal focus"
    );
    let check_dismissed = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            assert!(v.path_panel.is_none(), "closed path panel still owns input");
            assert!(v.accepts_pane_header());
        }).unwrap();
    };
    check_dismissed(cx);
    shot!(main, "path-inserted");
    assert_eq!(pane.search("report 2.txt").total(), 1);
    pane.write_input(b"\r");
    for _ in 0..30 {
        wait!(100);
        if pane.search("report 2.txt").total() >= 2 {
            break;
        }
    }
    assert!(
        pane.search("report 2.txt").total() >= 2,
        "Shell must interpret one literal path"
    );
    let (h, t) = open!();
    shot!(t, "path-browser-recent");
    assert!(h.update(cx, |v, _, _| v.rows[0].recent).unwrap());
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleRecentPaths, w, cx)
    })
    .unwrap();
    wait!(250);
    assert_eq!(path_catalog::recent(), vec![file.clone()]);
    assert!(h.update(cx, |v, _, _| !v.rows[0].recent).unwrap());
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleRecentPaths, w, cx)
    })
    .unwrap();
    wait!(250);
    keys!(h, "ctrl-backspace");
    assert!(path_catalog::recent().is_empty() && file.is_file());
    shot!(t, "path-browser-removed");
    keys!(h, ". h");
    shot!(t, "path-browser-hidden");
    keys!(h, "ctrl-a z z z");
    shot!(t, "path-browser-empty");
    assert!(h
        .update(cx, |v, _, _| v.rows.is_empty() && !v.loading)
        .unwrap());
    keys!(h, "ctrl-a");
    h.update(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "工作", Some(2..2), w, cx)
    })
    .unwrap();
    shot!(t, "path-browser-ime");
    h.update(cx, ime_roundtrip::check_field).unwrap();
    ime_roundtrip::end(t);
    shot!(t, "path-browser-ime-ended");
    h.update(cx, |v,w,cx| {
        assert!(v.marked_text_range(w,cx).is_none());
        v.replace_text_in_range(None,"",w,cx);
        assert_eq!(v.selected_text_range(false,w,cx).unwrap().range,0..3);
        assert_eq!(v.text_for_range(0..3,&mut None,w,cx).as_deref(),Some("zzz"));
        v.replace_and_mark_text_in_range(None,"工作",Some(2..2),w,cx);
    }).unwrap();
    println!("Path IME native cancellation preserved selection and ignored duplicate empty result");
    h.update(cx, |v, w, cx| v.replace_text_in_range(None, "工", w, cx))
        .unwrap();
    shot!(t, "path-browser-chinese");
    assert_eq!(h.update(cx, |v, _, _| v.suffix()).unwrap(), "作.txt");
    keys!(h, "ctrl-a s u g");
    assert!(h.update(cx, |v, _, _| v.suffix().contains("完整字符")).unwrap());
    shot!(t, "path-browser-long-hint");
    keys!(h, "ctrl-a s a m");
    h.update(cx, |v, _, _| {
        assert_eq!(v.rows.len(), 500);
        assert_eq!(v.visible_rows, 0..11);
    }).unwrap();
    strip_scroll::wheel(t, 90., 93., -120);
    wait!(170);
    h.update(cx, |v, _, _| {
        assert!(v.visible_rows.start > 0 && v.visible_rows.len() <= 12, "{:?}", v.visible_rows);
        assert_eq!(v.selected, 0);
    }).unwrap();
    shot!(t, "path-browser-wheel");
    t.send(WM_MOUSEMOVE, 348., 55., false);
    t.send(WM_LBUTTONDOWN, 348., 55., true);
    wait!(100);
    t.send(WM_MOUSEMOVE, 348., 175., true);
    wait!(120);
    h.update(cx, |v, _, _| {
        assert!((235..255).contains(&v.visible_rows.start), "{:?}", v.visible_rows);
        assert_eq!(v.selected, 0);
    }).unwrap();
    shot!(t, "path-browser-drag");
    t.send(WM_LBUTTONUP, 348., 300., false);
    wait!(120);
    h.update(cx, |v, _, _| {
        assert_eq!(v.visible_rows, 489..500);
        assert_eq!(v.rows[499].name, "sample-499.log");
    }).unwrap();
    shot!(t, "path-browser-bottom");
    wait!(930);
    shot!(t, "path-browser-faded");
    keys!(h, "down");
    h.update(cx, |v, _, _| {
        assert_eq!(v.selected, 1);
        assert_eq!(v.visible_rows, 1..12);
    }).unwrap();
    // The mouse was pressed over sample-002.log. Its old row now shows
    // a different file. Releasing it must not insert either file.
    t.send(WM_LBUTTONDOWN, 84., 78., true);
    wait!(100);
    assert_eq!(h.update(cx, |v, _, _| v.selected).unwrap(), 2);
    keys!(h, "ctrl-a a");
    t.send(WM_LBUTTONUP, 84., 78., false);
    wait!(180);
    h.update(cx, |v, _, _| assert_eq!(v.rows[1].name, "Archive.txt")).unwrap();
    assert!(path_catalog::recent().is_empty());
    shot!(t, "path-browser-replaced");
    eprintln!("Path browser rendered 11-12 of 500 results, scrolled by wheel and grip, rejected stale row release and hid inline completion during edits");
    keys!(h, "ctrl-a backspace");
    keys!(
        h,
        "up down down down down down down down down down down down down"
    );
    shot!(t, "path-browser-scroll");
    assert_eq!(h.update(cx, |v, _, _| v.selected).unwrap(), 12);
    keys!(h, "escape");
    wait!(300);
    check_dismissed(cx);
    assert!(path_catalog::recent().is_empty());
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    wait!(150);
    let (h, t) = open!();
    shot!(t, "path-browser-zh");
    t.click(85., 78.);
    wait!(540);
    assert_eq!(path_catalog::recent(), vec![base.join("Archive.txt")]);
    assert!(h.update(cx, |_, _, _| ()).is_err());
    check_dismissed(cx);
    let (h, _) = open!();
    keys!(h, "ctrl-alt-i");
    wait!(310);
    assert!(h.update(cx, |_, _, _| ()).is_err());
    check_dismissed(cx);
    // A change from another window invalidates the anchored popup even
    // when its pane is still active. It must not insert a stale selection.
    let (h, _) = open!();
    let original = view.update_in(cx, |v, _, cx| {
        let original = v.prefs.tab_style;
        v.change_tab_style(if original == TabStyle::Left { TabStyle::Right } else { TabStyle::Left });
        cx.notify();
        original
    }).unwrap();
    wait!(300);
    assert!(h.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, w, cx| {
        assert!(v.path_panel.is_none());
        v.change_tab_style(original);
        w.activate_window();
        cx.notify();
    }).unwrap();
    wait!(300);
    // The popup owns HWND focus. Switch straight to the workspace palette
    // and back without inserting anything into the running terminal.
    let (h, _) = open!();
    keys!(h, "ctrl-shift-g");
    wait!(350);
    assert!(h.update(cx, |_, _, _| ()).is_err());
    let seed = view.update_in(cx, |v, w, cx| {
        let available = |v: &FugueWorkspace| {
            let file = v.menu_items(AppMenuCategory::File, w).into_iter()
                .find(|item| item.command == Some(AppCommand::GoToDirectory)).unwrap();
            let palette = v.palette_rows("go to directory", w, cx).iter()
                .any(|r| r.target == palette_results::Target::Command(AppCommand::GoToDirectory));
            (file.enabled, palette)
        };
        assert_eq!(available(v), (true, true));
        let local = v.active_session_mut().unwrap().remote_host_id.replace(Uuid::new_v4());
        let remote = available(v);
        v.active_session_mut().unwrap().remote_host_id = local;
        assert_eq!(remote, (false, false));
        assert!(v.path_panel.is_none() && w.is_window_active() && v.directory_open());
        let ActiveOverlay::Choices(c) = &v.overlay else { unreachable!() };
        let content = v.choice_content(c);
        assert_eq!(content.rows.len(), 17);
        assert_eq!(content.rows[1].title, "Alpha folder");
        assert_eq!(content.rows.last().unwrap().title, "Project 14");
        assert_eq!(content.selected, 0);
        assert_eq!(v.focused_pane().unwrap().id, pane.id);
        c.query.clone()
    }).unwrap();
    shot!(main, "directory-from-popup");
    fn main_keys(cx: &mut gpui::AsyncWindowContext, strokes: &str) {
        for key in strokes.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
        }
    }
    let (h, _) = open!();
    keys!(h, "escape");
    wait!(300);
    check_dismissed(cx);
    main_keys(cx, "ctrl-shift-p p a n e down");
    wait!(250);
    let original = view.update_in(cx, |v, _, _| {
        let ActiveOverlay::CommandPalette {query, selected} = &v.overlay else { panic!("No root palette") };
        assert_eq!(query, "pane");
        assert!(*selected > 0);
        (query.clone(), *selected)
    }).unwrap();
    main_keys(cx, "ctrl-shift-g up tab");
    wait!(480);
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::Choices(c) = &v.overlay else { panic!("No directory palette") };
        assert!(std::path::Path::new(&c.query).ends_with("Project 14"), "{}", c.query);
    }).unwrap();
    main_keys(cx, "ctrl-shift-g");
    wait!(300);
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::Choices(c) = &v.overlay else { unreachable!() };
        assert_eq!(c.query, seed);
        assert_eq!(c.selected, 0);
    }).unwrap();
    main_keys(cx, "escape escape");
    wait!(280);
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::CommandPalette {query, selected} = &v.overlay else { panic!("Lost root palette") };
        assert_eq!((query.clone(), *selected), original);
        assert_eq!(v.focused_pane().unwrap().id, pane.id);
    }).unwrap();
    main_keys(cx, "escape escape");
    wait!(280);
    eprintln!("Directory popup handoff, wrap completion, reset and return to the original palette selection passed");
    let (h, _) = open!();
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().close_tab(tab);
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(420);
    assert!(
        h.update(cx, |_, _, _| ()).is_err(),
        "closing the owner must dismiss the panel"
    );
    path_catalog::update_recent(&base.join("Archive.txt"), false);
    cx.update(|w, _| w.activate_window()).unwrap();
    wait!(250);
    if std::env::var_os("FUGUE_TEST_SERVER").is_some() {
        let mut server = host_roundtrip::Sandbox::new();
        let _local = server.start();
        let record = server.sidebar_record();
        let (remote, _events) = FugueClient::connect_remote(&record).unwrap();
        assert!(remote.supports_host_folders());
        let base = server.dir.path().join("Remote workspace");
        let dest = base.join("Project 2");
        for sub in ["Project 10", "Project 2", ".hidden"] {
            std::fs::create_dir_all(base.join(sub)).unwrap();
        }
        let file = base.join("report 'beta'.txt");
        std::fs::write(&file, "fixture").unwrap();
        let snap: SessionSnapshot = serde_json::from_value(remote.call_rpc(
            "session.create",serde_json::json!({"cwd":base,"require_cwd":true,
               "label":"Remote folders","command":["powershell.exe","-NoLogo","-NoProfile"]})).unwrap()).unwrap();
        let session = SessionModel::from_server_snapshot(&snap,remote.clone()).unwrap();
        let remote_id = session.id;
        let pane = session.focused_pane().unwrap();
        let old = view.update_in(cx, |v,w,cx| {
            let old = v.active_session;
            v.sessions.push(session);
            v.active_session = remote_id;
            v.focus_handle.focus(w);
            w.activate_window();
            cx.notify();
            old
        }).unwrap();
        wait!(850);
        pane.write_input(b"cls; function prompt { 'remote> ' }\r");
        wait!(300);
        pane.write_input(b"Split-Path -Leaf ");
        wait!(260);
        let (h,t) = open!();
        shot!(t,"remote-paths-list");
        h.update(cx, |v,_,_| {
            assert_eq!(v.rows.iter().map(|r| r.name.as_str()).collect::<Vec<_>>(),
                ["Project 2","Project 10","report 'beta'.txt"]);
            assert!(!v.rows.iter().any(|r|r.recent));
        }).unwrap();
        h.update(cx, |v,w,cx| v.replace_text_in_range(None, "~", w, cx)).unwrap();
        wait!(250);
        h.update(cx, |v,_,_| {
            assert_eq!(v.rows.len(), 1);
            assert_eq!(v.rows[0].input, "~\\");
            assert_eq!(v.suffix(), "\\");
        }).unwrap();
        keys!(h,"ctrl-a r e");
        h.update(cx, |v,_,_| assert_eq!(v.suffix(),"port 'beta'.txt")).unwrap();
        keys!(h,"enter");
        wait!(400);
        check_dismissed(cx);
        assert!(path_catalog::recent().is_empty());
        pane.write_input(b"\r");
        for _ in 0..50 {
            if pane.search("report 'beta'.txt").total() > 0 {break;}
            wait!(80);
        }
        assert!(pane.search("report 'beta'.txt").total() > 0, "remote quoted path did not resolve");
        let (h,t) = open!();
        shot!(t,"remote-paths-recent");
        h.update(cx,|v,_,_| {
            assert_eq!(v.rows.len(),3);
            assert!(v.rows[0].recent && v.rows[0].path == file);
        }).unwrap();
        keys!(h,"ctrl-backspace");
        h.update(cx,|v,_,_| assert!(!v.rows.iter().any(|r|r.recent))).unwrap();
        assert!(file.is_file());
        keys!(h,"ctrl-shift-g");
        wait!(400);
        shot!(main,"remote-directory");
        view.update_in(cx, |v,_,_| {
            let ActiveOverlay::Choices(c) = &v.overlay else {panic!("remote directory unavailable")};
            assert_eq!(v.choice_content(c).rows.iter().map(|r|r.title.as_str()).collect::<Vec<_>>(),
               ["Remote workspace","Project 2","Project 10"]);
        }).unwrap();
        main_keys(cx,"down tab");
        wait!(350);
        main_keys(cx,"enter");
        for _ in 0..70 {
            if view.update_in(cx,|v,_,_|v.active_session().unwrap().tabs.len()==2).unwrap() {break;}
            wait!(100);
        }
        let opened = view.update_in(cx,|v,_,_| {
            assert!(matches!(v.overlay, ActiveOverlay::None));
            assert_eq!(v.active_session().unwrap().tabs.len(),2);
            v.focused_pane().unwrap()
        }).unwrap();
        assert_eq!(std::path::Path::new(&*opened.cwd.lock().unwrap()),dest);
        assert!(remote.new_window(&snap.session_id,base.join("gone").to_str(),100,30).is_err());
        let server_state = remote.fetch_state().unwrap();
        assert_eq!(server_state.sessions.iter().find(|s|s.session_id==snap.session_id).unwrap().windows.len(),2);

        // Delay delivery of a real server-created tab. Continue using the
        // first PTY and verify its output before allowing the reply through.
        let (release, hold) = tokio::sync::oneshot::channel();
        view.update_in(cx, |v,_,cx| {
            v.prefs.motion = crate::config::Motion::Natural;
            v.prefs.tab_style = TabStyle::Above;
            v.tab_launches.hold = Some(hold);
            cx.notify();
        }).unwrap();
        wait!(400);
        main_keys(cx, "ctrl-t ctrl-tab");
        view.update_in(cx,|v,_,_| {
            assert!(v.tab_launches.hold.is_none());
            assert_eq!(v.focused_pane().unwrap().id, pane.id);
        }).unwrap();
        main_keys(cx, "9 9 8 8 - 5 4 3 2 enter");
        for _ in 0..60 {
            if pane.search("4556").total() > 0 { break; }
            wait!(80);
        }
        assert!(pane.search("4556").total() > 0, "terminal stopped processing input during tab creation");
        shot!(main, "remote-tab-waiting");
        assert_eq!(view.update_in(cx,|v,_,_|v.active_session().unwrap().tabs.len()).unwrap(), 2);
        release.send(()).unwrap();
        macro_rules! wait_tabs {
            ($count:expr) => {{
                let mut moving = false;
                for _ in 0..300 {
                    let (count, running) = view.update_in(cx,|v,_,_| {
                        (v.active_session().unwrap().tabs.len(), v.tab_strip.running())
                    }).unwrap();
                    moving |= running;
                    if count == $count && moving { break; }
                    wait!(20);
                    if count == $count && crate::config::reduce_motion() { break; }
                }
                assert!(moving || crate::config::reduce_motion(), "tab count changed without transition");
                wait!(650);
                view.update_in(cx,|v,_,_| {
                    assert_eq!(v.active_session().unwrap().tabs.len(), $count);
                    assert!(!v.tab_strip.running());
                }).unwrap();
            }};
        }
        wait_tabs!(3);
        view.update_in(cx,|v,_,_| {
            assert_eq!(v.focused_pane().unwrap().id, pane.id, "a late tab stole focus");
            let s = v.active_session().unwrap();
            let third = &s.panes[&s.tabs[2].focused_pane];
            assert_eq!(std::path::Path::new(&*third.cwd.lock().unwrap()), dest);
        }).unwrap();
        main_keys(cx, "ctrl-t ctrl-t");
        wait_tabs!(5);
        let state = remote.fetch_state().unwrap();
        let server_tabs = &state.sessions.iter().find(|s|s.session_id==snap.session_id).unwrap().windows;
        view.update_in(cx,|v,_,_| {
            let s = v.active_session().unwrap();
            assert_eq!(s.selected_tab, s.tabs[4].id);
            assert!(s.tabs.iter().map(|t|t.server_window_id.as_ref().unwrap())
                .eq(server_tabs.iter().map(|w|&w.window_id)));
            for tab in &s.tabs[3..] {
                assert_eq!(std::path::Path::new(&*s.panes[&tab.focused_pane].cwd.lock().unwrap()), base);
            }
        }).unwrap();
        shot!(main, "remote-tabs-created");
        main_keys(cx, "ctrl-alt-w");
        view.update_in(cx,|v,w,cx| {
            if v.close_prompt.is_some() {v.confirm_close(w,cx);}
        }).unwrap();
        wait_tabs!(4);
        view.update_in(cx,|v,_,_| {
            let s = v.active_session().unwrap();
            assert_eq!(s.selected_tab, s.tabs[3].id);
        }).unwrap();
        shot!(main, "remote-tab-closed");

        // A delayed split belongs to its original tab. Rapid splits on
        // another tab must then follow the newly created pane.
        main_keys(cx, "ctrl-tab ctrl-tab");
        wait!(280);
        let (release, hold) = tokio::sync::oneshot::channel();
        view.update_in(cx,|v,_,_| {
            assert_eq!(v.focused_pane().unwrap().id, opened.id);
            v.tab_launches.hold = Some(hold);
        }).unwrap();
        main_keys(cx, "ctrl-d ctrl-shift-tab");
        wait!(300);
        view.update_in(cx,|v,_,_| {
            assert!(v.tab_launches.hold.is_none());
            assert_eq!(v.focused_pane().unwrap().id, pane.id);
            assert_eq!(v.active_session().unwrap().tabs[1].pane_ids().len(),1);
        }).unwrap();
        release.send(()).unwrap();
        for _ in 0..80 {
            if view.update_in(cx,|v,_,_|v.active_session().unwrap().tabs[1].pane_ids().len()==2).unwrap() {break;}
            wait!(60);
        }
        view.update_in(cx,|v,_,_| {
            assert_eq!(v.focused_pane().unwrap().id, pane.id);
            let s = v.active_session().unwrap();
            let tab = &s.tabs[1];
            assert_eq!(tab.focused_pane, opened.id);
            assert_eq!(tab.pane_ids().len(), 2);
            for id in tab.pane_ids() {
                assert_eq!(std::path::Path::new(&*s.panes[&id].cwd.lock().unwrap()), dest);
            }
        }).unwrap();
        main_keys(cx, "ctrl-d ctrl-shift-d");
        for _ in 0..110 {
            if view.update_in(cx,|v,_,_|v.active_session().unwrap().tabs[0].pane_ids().len()==3).unwrap() {break;}
            wait!(60);
        }
        wait!(850);
        let state = remote.fetch_state().unwrap();
        let server_tabs = &state.sessions.iter().find(|s|s.session_id==snap.session_id).unwrap().windows;
        view.update_in(cx,|v,_,_| {
            let s = v.active_session().unwrap();
            assert_eq!(server_tabs.len(), 4);
            let tab = s.active_tab().unwrap();
            assert_eq!(s.tabs[0].id, tab.id);
            assert_eq!(tab.pane_ids().len(), 3);
            assert_eq!(tab.focused_pane, tab.pane_ids()[2]);
            assert_eq!(s.panes[&tab.focused_pane].block_id.as_ref(),Some(&server_tabs[0].focused_block_id));
            for (local,server) in s.tabs.iter().zip(server_tabs) {
                assert_eq!(local.layout.to_protocol(), server.layout);
            }
        }).unwrap();
        shot!(main, "remote-split");
        remote_float::verify(view, cx, main, &remote, &snap.session_id, &dest).await;
        eprintln!("Delayed split preserved the anchor, focus and directory. Repeated splits matched server layout, divider IDs and focused block.");
        eprintln!("Live PTY input during delayed tab delivery, cwd inheritance, selection, consecutive tab order and opening/closing transitions passed");
        main_keys(cx,"ctrl-shift-g");
        view.update_in(cx, |v,_,cx| {
            assert!(v.directory_open());
            v.active_session = old;
            cx.notify();
        }).unwrap();
        wait!(300);
        view.update_in(cx,|v,_,cx| {
            assert!(!v.directory_open());
            v.active_session = remote_id;
            cx.notify();
        }).unwrap();
        wait!(180);
        main_keys(cx,"ctrl-shift-g");
        wait!(220);
        remote.disconnect();
        view.update_in(cx,|v,_,cx| {
            assert!(!v.can_insert_path() && !v.can_open_directory());
            cx.notify();
        }).unwrap();
        wait!(250);
        view.update_in(cx,|v,_,cx| {
            assert!(!v.directory_open());
            v.active_session = old;
            let mut session=v.sessions.remove(v.sessions.iter().position(|s|s.id==remote_id).unwrap());
            session.detach_all();
            cx.notify();
        }).unwrap();
        _local.destroy_session(&snap.session_id);
        session_launch_live::verify(view, cx, main, &_local, &record, &base, &dest).await;
        server.stop();
        eprintln!("WebSocket folder browsing, home completion, quoting, isolated recents, remote tab cwd, missing directory rejection, host switch and disconnect passed");
    }

}

async fn agent_settings(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    let handle = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
    let target = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    macro_rules! wait {
        ($ms:expr) => { cx.background_executor().timer(Duration::from_millis($ms)).await };
    }
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = target.hwnd;
            cx.background_executor().spawn(async move { capture(hwnd, $name) }).await;
        }};
    }
    macro_rules! phase {
        ($name:literal) => { view.update_in(cx, |v, _, cx| v.fixture_agent_update($name, cx)).unwrap() };
    }
    phase!("reading");
    wait!(220);
    shot!("settings-agents-reading");
    target.click(692., 140.);
    wait!(140);
    phase!("ready");
    wait!(260);
    phase!("off");
    target.click(692., 223.);
    wait!(270);
    shot!("settings-agents-default");
    assert!(crate::config::FuguePreferences::load().reset_tab_on_clear);
    target.click(443., 272.);
    wait!(180);
    gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
        w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-a").unwrap(), cx);
    }).unwrap();
    handle.update(cx, |v, w, cx| {
        v.replace_text_in_range(None, "{{dir}} / {{agent}}", w, cx);
    }).unwrap();
    wait!(210);
    shot!("settings-agents-template");
    assert_eq!(crate::config::FuguePreferences::load().clear_tab_template, "{{dir}} / {{agent}}");
    target.click(685., 272.);
    wait!(240);
    assert_eq!(crate::config::FuguePreferences::load().clear_tab_template, crate::session_clear::DEFAULT);
    target.click(692., 223.);
    wait!(270);
    assert!(!crate::config::FuguePreferences::load().reset_tab_on_clear);
    phase!("update");
    wait!(230);
    shot!("settings-agents-outdated");
    target.click(301., 388.);
    wait!(175);
    phase!("busy");
    shot!("settings-agents-updating");
    wait!(650);
    shot!("settings-agents-error");
    phase!("error");
    target.click(301., 410.);
    wait!(160);
    phase!("busy");
    wait!(710);
    shot!("settings-agents-current");
    phase!("current");
    target.click(692., 140.);
    wait!(150);
    phase!("busy");
    wait!(720);
    phase!("off");
    // The fixture server still reports no hooks. Seed a stale local
    // report and return within the normal 60 second polling interval.
    phase!("update");
    view.update_in(cx, |v, _, cx| {
        v.open_settings_page(SettingsTab::Schedules);
        cx.notify();
    }).unwrap();
    wait!(270);
    phase!("schedule-refresh");
    wait!(220);
    phase!("schedule-refreshed");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, SettingsTab::Schedules);
        assert!(v.services.loaded.is_some());
        v.fixture_agent_update("update", cx);
        v.navigate_settings(false);
        assert_eq!(v.settings_page, SettingsTab::Integrations);
        cx.notify();
    }).unwrap();
    wait!(320);
    phase!("off");
    shot!("settings-agents-revisited");
    phase!("unsupported");
    wait!(230);
    shot!("settings-agents-unsupported");
    phase!("unsupported-zh");
    wait!(230);
    shot!("settings-agents-unsupported-zh");
    phase!("status-error");
    wait!(230);
    shot!("settings-agents-status-error");
    phase!("restored");
    wait!(230);
    shot!("settings-agents-restored");
    eprintln!("Agent settings: persisted template, reset, update failure, retry, uninstall and fresh report after Back passed");
}

async fn web_settings(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    let handle = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    let target = handle
        .update(cx, |_, w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(210);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! key {
        ($k:expr) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx);
                })
                .unwrap();
        }};
    }
    macro_rules! verify {
        ($name:expr) => {
            view.update_in(cx, |v, _, cx| {
                v.fixture_web($name);
                cx.notify();
            })
            .unwrap()
        };
    }
    macro_rules! click {
        ($x:expr,$y:expr) => {{
            target.click($x, $y);
            wait!(270);
            target.send(WM_MOUSEMOVE, 385., 177., false);
        }};
    }
    wait!(350);
    verify!("off");
    verify!("reject-next");
    click!(690., 336.);
    verify!("enabling");
    shot!("settings-web-enabling");
    target.click(690., 336.);
    wait!(600);
    verify!("rejected");
    shot!("settings-web-rejected");
    click!(690., 336.);
    verify!("enabling");
    wait!(820);
    shot!("settings-web-enabled");
    verify!("enabled");
    for dark in [true, false] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = dark;
            cx.notify();
        })
        .unwrap();
        wait!(280);
        if dark {
            shot!("settings-web-enabled-dark");
        }
    }
    click!(690., 397.);
    shot!("settings-web-revealed");
    verify!("revealed");
    click!(690., 397.);
    verify!("enabled");
    target.send(WM_MOUSEMOVE, 255., 397., false);
    target.send(WM_LBUTTONDOWN, 255., 397., true);
    wait!(95);
    target.send(WM_MOUSEMOVE, 342., 397., true);
    target.send(WM_LBUTTONUP, 342., 397., false);
    shot!("settings-web-drag");
    verify!("drag");
    key!("ctrl-a");
    shot!("settings-web-selected");
    verify!("selected");
    key!("escape");
    click!(369., 435.);
    shot!("settings-web-qr");
    verify!("qr");
    let offset = view.update_in(cx, |v, _, _| f32::from(v.services.scroll.offset().y)).unwrap();
    assert!(offset < 0.);
    click!(369., 435. + offset);
    view.update_in(cx, |v, _, _| assert_eq!(v.services.scroll.offset().y, px(0.))).unwrap();
    verify!("enabled");
    click!(690., 397.);
    click!(369., 435.);
    verify!("revealed");
    verify!("qr");
    cx.update(|w, _| w.activate_window()).unwrap();
    wait!(380);
    verify!("private");
    handle.update(cx, |_, w, _| w.activate_window()).unwrap();
    shot!("settings-web-private");
    verify!("private");
    click!(281., 435.);
    shot!("settings-web-copied");
    verify!("copied");
    wait!(1750);
    shot!("settings-web-expired");
    verify!("expired");
    click!(675., 435.);
    verify!("rotating");
    shot!("settings-web-rotating");
    wait!(660);
    verify!("late-refresh");
    shot!("settings-web-rotated");
    verify!("rotated");
    click!(690., 336.);
    verify!("disabling");
    shot!("settings-web-disabling");
    wait!(650);
    verify!("off");
    for (state, name) in [
        ("starting", "settings-web-starting"),
        ("local", "settings-web-local"),
        ("relay", "settings-web-relay"),
        ("retry", "settings-web-retry"),
        ("failed", "settings-web-failed"),
        ("disconnected", "settings-web-disconnected"),
        ("zh", "settings-web-zh"),
        ("dark", "settings-web-dark"),
    ] {
        verify!(state);
        wait!(140);
        shot!(name);
    }
    verify!("relay");
    wait!(370);
    target.send(WM_MOUSEMOVE, 272., 514., false);
    target.send(WM_LBUTTONDOWN, 272., 514., true);
    wait!(100);
    target.send(WM_MOUSEMOVE, 388., 530., true);
    target.send(WM_LBUTTONUP, 388., 530., false);
    shot!("settings-web-relay-selection");
    verify!("relay-selection");
    click!(641., 507.);
    wait!(350);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, SettingsTab::RemoteHosts);
        v.fixture_service_page("settings-integrations", cx);
        cx.notify();
    })
    .unwrap();
    wait!(320);
    eprintln!(
        "Web Shell selection, token masking, QR, copy timer, rotation and relay navigation passed"
    );
}

async fn advanced_font_controls(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (handle, primary) = view.update_in(cx, |v, _, _| {
        (v.settings_window.unwrap(), v.prefs.font_family.clone())
    }).unwrap();
    let target = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let wait = || Duration::from_millis(230);
    macro_rules! shot {
        ($name:literal) => {{
            let hwnd = target.hwnd;
            cx.background_executor().spawn(async move { capture(hwnd, $name) }).await;
        }};
    }
    macro_rules! click {
        ($x:expr, $y:expr) => {{
            target.click($x, $y);
            cx.background_executor().timer(wait()).await;
        }};
    }
    macro_rules! keys {
        ($seq:literal) => {{
            for key in $seq.split_whitespace() {
                gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
                }).unwrap();
            }
            cx.background_executor().timer(wait()).await;
        }};
    }
    let check = |expected: &[&str], spacing: f32| {
        let p = FuguePreferences::load();
        assert_eq!(p.font_family, primary);
        assert_eq!(p.font_size, 14.);
        assert_eq!(p.typography.fallbacks, expected);
        assert_eq!(p.typography.spacing, spacing);
        assert_eq!(p.typography.line_adjustment, 25.);
    };
    click!(669., 472.);
    check(&["Segoe UI"], 2.);
    click!(679., 428.);
    keys!("tab a r i a l enter");
    check(&["Segoe UI", "Arial"], 2.);
    click!(669., 472.);
    shot!("settings-terminal-reordered");
    check(&["Arial", "Segoe UI"], 2.);
    click!(640., 512.);
    check(&["Segoe UI", "Arial"], 2.);
    click!(698., 512.);
    check(&["Segoe UI"], 2.);
    click!(572., 174.);
    shot!("settings-terminal-spacing-reset");
    check(&["Segoe UI"], 0.);
    click!(572., 174.);
    check(&["Segoe UI"], 0.);
    let at = view.update_in(cx, |v, _, _| v.fixture_dropdown(font_ui::Menu::Synthesis)).unwrap();
    click!(at.x.into(), at.y.into());
    shot!("settings-terminal-synthesis");
    keys!("escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.typography.spacing = 2.;
        v.prefs.save();
        cx.notify();
    }).unwrap();
    eprintln!("Fallback ordering, disabled boundaries, removal and spacing reset passed");
}

async fn numeric_settings(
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
    let (handle, saved) = view
        .update_in(cx, |v, _, cx| {
            let saved = v.prefs.clone();
            v.prefs.font_size = 12.;
            v.prefs.typography = Default::default();
            v.prefs.terminal_colors = Default::default();
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            v.prefs.save();
            cx.notify();
            (v.settings_window.unwrap(), saved)
        })
        .unwrap();
    let target = handle
        .update(cx, |_, w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(210);
            let hwnd = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    macro_rules! key {
        ($k:expr) => {{
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx);
                })
                .unwrap();
        }};
    }
    macro_rules! value {
        () => {
            view.update_in(cx, |v, _, _| v.prefs.font_size).unwrap()
        };
    }
    macro_rules! draft {
        ($s:expr,$range:expr) => {{
            view.update_in(cx, |v, _, _| {
                let (l, s, _) = v.font_ui.number_line().expect("Expected numeric focus");
                assert_eq!(s, $s);
                assert_eq!(l.selected(s), $range);
                assert!(!v.search.focused);
            })
            .unwrap();
        }};
    }
    wait!(470);
    use crate::typography::Synthesis;
    for (mode, name) in [
        (Synthesis::Neither, "settings-type-neither"),
        (Synthesis::Bold, "settings-type-bold"),
        (Synthesis::Italic, "settings-type-italic"),
        (Synthesis::Available, "settings-type-available"),
        (Synthesis::Always, "settings-type-always"),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.typography.synthesis = mode;
            cx.notify();
        }).unwrap();
        shot!(name);
    }
    // The font chooser is a popover anchored to a button, not an immediate menu.
    target.send(WM_MOUSEMOVE, 666., 182., false);
    target.send(WM_LBUTTONDOWN, 666., 182., true);
    shot!("settings-font-held");
    target.send(WM_MOUSEMOVE, 570., 182., true);
    target.send(WM_LBUTTONUP, 570., 182., false);
    wait!(200);
    assert!(!view
        .update_in(cx, |v, _, _| v.font_ui.picker_open())
        .unwrap());
    target.click(666., 182.);
    wait!(260);
    macro_rules! font_search {
        ($s:expr, $r:expr) => {
            view.update_in(cx, |v, _, _| {
                let (line, value, _) = v
                    .font_ui
                    .picker_line()
                    .expect("Font search should have focus");
                assert_eq!(value, $s);
                assert_eq!(line.selected(value), $r);
                assert!(!v.search.focused);
            })
            .unwrap()
        };
    }
    font_search!("", 0..0);
    let scope = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.font_ui.monospaced_only()).unwrap()
    };
    assert_eq!(scope(cx), Some(true));
    target.send(WM_MOUSEMOVE, 549., 61., false);
    target.send(WM_LBUTTONDOWN, 549., 61., true);
    shot!("settings-font-scope-held");
    target.send(WM_MOUSEMOVE, 412., 61., true);
    target.send(WM_LBUTTONUP, 412., 61., false);
    wait!(170);
    assert_eq!(scope(cx), Some(true));
    target.click(549., 61.);
    wait!(52);
    let hwnd = target.hwnd;
    cx.background_executor().spawn(async move { capture(hwnd, "settings-font-sliding") }).await;
    shot!("settings-font-all");
    assert_eq!(scope(cx), Some(false));
    key!("tab");
    wait!(260);
    assert_eq!(scope(cx), Some(true));
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "Consolas", w, cx)
        })
        .unwrap();
    key!("home");
    key!("shift-right");
    key!("shift-right");
    key!("shift-right");
    font_search!("Consolas", 0..3);
    shot!("settings-font-selection");
    handle
        .update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "中文", Some(1..1), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        })
        .unwrap();
    shot!("settings-font-ime");
    for k in ["down", "enter"] {
        key!(k);
        font_search!("Consolas", 0..3);
        handle.update(cx, |v, w, cx| {
            assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        }).unwrap();
    }
    handle
        .update(cx, |v, w, cx| v.replace_text_in_range(None, "test", w, cx))
        .unwrap();
    font_search!("testsolas", 4..4);
    key!("ctrl-z");
    font_search!("Consolas", 0..3);
    wait!(180);
    target.click(596., 29.);
    wait!(230);
    font_search!("", 0..0);
    key!("ctrl-z");
    font_search!("Consolas", 0..8);
    key!("c");
    font_search!("c", 1..1);
    wait!(250);
    let families = crate::typography::search("c", true);
    assert!(families.len() >= 2);
    target.send(WM_MOUSEMOVE, 439., 121., false);
    shot!("settings-font-hover");
    key!("up");
    // Moving a few pixels within the same row is not a second hover entry.
    target.send(WM_MOUSEMOVE, 456., 121., false);
    shot!("settings-font-keyboard");
    wait!(120);
    key!("enter");
    wait!(230);
    view.update_in(cx, |v, _, cx| {
        assert!(!v.font_ui.picker_open());
        assert_eq!(v.prefs.font_family, families[0].name);
        v.prefs.font_family = saved.font_family.clone();
        v.prefs.typography = Default::default();
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(230);
    eprintln!("Font chooser release, selection, IME, undo, hover, keyboard and Enter passed");
    target.expect_hit(655., 220., false, cx).await;
    target.click(660., 220.);
    wait!(140);
    key!("end");
    key!("left");
    shot!("settings-number-caret");
    draft!("12", 1..1);
    key!("shift-right");
    shot!("settings-number-selection");
    draft!("12", 1..2);
    key!("5");
    shot!("settings-number-draft");
    draft!("15", 2..2);
    assert_eq!(FuguePreferences::load().font_size, 12.);
    key!("ctrl-z");
    draft!("12", 1..2);
    key!("ctrl-y");
    draft!("15", 2..2);
    key!("escape");
    wait!(190);
    assert_eq!(value!(), 12.);
    target.send(WM_MOUSEMOVE, 648., 220., false);
    target.send(WM_LBUTTONDOWN, 648., 220., true);
    wait!(90);
    target.send(WM_MOUSEMOVE, 673., 220., true);
    target.send(WM_LBUTTONUP, 673., 220., false);
    shot!("settings-number-drag");
    draft!("12", 0..2);
    handle
        .update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "14", Some(1..1), w, cx);
            assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        })
        .unwrap();
    shot!("settings-number-ime");
    key!("enter");
    draft!("12", 0..2);
    assert_eq!(FuguePreferences::load().font_size, 12.);
    handle
        .update(cx, |v, w, cx| v.replace_text_in_range(None, "14", w, cx))
        .unwrap();
    draft!("14", 2..2);
    key!("enter");
    shot!("settings-number-applied");
    assert_eq!(FuguePreferences::load().font_size, 14.);
    target.click(660., 226.);
    wait!(160);
    key!("ctrl-a");
    key!("x");
    shot!("settings-number-invalid");
    target.click(410., 225.);
    wait!(200);
    assert_eq!(value!(), 14.);
    assert!(!view
        .update_in(cx, |v, _, _| v.font_ui.editing_number())
        .unwrap());
    target.click(660., 226.);
    wait!(150);
    key!("ctrl-a");
    key!("1");
    key!("2");
    key!("tab");
    wait!(300);
    assert_eq!(value!(), 12.);
    target.send(WM_MOUSEMOVE, 683., 215., false);
    target.send(WM_LBUTTONDOWN, 683., 215., true);
    shot!("settings-number-pressed");
    wait!(770);
    let repeated = value!();
    assert!(repeated >= 15., "hold stopped at {repeated}");
    target.send(WM_MOUSEMOVE, 520., 255., true);
    wait!(180);
    let paused = value!();
    wait!(320);
    assert_eq!(value!(), paused);
    target.send(WM_MOUSEMOVE, 683., 215., true);
    wait!(310);
    target.send(WM_LBUTTONUP, 683., 215., false);
    wait!(240);
    let size = value!();
    assert!(size > paused);
    shot!("settings-number-repeat");
    assert_eq!(value!(), size);
    let stepper_y = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            178. + 3. * v.prefs.terminal_cell(v.settings_split.scale).height
        }).unwrap()
    };
    let y = stepper_y(cx);
    target.click(657., y);
    wait!(140);
    key!("ctrl-a");
    key!("9");
    key!("9");
    key!("enter");
    shot!("settings-number-maximum");
    assert_eq!(value!(), 64.);
    target.click(683., stepper_y(cx) - 5.);
    wait!(150);
    assert_eq!(value!(), 64.);
    target.click(657., stepper_y(cx));
    wait!(150);
    key!("ctrl-a");
    key!("1");
    key!("enter");
    shot!("settings-number-minimum");
    assert_eq!(value!(), 8.);
    target.click(683., 213.);
    wait!(150);
    assert_eq!(value!(), 8.);
    target.click(656., 208.);
    wait!(140);
    key!("ctrl-a");
    key!("1");
    key!("2");
    key!("enter");
    wait!(440);
    assert_eq!(value!(), 12.);
    target.click(691., 397.);
    wait!(360);
    shot!("settings-colors-contrast-off");
    assert!(!FuguePreferences::load().terminal_colors.contrast);
    target.click(691., 443.);
    wait!(400);
    target.click(691., 397.);
    target.send(WM_MOUSEMOVE, 490., 334., false);
    shot!("settings-colors-locked");
    let colors = FuguePreferences::load().terminal_colors;
    assert!(colors.force_palette && !colors.contrast);
    target.click(691., 443.);
    wait!(350);
    target.click(691., 489.);
    wait!(400);
    target.send(WM_MOUSEMOVE, 490., 334., false);
    shot!("settings-colors-p3");
    let colors = FuguePreferences::load().terminal_colors;
    assert!(colors.display_p3 && !colors.force_palette && !colors.contrast);
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("settings-colors-dark");
    target.send(WM_MOUSEMOVE, 683., 215., false);
    target.send(WM_LBUTTONDOWN, 683., 215., true);
    wait!(135);
    assert_eq!(value!(), 13.);
    cx.update(|w, _| w.activate_window()).unwrap();
    wait!(690);
    assert_eq!(value!(), 13., "held step continued after deactivation");
    target.send(WM_LBUTTONUP, 683., 215., false);
    handle.update(cx, |_, w, _| w.activate_window()).unwrap();
    wait!(280);
    view.update_in(cx, |v, _, cx| {
        v.prefs = saved;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(470);
    // A custom theme without a catalog entry makes missing and double P3
    // conversions distinguishable even on an sRGB display.
    let original = view.update_in(cx, |v, _, cx| {
        let saved = v.prefs.clone();
        let mut raw = FugueTheme::default_light().raw.clone();
        raw.id = "preview-color-fixture".into();
        raw.colors.insert("foreground".into(), 0x162344);
        raw.colors.insert("background".into(), 0xf2c691);
        raw.colors.insert("selection".into(), 0xac6a86);
        v.prefs.light_theme_id = raw.id.clone();
        v.prefs.custom_themes.push(raw.into());
        v.prefs.dark_mode = false;
        v.prefs.follow_system = false;
        v.prefs.font_size = 12.;
        v.prefs.terminal_colors = Default::default();
        v.prefs.typography = Default::default();
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
        saved
    }).unwrap();
    wait!(260);
    for (label, wide) in [("srgb", false), ("p3", true), ("restored", false)] {
        for (section, y) in [("type", 0.), ("cursor", 100.), ("selection", 269.)] {
            view.update_in(cx, |v, _, cx| {
                v.prefs.terminal_colors.display_p3 = wide;
                if section == "type" {
                    v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
                } else {
                    v.place_terminal_section(section, y);
                }
                cx.notify();
            }).unwrap();
            wait!(240);
            let hwnd = target.hwnd;
            let name = format!("settings-paper-{label}-{section}");
            cx.background_executor().spawn(async move { capture(hwnd, &name) }).await;
        }
    }
    view.update_in(cx, |v, _, cx| {
        v.prefs = original;
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
    }).unwrap();
    wait!(230);
    eprintln!(
        "Numeric selection, undo, composition, step repeat, clamping and palette lock verified"
    );
}

async fn shell_preferences(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("titles", 320.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let handle = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    macro_rules! key {
        ($k:expr) => {
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($k).unwrap(), cx)
                })
                .unwrap()
        };
    }
    let shell_y = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            f32::from(v.font_ui.sections.borrow()["shell"]) + 44.
        })
        .unwrap()
    };
    shot!("settings-titles");
    let title_y=view.update_in(cx,|v,_,_|f32::from(v.font_ui.sections.borrow()["titles"])+44.).unwrap();
    target.click(692.,title_y);
    shot!("settings-titles-reported");
    assert!(!FuguePreferences::load().prefer_generated_titles);
    let y = shell_y(cx);
    target.click(649., y);
    wait!(160);
    key!("c");
    key!("m");
    key!("d");
    wait!(150);
    assert_eq!(FuguePreferences::load().startup_command, "cmd");
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, ".exe /d /k \"echo FUGUE-START-READY", w, cx)
        })
        .unwrap();
    shot!("settings-shell-error");
    assert!(crate::terminal::launch::configured(true).is_err());
    handle
        .update(cx, |v, w, cx| v.replace_text_in_range(None, "\"", w, cx))
        .unwrap();
    shot!("settings-shell");
    assert_eq!(
        crate::terminal::launch::configured(true).unwrap().unwrap(),
        ["cmd.exe", "/d", "/k", "echo FUGUE-START-READY"]
    );
    key!("ctrl-a");
    shot!("settings-shell-selection");
    handle
        .update(cx, |v, w, cx| {
            v.replace_and_mark_text_in_range(None, "测试", Some(2..2), w, cx)
        })
        .unwrap();
    shot!("settings-shell-ime");
    assert_eq!(
        FuguePreferences::load().startup_command,
        r#"cmd.exe /d /k "echo FUGUE-START-READY""#
    );
    handle
        .update(cx, |v, w, cx| {
            v.replace_text_in_range(None, "cmd.exe", w, cx)
        })
        .unwrap();
    wait!(130);
    key!("ctrl-z");
    wait!(180);
    assert_eq!(
        FuguePreferences::load().startup_command,
        r#"cmd.exe /d /k "echo FUGUE-START-READY""#
    );
    key!("enter");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    wait!(180);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("titles", 320.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-shell-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.startup_command.clear();
        v.prefs.prefer_generated_titles = true;
        v.font_ui = Default::default();
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(290);
}
async fn shell_states(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (tab, terminal) = view
        .update_in(cx, |v, _, cx| {
            v.prefs.startup_command = r#"cmd.exe /d /k "echo FUGUE-START-READY""#.into();
            v.prefs.save();
            let base = FuguePreferences::config_path().with_file_name("Shell fixture");
            std::fs::create_dir_all(&base).unwrap();
            v.active_session_mut()
                .unwrap()
                .new_tab_at(Some(base.to_string_lossy().into_owned()))
                .unwrap();
            let session = v.active_session().unwrap();
            cx.notify();
            (session.selected_tab, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(720);
    for _ in 0..50 {
        wait!(100);
        if terminal.search("FUGUE-START-READY").total() > 0 {
            break;
        }
    }
    assert!(
        terminal.search("FUGUE-START-READY").total() > 0,
        "Startup command did not run"
    );
    terminal.write_input(b"title Custom Shell Name\r");
    for _ in 0..30 {
        wait!(100);
        if terminal.reported_title().contains("Custom Shell Name") {
            break;
        }
    }
    assert!(
        terminal.reported_title().contains("Custom Shell Name"),
        "unexpected OSC title {:?}",
        terminal.reported_title()
    );
    shot!("title-generated");
    assert_eq!(terminal.display_title().to_lowercase(), "cmd");
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleGeneratedTitles, w, cx)
    })
    .unwrap();
    shot!("title-reported");
    assert!(terminal.display_title().contains("Custom Shell Name"));
    assert!(terminal.title_directory().is_empty());
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleGeneratedTitles, w, cx);
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .label = Some("Build logs".into());
        cx.notify();
    })
    .unwrap();
    shot!("title-renamed");
    terminal.write_input(b"mkdir nested && cd nested\r");
    for _ in 0..50 {
        wait!(100);
        if std::path::Path::new(&*terminal.cwd.lock().unwrap()).ends_with("nested") {
            break;
        }
    }
    assert!(
        std::path::Path::new(&*terminal.cwd.lock().unwrap()).ends_with("nested"),
        "cmd working directory: {:?}",
        terminal.cwd.lock().unwrap()
    );
    let split = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut()
                .unwrap()
                .split_focused(SplitAxis::Columns)
                .unwrap();
            cx.notify();
            v.focused_pane().unwrap()
        })
        .unwrap();
    for _ in 0..40 {
        wait!(100);
        if split.search("FUGUE-START-READY").total() > 0 {
            break;
        }
    }
    assert!(split.search("FUGUE-START-READY").total() > 0);
    assert!(std::path::Path::new(&*split.cwd.lock().unwrap()).ends_with("nested"));
    shot!("shell-new-split");
    view.update_in(cx, |v, w, _| {
        let right = *v.pane_metrics[&split.id].lock().unwrap();
        let mid = f32::from(w.bounds().size.width) / 2.;
        assert!((right.origin_x - mid).abs() < 30., "Long cwd moved divider to {}", right.origin_x);
    }).unwrap();
    cx.background_executor()
        .spawn(async move {
            diagnostics::with_test_server(|client| {
                let snap = client.create_session(Some("Launch probe"), None, 100, 30)?;
                let first = &snap.windows[0].blocks[0];
                let tab = client.new_window(&snap.session_id, None, 100, 30)?;
                let right = client.split_block(
                    &tab.block_id,
                    crate::model::Direction::Right.wire(),
                    Uuid::new_v4(),
                )?;
                for block in [first, &tab, &right] {
                    let mut ready = false;
                    for _ in 0..60 {
                        if client
                            .capture_vt(&block.block_id)?
                            .contains("FUGUE-START-READY")
                        {
                            ready = true;
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(100));
                    }
                    anyhow::ensure!(ready, "Startup command did not reach {}", block.block_id);
                }
                client.destroy_session(&snap.session_id);
                Ok(())
            })
        })
        .await
        .unwrap();
    eprintln!("Startup command verified via isolated session.create, window.new and block.split");
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().close_tab(tab);
        v.prefs.startup_command.clear();
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(200);
}

async fn keyboard_preferences(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("keyboard", 114.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    use crate::{palette_options::LinkPolicy, terminal::OptionKey};
    shot!("settings-keyboard");
    target.click(692., 158.);
    wait!(200);
    assert!(!FuguePreferences::load().show_key_sequence_hints);
    target.click(694., 194.);
    shot!("settings-keyboard-options");
    target.click(600., 278.);
    shot!("settings-keyboard-left");
    assert_eq!(FuguePreferences::load().option_key, OptionKey::LeftSendsAlt);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("resizing", 135.);
        cx.notify();
    })
    .unwrap();
    wait!(200);
    target.click(692., 184.);
    shot!("settings-resizing-off");
    assert!(!FuguePreferences::load().smooth_terminal_resizing);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("links", 438.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-links");
    target.click(694., 482.);
    shot!("settings-links-options");
    target.click(600., 538.);
    shot!("settings-links-never");
    assert_eq!(FuguePreferences::load().behavior.links, LinkPolicy::Never);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.place_terminal_section("keyboard", 114.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-keyboard-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.option_key = Default::default();
        v.prefs.show_key_sequence_hints = true;
        v.prefs.smooth_terminal_resizing = true;
        v.prefs.behavior.links = LinkPolicy::Ask;
        v.prefs.save();
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
    })
    .unwrap();
    wait!(220);
}
async fn pane_drag_states(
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
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (original, receiver, source, left, right) = view
        .update_in(cx, |v, w, cx| {
            let s = v.active_session_mut().unwrap();
            let original = s.selected_tab;
            s.new_tab().unwrap();
            let receiver = s.selected_tab;
            s.active_tab_mut().unwrap().label = Some("Receiver".into());
            s.new_tab().unwrap();
            let source = s.selected_tab;
            s.active_tab_mut().unwrap().label = Some("Workspace".into());
            let left = s.focused_pane().unwrap();
            *left.label.lock().unwrap() = Some("Editor".into());
            s.split_focused(SplitAxis::Columns).unwrap();
            let right = s.focused_pane().unwrap();
            *right.label.lock().unwrap() = Some("Build".into());
            w.activate_window();
            cx.notify();
            (original, receiver, source, left, right)
        })
        .unwrap();
    wait!(950);
    left.write_input(b"cls; 'editor-ready'\r");
    right.write_input(b"cls; 'build-ready'\r");
    target.send(WM_MOUSEMOVE, 360., 240., false);
    wait!(500);
    let panes = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            v.active_session()
                .unwrap()
                .active_tab()
                .unwrap()
                .layout
                .pane_ids()
        })
        .unwrap()
    };
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    shot!("pane-header-idle");
    // Only the 22 point capsule is a pane handle. Above/below it and
    // above/below a split action are native window caption, not dead space.
    for (x,y) in [(54.,50.),(54.,79.),(524.,50.),(524.,79.),(506.,64.)] {
        target.expect_hit(x,y,true,cx).await;
    }
    target.expect_hit(524.,64.,false,cx).await;
    cursor_roundtrip::move_caption(target,54.,50.,cx).await;
    target.expect_hit(54.,50.,true,cx).await;
    shot!("pane-header-band");
    target.expect_hit(54., 64., false, cx).await;
    shot!("pane-header-handle");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.pane_drag.header, Some(left.id));
        assert_eq!(v.pane_drag.handle, Some(left.id));
        assert_eq!(v.focused_pane().unwrap().id, right.id);
    })
    .unwrap();
    // A modeless activity panel blocks even the uncovered part of the
    // header. Leave the pointer over the same title for the entire cycle.
    view.update_in(cx, |v, w, cx| {
        v.toggle_activity_panel(w);
        cx.notify();
    }).unwrap();
    wait!(360);
    view.update_in(cx, |v, w, cx| {
        assert!(v.panel_open() && !v.accepts_pane_header());
        assert!(v.pane_drag.header.is_none() && v.pane_drag.handle.is_none());
        assert!(v.pane_drag.button.is_none() && v.pane_drag.action.is_none());
        assert_eq!(v.focused_pane().unwrap().id, right.id);
        v.toggle_activity_panel(w);
        cx.notify();
    }).unwrap();
    wait!(420);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.pane_drag.handle, Some(left.id));
        assert_eq!(v.focused_pane().unwrap().id, right.id);
    }).unwrap();
    target.expect_hit(245., 64., true, cx).await;
    shot!("pane-header-reveal");
    target.send(WM_MOUSEMOVE, 524., 64., false);
    shot!("pane-header-action");
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.pane_drag.button,
            Some((left.id, AppCommand::SplitColumns))
        );
    })
    .unwrap();
    // There is no final in-client MouseMove on a fast exit. Return
    // directly to a button hidden when its background header disappeared.
    wait!(730);
    shot!("pane-header-tip");
    view.update_in(cx, |v, _, _| assert_eq!(v.tips.visible(), Some(AppCommand::SplitColumns))).unwrap();
    tile_roundtrip::leave_window(target);
    shot!("pane-header-left-window");
    view.update_in(cx, |v, _, _| assert_eq!(v.tips.visible(), None)).unwrap();
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.pane_drag.header, None);
        assert_eq!(v.pane_drag.handle, None);
        assert_eq!(v.pane_drag.button, None);
    }).unwrap();
    target.send(WM_MOUSEMOVE, 524., 64., false);
    shot!("pane-header-return");
    let check_button = |cx: &mut gpui::AsyncWindowContext, cmd| {
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.pane_drag.header, Some(left.id));
            assert_eq!(v.pane_drag.button, Some((left.id, cmd)));
            assert_eq!(v.focused_pane().unwrap().id, right.id);
        }).unwrap()
    };
    check_button(cx, AppCommand::SplitColumns);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        target.send(WM_LBUTTONDOWN, 524., 64., true);
        wait!(90);
        view.update_in(cx, |v, _, _| assert!(v.pane_drag.action.is_some())).unwrap();
        assert_ne!(unsafe { PostMessageW(target.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.send(WM_LBUTTONUP, 524., 64., false);
        wait!(130);
        view.update_in(cx, |v, _, _| {
            assert!(v.pane_drag.action.is_none());
            assert_eq!(v.focused_pane().unwrap().id, right.id);
        }).unwrap();
        assert_eq!(panes(cx), [left.id, right.id]);
    }

    // Reflow the buttons without moving the pointer. The new occupant
    // should light up but must not inherit a press on the previous one.
    target.send(WM_MOUSEMOVE, 548., 64., false);
    wait!(160);
    check_button(cx, AppCommand::SplitRows);
    target.send(WM_LBUTTONDOWN, 548., 64., true);
    wait!(110);
    view.update_in(cx, |v, _, cx| {
        assert!(v.pane_drag.action.is_some());
        v.prefs.hidden_pane_buttons.push(crate::config::PaneButton::ClosePane);
        cx.notify();
    }).unwrap();
    shot!("pane-header-shift");
    view.update_in(cx, |v, _, _| assert_eq!(v.tips.visible(), None)).unwrap();
    check_button(cx, AppCommand::SplitColumns);
    target.send(WM_LBUTTONUP, 548., 64., false);
    wait!(150);
    view.update_in(cx, |v, _, cx| {
        assert!(v.pane_drag.action.is_none());
        v.prefs.hidden_pane_buttons.pop();
        cx.notify();
    }).unwrap();
    wait!(180);
    check_button(cx, AppCommand::SplitRows);

    shot!("pane-header-down-hover");
    // An intervening middle release must not split the background pane.
    target.send(WM_LBUTTONDOWN, 548., 64., true);
    wait!(120);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP};
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe { PostMessageW(target.hwnd as _, msg, flags, target.position(548., 64.)) }, 0);
        }
    }
    shot!("pane-header-middle");
    check_button(cx, AppCommand::SplitRows);
    view.update_in(cx, |v, _, _| assert!(v.pane_drag.action.is_some())).unwrap();
    target.send(WM_MOUSEMOVE, 245., 64., true);
    shot!("pane-header-out");
    target.send(WM_MOUSEMOVE, 54., 64., true);
    shot!("pane-header-over-title-held");
    view.update_in(cx, |v, _, _| {
        assert!(v.tips.button_held() && v.pane_drag.action.is_some());
        assert!(v.pane_drag.handle.is_none() && v.pane_drag.button.is_none());
        assert_eq!(v.pane_drag.header, Some(left.id));
        assert_eq!(v.focused_pane().unwrap().id, right.id);
    }).unwrap();
    target.send(WM_MOUSEMOVE, 548., 64., true);
    shot!("pane-header-reenter");
    check_button(cx, AppCommand::SplitRows);
    target.send(WM_MOUSEMOVE, 594., 64., true);
    target.send(WM_LBUTTONUP, 594., 64., false);
    wait!(180);
    check_button(cx, AppCommand::ZoomPane);
    target.send(WM_LBUTTONDOWN, 594., 64., true);
    target.send(WM_MOUSEMOVE, 340., 230., true);
    target.send(WM_LBUTTONUP, 340., 230., false);
    wait!(210);
    view.update_in(cx, |v, _, _| {
        assert!(v.pane_drag.action.is_none());
        assert_eq!(v.focused_pane().unwrap().id, right.id);
        assert!(v.active_session().unwrap().active_tab().unwrap().zoomed_pane.is_none());
    }).unwrap();
    assert_eq!(panes(cx), [left.id, right.id]);
    eprintln!("Background header exit, reentry, stationary reflow, mixed-button release and drag cancellation passed");
    // A system menu or another window may interrupt either a pending
    // title press or an actual drag. A queued release cannot focus or swap.
    for lifted in [false, true] {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        target.send(WM_MOUSEMOVE, 56., 64., false);
        target.send(WM_LBUTTONDOWN, 56., 64., true);
        if lifted {
            target.send(WM_MOUSEMOVE, 948., 340., true);
        }
        wait!(130);
        view.update_in(cx, |v, _, _| {
            assert!(v.pane_drag.pressed());
            assert_eq!(v.pane_drag.dragging(), lifted.then_some(left.id));
            assert!(v.pane_drag.handle.is_none());
        }).unwrap();
        assert_ne!(unsafe { PostMessageW(target.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.send(WM_LBUTTONUP, 948., 340., false);
        wait!(240);
        view.update_in(cx, |v, _, _| {
            assert!(!v.pane_drag.pressed());
            assert_eq!(v.focused_pane().unwrap().id, right.id);
        }).unwrap();
        assert_eq!(panes(cx), [left.id, right.id]);
    }
    // Interleave a state update and release in a single dispatch. Waiting
    // for the next frame would only test the usual render-time cleanup.
    for replace in [false, true] {
        target.send(WM_MOUSEMOVE, 56., 64., false);
        target.send(WM_LBUTTONDOWN, 56., 64., true);
        if replace {
            target.send(WM_MOUSEMOVE, 948., 340., true);
        }
        wait!(140);
        view.update_in(cx, |v, w, cx| {
            assert!(v.pane_drag.pressed() && v.header_layout_current());
            assert_eq!(v.pane_drag.dragging(), replace.then_some(left.id));
            let style = v.prefs.pane_style;
            if replace {
                v.active_session_mut().unwrap().panes.insert(left.id, left.mirror());
            } else {
                assert!(style == PaneStyle::Comfortable);
                v.prefs.pane_style = PaneStyle::Compact;
                assert!(!v.header_layout_current());
            }
            v.release_handle(gpui::point(px(948.), px(340.)), w, cx);
            assert!(!v.pane_drag.pressed() && !v.pane_drag.is_returning());
            assert_eq!(v.focused_pane().unwrap().id, right.id);
            v.prefs.pane_style = style;
            if replace {
                v.active_session_mut().unwrap().panes.insert(left.id, left.clone());
            }
        }).unwrap();
        target.send(WM_LBUTTONUP, 948., 340., false);
        wait!(170);
        assert_eq!(panes(cx), [left.id, right.id]);
    }
    eprintln!("Pane releases before repaint ignored stale header geometry and a replaced terminal");
    shot!("pane-drag-invalidated");
    // A background import can fail while a pane is actively being dragged.
    // The first alert frame must retire both the chip and its swap target.
    target.send(WM_MOUSEMOVE, 56., 64., false);
    target.send(WM_LBUTTONDOWN, 56., 64., true);
    target.send(WM_MOUSEMOVE, 948., 340., true);
    wait!(140);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.pane_drag.dragging(), Some(left.id));
        v.imports.save_error(false, v.prefs.language, "Fixture import error");
        assert!(!v.accepts_pane_header());
        cx.notify();
    }).unwrap();
    shot!("pane-drag-interrupted");
    view.update_in(cx, |v, _, _| {
        assert!(v.imports.alert(false));
        assert!(!v.pane_drag.pressed() && !v.pane_drag.is_returning());
        assert!(v.pane_drag.popup.hwnd().is_none());
    }).unwrap();
    // Dismiss first so the late release hits the unobstructed target.
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    wait!(270);
    target.send(WM_LBUTTONUP, 948., 340., false);
    wait!(120);
    view.update_in(cx, |v, _, _| {
        assert!(v.accepts_pane_header());
        assert_eq!(v.focused_pane().unwrap().id, right.id);
    }).unwrap();
    assert_eq!(panes(cx), [left.id, right.id]);

    target.send(WM_MOUSEMOVE, 56., 64., false);
    target.send(WM_LBUTTONDOWN, 56., 64., true);
    target.send(WM_MOUSEMOVE, 59., 64., true);
    wait!(100);
    assert!(view
        .update_in(cx, |v, _, _| v.pane_drag.pressed()
            && v.pane_drag.dragging().is_none())
        .unwrap());
    // Capture the program at lift. The running terminal can then rename
    // itself without resizing or replacing the chip under the pointer.
    let mut agent = BlockActivity::idle(0);
    agent.agent = Some(fugue_protocol::AgentId::Other("claude".into()));
    let previous = left.activity.lock().unwrap().replace(agent);
    assert_eq!(crate::program::for_pane(&left), crate::program::program("claude"));
    target.send(WM_MOUSEMOVE, 948., 340., true);
    // LightTarget posts the message. Keep the simulated agent alive until
    // Windows has actually delivered the first drag event.
    for _ in 0..30 {
        wait!(25);
        if view.update_in(cx, |v, _, _| v.pane_drag.dragging()).unwrap() == Some(left.id) {
            break;
        }
    }
    *left.activity.lock().unwrap() = previous;
    shot!("pane-drag-swap");
    *left.label.lock().unwrap() = Some("Renamed during drag".into());
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    shot!("pane-drag-snapshot");
    *left.label.lock().unwrap() = Some("Editor".into());
    assert_eq!(
        view.update_in(cx, |v, _, _| v.pane_drag.dragging())
            .unwrap(),
        Some(left.id)
    );
    for (x, y, shot) in [
        (710., 340., "pane-drag-left"),
        (1230., 340., "pane-drag-right"),
        (930., 125., "pane-drag-up"),
        (930., 691., "pane-drag-down"),
    ] {
        target.send(WM_MOUSEMOVE, x, y, true);
        shot!(shot);
        assert_eq!(panes(cx), [left.id, right.id]);
        if shot == "pane-drag-right" {
            // Cross the edge, then move entirely outside without losing
            // native capture. The hovering image has no drop target of its own.
            use windows_sys::Win32::{
                Foundation::RECT,
                UI::{Input::KeyboardAndMouse::GetCapture, WindowsAndMessaging::*},
            };
            let panel = |cx: &mut gpui::AsyncWindowContext| {
                view.update_in(cx, |v, _, _| v.pane_drag.popup.hwnd()).unwrap()
            };
            let hwnd = panel(cx).expect("partly external pane drag");
            for x in [1320., -40.] {
                target.send(WM_MOUSEMOVE, x, 340., true);
                wait!(260);
                assert_eq!(panel(cx), Some(hwnd));
                let ((px, py), scale) = tearoff::native::screen_point(
                    target.hwnd, x, 340., target.scale,
                ).unwrap();
                unsafe {
                    assert_eq!(GetCapture() as isize, target.hwnd);
                    assert_eq!(GetWindow(hwnd as _, GW_OWNER) as isize, target.hwnd);
                    assert_ne!(IsWindowVisible(hwnd as _), 0);
                    assert_ne!(GetForegroundWindow() as isize, hwnd);
                    assert_eq!(SendMessageW(hwnd as _, WM_NCHITTEST, 0, 0), HTTRANSPARENT as isize);
                    let mut r: RECT = std::mem::zeroed();
                    assert_ne!(GetWindowRect(hwnd as _, &mut r), 0);
                    assert!(r.left.abs_diff(px) <= 1);
                    assert!((r.top - py + scale.round() as i32).abs() <= 1);
                    assert!(((r.bottom - r.top) as f32 - 54. * scale).abs() <= 1.);
                }
            }
            cx.background_executor()
                .spawn(async move { capture(hwnd, "pane-drag-desktop") }).await;
            shot!("pane-drag-outside");
        } else {
            view.update_in(cx, |v, _, _| assert!(v.pane_drag.popup.hwnd().is_none())).unwrap();
        }
    }
    let animated = view.update_in(cx, |v, _, _| {
        let animated = v.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        v.pane_drag.return_elapsed = animated.then(|| Duration::from_millis(90));
        animated
    }).unwrap();
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx))
        .unwrap();
    if animated {
        shot!("pane-drag-return");
    }
    view.update_in(cx, |v, _, _| {
        v.pane_drag.return_elapsed = None;
        assert_eq!(
            v.pane_drag.is_returning(),
            v.prefs.motion != Motion::Off && !crate::config::reduce_motion()
        );
    })
    .unwrap();
    target.send(WM_LBUTTONUP, 930., 691., false);
    wait!(350);
    shot!("pane-drag-cancel");
    assert!(!view
        .update_in(cx, |v, _, _| v.pane_drag.is_returning())
        .unwrap());
    assert_eq!(panes(cx), [left.id, right.id]);
    assert_eq!(
        view.update_in(cx, |v, _, _| v.focused_pane().unwrap().id)
            .unwrap(),
        right.id
    );
    macro_rules! drag_from {
        ($x:expr,$y:expr,$dx:expr,$dy:expr) => {{
            target.send(WM_MOUSEMOVE, $x, $y, false);
            target.send(WM_LBUTTONDOWN, $x, $y, true);
            wait!(85);
            target.send(WM_MOUSEMOVE, $dx, $dy, true);
            wait!(130);
        }};
    }
    drag_from!(54., 64., 904., 380.);
    target.send(WM_LBUTTONUP, 904., 380., false);
    shot!("pane-drag-swapped");
    assert_eq!(panes(cx), [right.id, left.id]);
    drag_from!(684., 64., 315., 110.);
    target.send(WM_LBUTTONUP, 315., 110., false);
    shot!("pane-drag-stacked");
    assert_eq!(panes(cx), [left.id, right.id]);
    assert!(view
        .update_in(cx, |v, _, _| matches!(
            v.active_session().unwrap().active_tab().unwrap().layout,
            PaneLayout::Split {
                axis: SplitAxis::Rows,
                ..
            }
        ))
        .unwrap());
    let tab_point = |cx: &mut gpui::AsyncWindowContext, id: Uuid| {
        view.update_in(cx, |v, _, _| {
            let p = v.close_anchors.frame(id).unwrap().center();
            (f32::from(p.x), f32::from(p.y))
        })
        .unwrap()
    };
    // Select the last grapheme backwards. Neither the tab switch nor the
    // eventual drop may turn the next character into shell input.
    view.update_in(cx, |v, w, cx| {
        v.open_find(left.id, w);
        v.replace_text_in_range(None, "editor-测", w, cx);
        v.palette_query.move_key("editor-测", "left", false, true);
        cx.notify();
    }).unwrap();
    wait!(360);
    // Release outside without a final move. No tab or input focus changes,
    // and neither the return animation nor a pending popup survives.
    drag_from!(50., 64., 1310., 400.);
    target.send(WM_LBUTTONUP, -20., 400., false);
    wait!(350);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.active_session().unwrap().selected_tab, source);
        assert!(v.pane_drag.popup.hwnd().is_none() && !v.pane_drag.is_returning());
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query }
            if *pane == left.id && query == "editor-测" && v.palette_query.selected(query) == (7..10)));
    }).unwrap();
    let (x, y) = tab_point(cx, receiver);
    drag_from!(50., 64., x, y);
    assert_eq!(view.update_in(cx, |v, _, _| v.pane_drag.dragging()).unwrap(),
               Some(left.id), "pane drag lost over the top tab strip");
    assert_eq!(
        view.update_in(cx, |v, _, _| v.active_session().unwrap().selected_tab)
            .unwrap(),
        source
    );
    // No intervening move when the pointer leaves a window at speed.
    tile_roundtrip::leave_window(target);
    wait!(530);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.active_session().unwrap().selected_tab, source);
        assert_eq!(v.pane_drag.dragging(), Some(left.id));
    }).unwrap();
    shot!("pane-drag-leave");
    target.send(WM_MOUSEMOVE, x, y, true);
    wait!(160);
    assert_eq!(view.update_in(cx, |v, _, _| v.active_session().unwrap().selected_tab).unwrap(), source);
    wait!(420);
    shot!("pane-drag-spring");
    assert_eq!(
        view.update_in(cx, |v, _, _| v.active_session().unwrap().selected_tab)
            .unwrap(),
        receiver
    );
    target.send(WM_MOUSEMOVE, 85., 425., true);
    shot!("pane-drag-cross");
    target.send(WM_LBUTTONUP, 85., 425., false);
    shot!("pane-drag-received");
    assert_eq!(panes(cx)[0], left.id);
    view.update_in(cx, |v, w, cx| {
        let ActiveOverlay::Find { pane, query } = &v.overlay else {panic!("Find lost focus on drop")};
        assert_eq!(*pane, left.id);
        assert_eq!(query, "editor-测");
        assert_eq!(v.palette_query.selected(query), 7..10);
        assert!(v.palette_query.platform_selection(query).reversed);
        v.replace_text_in_range(None, "ready", w, cx);
        assert!(matches!(&v.overlay,ActiveOverlay::Find{query,..} if query=="editor-ready"));
    }).unwrap();
    shot!("pane-drag-find");
    view.update_in(cx, |v, _, cx| {
        v.close_find(left.id);
        cx.notify();
    }).unwrap();
    eprintln!("Pane drag preserved the program chip, restarted tab dwell after leave and restored the Find selection");
    view.update_in(cx, |v, _, _| {
        let s = v.active_session().unwrap();
        assert_eq!(s.active_tab().unwrap().focused_pane, left.id);
        assert_eq!(
            s.tabs.iter().find(|t| t.id == source).unwrap().pane_ids(),
            [right.id]
        );
        assert!(Arc::ptr_eq(&s.panes[&left.id], &left));
        assert!(left.search("editor-ready").total() > 0);
    })
    .unwrap();
    let (x, y) = tab_point(cx, receiver);
    drag_from!(48., 64., x, y);
    target.send(WM_LBUTTONUP, x, y, false);
    wait!(330);
    target.send(WM_MOUSEMOVE, 490., 280., false);
    shot!("pane-drag-new-tab");
    let new = view
        .update_in(cx, |v, _, _| v.active_session().unwrap().selected_tab)
        .unwrap();
    assert!(![original, receiver, source].contains(&new));
    assert_eq!(panes(cx), [left.id]);
    drag_from!(54., 64., 678., 342.);
    target.send(WM_LBUTTONUP, 678., 342., false);
    wait!(300);
    assert_eq!(panes(cx), [left.id]);
    let saved = view
        .update_in(cx, |v, _, cx| {
            let saved = v.prefs.clone();
            v.active_session_mut()
                .unwrap()
                .split_focused(SplitAxis::Columns)
                .unwrap();
            v.prefs.dark_mode = true;
            cx.notify();
            saved
        })
        .unwrap();
    wait!(520);
    target.send(WM_MOUSEMOVE, 50., 64., false);
    shot!("pane-header-dark");
    let other = panes(cx)[1];
    target.send(WM_MOUSEMOVE, 524., 64., false);
    wait!(180);
    target.click(524., 64.);
    shot!("pane-header-split");
    let ids = panes(cx);
    assert_eq!(ids.len(), 3);
    assert_eq!((ids[0], ids[2]), (left.id, other));
    let added = ids[1];
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.focused_pane().unwrap().id, added);
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.sidebar_visible = true;
        cx.notify();
    })
    .unwrap();
    wait!(630);
    let (sx, sy) = view
        .update_in(cx, |v, _, _| {
            let r = v.close_anchors.frame(left.id).unwrap();
            (f32::from(r.left()) + 41., f32::from(r.center().y))
        })
        .unwrap();
    let (tx, ty) = tab_point(cx, source);
    drag_from!(sx, sy, tx, ty);
    wait!(500);
    shot!("pane-drag-sidebar");
    assert_eq!(
        view.update_in(cx, |v, _, _| v.active_session().unwrap().selected_tab)
            .unwrap(),
        source
    );
    target.send(WM_LBUTTONUP, tx, ty, false);
    wait!(350);
    target.send(WM_MOUSEMOVE, 590., 310., false);
    shot!("pane-drag-sidebar-received");
    assert_eq!(panes(cx), [right.id, left.id]);
    let (sx, sy, tx, ty, count) = view.update_in(cx, |v, _, _| {
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &left));
        let header = v.close_anchors.frame(left.id).unwrap();
        let strip = v.session_headers.scroll.bounds();
        (f32::from(header.left()) + 41., f32::from(header.center().y),
         f32::from(strip.center().x), f32::from(strip.bottom()) - 12.,
         v.active_session().unwrap().tabs.len())
    }).unwrap();
    drag_from!(sx, sy, tx, ty);
    target.send(WM_LBUTTONUP, tx, ty, false);
    wait!(350);
    assert_eq!(panes(cx), [left.id]);
    view.update_in(cx, |v, _, cx| {
        assert!(Arc::ptr_eq(&v.focused_pane().unwrap(), &left));
        v.prefs = saved;
        let s = v.active_session_mut().unwrap();
        assert_eq!(s.tabs.len(), count + 1);
        let extracted = s.selected_tab;
        assert_eq!(s.tabs.last().unwrap().id, extracted);
        for tab in [extracted, new, receiver, source] {
            s.close_tab(tab);
        }
        s.selected_tab = original;
        v.pane_drag.reset();
        cx.notify();
    })
    .unwrap();
    wait!(350);
}

async fn resize_states(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (tab, terminal) = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().new_tab_at(None).unwrap();
            let session = v.active_session().unwrap();
            cx.notify();
            (session.selected_tab, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(720);

    terminal
        .write_input(b"cls; 1..12 | % {echo ('Line '+$_+'  '+('Fugue terminal resize  ' * 4))}\r");
    wait!(580);
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut()
            .unwrap()
            .split_focused(SplitAxis::Columns)
            .unwrap();
        v.prefs.smooth_terminal_resizing = false;
        cx.notify();
    })
    .unwrap();
    wait!(800);
    let divider = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            let right = v.focused_pane().unwrap().id;
            v.pane_metrics[&right].lock().unwrap().origin_x
                - v.prefs.behavior.horizontal
                - v.prefs.pane_style.gap_px() * 0.5
        })
        .unwrap()
    };
    let before = terminal.fixture_cols();
    let x = divider(cx);
    target.send(WM_MOUSEMOVE, x, 360., false);
    target.send(WM_LBUTTONDOWN, x, 360., true);
    wait!(120);
    target.send(WM_MOUSEMOVE, x - 145., 360., true);
    shot!("resize-held");
    assert!((divider(cx) - x).abs() > 115., "divider missed at {x}");
    assert_eq!(terminal.fixture_cols(), before);
    target.send(WM_LBUTTONUP, x - 145., 360., false);
    shot!("resize-committed");
    assert!(terminal.fixture_cols() < before);
    view.update_in(cx, |v, _, cx| {
        v.prefs.smooth_terminal_resizing = true;
        cx.notify();
    })
    .unwrap();
    wait!(330);
    let x = divider(cx);
    target.send(WM_MOUSEMOVE, x, 360., false);
    target.send(WM_LBUTTONDOWN, x, 360., true);
    wait!(100);
    target.send(WM_MOUSEMOVE, x + 240., 360., true);
    shot!("resize-live");
    assert!(terminal.fixture_cols() > before);
    target.send(WM_LBUTTONUP, x + 240., 360., false);
    wait!(150);
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().close_tab(tab);
        cx.notify();
    })
    .unwrap();
    wait!(250);
}

async fn sequence_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx
        .update(|w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (tab, terminal) = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().new_tab_at(None).unwrap();
            let session = v.active_session().unwrap();
            cx.notify();
            (session.selected_tab, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(720);

    let (bindings,size)=view.update_in(cx,|v,w,cx|{
        let previous=(v.prefs.shortcuts.clone(),v.prefs.font_size);
        v.prefs.shortcuts=serde_json::from_str(r#"{"largerFont":["ctrl-j i","ctrl-q i"],"smallerFont":["ctrl-j d"],"newTab":["ctrl-j t"],"toggleSidebar":["ctrl-j s"]}"#).unwrap();
        v.focus_handle.focus(w);
        cx.notify();
        previous
    }).unwrap();
    wait!(200);
    view.update_in(cx, |v, w, cx| {
        v.execute_command(
            AppCommand::Preference(crate::palette_options::Setting::OptionKey),
            w,
            cx,
        );
    })
    .unwrap();
    shot!("palette-option-key");
    keys(cx, "down down down down enter");
    wait!(240);
    assert_eq!(
        FuguePreferences::load().option_key,
        crate::terminal::OptionKey::RightSendsAlt
    );
    view.update_in(cx, |v, _, cx| {
        v.prefs.option_key = Default::default();
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
    wait!(240);
    keys(cx, "ctrl-j");
    wait!(50);
    view.update_in(cx, |v, _, _| {
        assert!(
            v.sequence.is_some(),
            "sequence did not begin, active={}",
            v.window_active
        )
    })
    .unwrap();
    wait!(300);
    shot!("key-sequence");
    target.click(640., 758.);
    shot!("key-sequence-expanded");
    view.update_in(cx, |v, _, _| assert!(v.sequence.as_ref().unwrap().expanded))
        .unwrap();
    keys(cx, "escape");
    view.update_in(cx, |v, _, _| assert!(v.sequence.is_none()))
        .unwrap();
    keys(cx, "ctrl-q");
    wait!(340);
    shot!("key-sequence-single");
    keys(cx, "i");
    wait!(200);
    view.update_in(cx, |v, _, cx| {
        assert!(v.sequence.is_none() && v.prefs.font_size > size);
        v.prefs.show_key_sequence_hints = false;
        cx.notify();
    })
    .unwrap();
    keys(cx, "ctrl-j");
    wait!(340);
    shot!("key-sequence-hidden");
    keys(cx, "d");
    wait!(225);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.prefs.font_size, size);
        v.prefs.show_key_sequence_hints = true;
        cx.notify();
    })
    .unwrap();
    keys(cx, "ctrl-j");
    wait!(3170);
    view.update_in(cx, |v, _, _| assert!(v.sequence.is_none()))
        .unwrap();
    keys(cx, "ctrl-j e c h o space z x c v enter");
    for _ in 0..30 {
        wait!(100);
        if terminal.search("zxcv").total() >= 2 {
            break;
        }
    }
    assert!(
        terminal.search("zxcv").total() >= 2,
        "plain text after an unmatched prefix must reach the PTY once"
    );
    view.update_in(cx, |v, _, cx| {
        v.prefs.shortcuts = bindings;
        v.prefs.save();
        v.active_session_mut().unwrap().close_tab(tab);
        cx.notify();
    })
    .unwrap();
    wait!(230);
}

async fn context_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (tab, terminal) = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().new_tab_at(None).unwrap();
            let session = v.active_session().unwrap();
            cx.notify();
            (session.selected_tab, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(720);

    use windows_sys::Win32::UI::WindowsAndMessaging::{
        WM_MBUTTONDOWN, WM_MBUTTONUP, WM_RBUTTONDOWN, WM_RBUTTONUP,
    };
    let right = |x, y| {
        target.send(WM_MOUSEMOVE, x, y, false);
        target.send(WM_RBUTTONDOWN, x, y, true);
        target.send(WM_RBUTTONUP, x, y, false);
    };
    let rows = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| {
            let ActiveOverlay::PaneMenu(menu) = &v.overlay else {
                panic!("missing terminal menu")
            };
            menu.terminal_rows()
                .into_iter()
                .map(|(s, b)| (s.to_owned(), b))
                .collect::<Vec<_>>()
        })
        .unwrap()
    };
    terminal.write_input(b"cls; echo 'alpha beta'; echo 'https://example.test/Fugue'; echo 'file:///C:/Fugue/notes.txt'; echo 'fuguefixture://project/check'\r");
    for _ in 0..50 {
        wait!(100);
        if terminal.search("example.test/Fugue").total() > 0 {
            break;
        }
    }
    wait!(260);
    let id = terminal.id;
    let m = view
        .update_in(cx, |v, _, _| *v.pane_metrics[&id].lock().unwrap())
        .unwrap();
    let y = |r: f32| m.origin_y + (r + 0.5) * m.line_h;
    // The modifier can change over a stationary URL without a WM_MOUSEMOVE.
    // This only changes the fixture window's modifier state.
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{VK_CONTROL, VK_LCONTROL, VK_SHIFT, VK_LSHIFT},
        WindowsAndMessaging::{WM_KEYDOWN, WM_KEYUP},
    };
    target.ensure_active(cx).await;
    let pointer = tile_roundtrip::FixturePointer::new(target);
    target.send(WM_MOUSEMOVE, 140., y(1.), false);
    wait!(110);
    target.with_modifier([VK_CONTROL, VK_LCONTROL], || unsafe {
        SendMessageW(target.hwnd as _, WM_KEYDOWN, VK_CONTROL as _, 1);
    });
    wait!(790);
    shot!("terminal-link-hover");
    view.update_in(cx, |v, w, _| {
        assert!(w.is_window_active() && w.is_window_hovered(), "lost terminal hover before Ctrl-link hint");
        assert_eq!(v.tips.visible_control(), Some(ChromeControl::TerminalLink(id)));
        assert_eq!(v.tips.visible_title().as_deref(), Some("https://example.test/Fugue"));
        assert!(v.terminal_focus.owns(&terminal));
    }).unwrap();
    target.with_modifier([VK_CONTROL, VK_LCONTROL, VK_SHIFT, VK_LSHIFT], || unsafe {
        SendMessageW(target.hwnd as _, WM_KEYDOWN, VK_SHIFT as _, 1);
    });
    shot!("terminal-link-shift");
    view.update_in(cx, |v, _, _| assert!(v.tips.visible_control().is_none())).unwrap();
    target.with_modifier([VK_CONTROL, VK_LCONTROL], || unsafe {
        SendMessageW(target.hwnd as _, WM_KEYUP, VK_SHIFT as _, 1);
    });
    unsafe { SendMessageW(target.hwnd as _, WM_KEYUP, VK_CONTROL as _, 1); }
    drop(pointer);
    // Exercise approval without ever launching an external handler. Keep
    // the terminal and pointer fixed so the two placements can be compared.
    let (position, policy) = view.update_in(cx, |v, _, cx| {
        let previous = (v.prefs.notifications.position, v.prefs.behavior.links);
        assert!(!v.prefs.link_approvals.contains_key("fuguefixture"));
        v.prefs.notifications.position = 1;
        assert!(v.verify_link_press(cx));
        previous
    }).unwrap();
    wait!(200);
    shot!("terminal-approval-top");
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications.position = 3;
        cx.notify();
    }).unwrap();
    shot!("terminal-approval-bottom");
    keys(cx, "escape");
    wait!(200);
    shot!("terminal-approval-dismissed");
    view.update_in(cx, |v, w, cx| {
        assert!(!v.cancel_link());
        assert!(!v.prefs.link_approvals.contains_key("fuguefixture"));
        assert!(v.focus_handle.is_focused(w) && v.terminal_focus.owns(&terminal));
        v.prefs.notifications.position = position;
        v.prefs.behavior.links = policy;
        cx.notify();
    }).unwrap();
    right(250., 260.);
    wait!(120);
    target.send(WM_MOUSEMOVE,260.,276.,false);
    shot!("terminal-menu-empty");
    let items = rows(cx);
    assert_eq!(
        items.iter().map(|r| r.0.as_str()).collect::<Vec<_>>(),
        [
            "Copy",
            "Paste",
            "Split Right",
            "Split Left",
            "Split Down",
            "Split Up",
            "Float Pane",
            "Zoom Pane",
            "Close Pane",
            "Reset Terminal"
        ]
    );
    assert!(!items[0].1 && !items[1].1);
    assert!(items[8].1, "the terminal menu can close the final pane");
    keys(cx, "down");
    shot!("terminal-menu-skip");
    {
        let _guard = tile_roundtrip::FixturePointer::new(target);
        // A release on disabled Copy or on the separator ends the press.
        // Neither a late up nor a foreign button may select Split Right.
        for outside in [277., 320.] {
            target.left_down(390., 336.);
            target.send(WM_MOUSEMOVE, 390., outside, true);
            target.left_up(390., outside);
            wait!(95);
            view.update_in(cx, |v, _, _| {
                let ActiveOverlay::PaneMenu(menu) = &v.overlay else { panic!("disabled menu action") };
                assert!(menu.press == MenuPress::Idle);
                assert_eq!(menu.selected_title(), None);
            }).unwrap();
            target.left_up(390., 336.);
            wait!(95);
            assert_eq!(rows(cx)[2].0, "Split Right");
        }
    }
    keys(cx, "escape");
    wait!(110);
    target.click(32., y(0.));
    target.click(32., y(0.));
    wait!(130);
    assert_eq!(terminal.selected_text().as_deref(), Some("alpha"));
    right(420., 260.);
    wait!(110);
    keys(cx, "home");
    shot!("terminal-menu-copy");
    assert!(rows(cx)[0].1);
    keys(cx, "enter");
    wait!(430);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some("alpha"))
    })
    .unwrap();
    assert_eq!(terminal.selected_text().as_deref(), Some("alpha"));
    {
        let _guard = tile_roundtrip::FixturePointer::new(target);
        // Keyboard takeover while a link menu is held must not copy on up.
        target.send(WM_RBUTTONDOWN, 94., y(1.), false);
        wait!(175);
        keys(cx, "home down");
        target.send(WM_RBUTTONUP, 156., y(1.) + 42., false);
        shot!("terminal-menu-key-takeover");
        view.update_in(cx, |v, _, _| {
            assert!(matches!(&v.overlay, ActiveOverlay::PaneMenu(m) if m.selected_title() == Some("Copy Link")));
            assert_eq!(v.fixture_copy.as_deref(), Some("alpha"));
        }).unwrap();
        // Press Copy, slide to Copy Link and release over Copy. The final
        // motion is coalesced, so the actual release point is decisive.
        target.left_down(156., y(1.) + 17.);
        target.send(WM_MOUSEMOVE, 156., y(1.) + 42., true);
        shot!("terminal-menu-primary-drag");
        target.left_up(156., y(1.) + 17.);
        wait!(165);
        view.update_in(cx, |v, _, _| {
            assert!(matches!(v.overlay, ActiveOverlay::None));
            assert_eq!(v.fixture_copy.as_deref(), Some("alpha"));
        }).unwrap();
    }
    target.send(WM_RBUTTONDOWN, 94., y(1.), false);
    wait!(160);
    unsafe {
        assert_ne!(
            PostMessageW(
                target.hwnd as _,
                WM_MOUSEMOVE,
                2,
                target.position(156., y(1.) + 42.)
            ),
            0
        );
    }

    shot!("terminal-menu-link");
    assert_eq!(rows(cx)[1].0, "Copy Link");
    target.send(WM_RBUTTONUP, 156., y(1.) + 42., false);
    wait!(135);
    view.update_in(cx, |v, _, _| {
        assert_eq!(
            v.fixture_copy.as_deref(),
            Some("https://example.test/Fugue")
        )
    })
    .unwrap();
    right(94., y(2.));
    shot!("terminal-menu-file");
    assert_eq!(rows(cx)[3].0, "Show in File Explorer");
    keys(cx, "escape");
    wait!(110);
    let sample = "echo 'Ready for review'\necho 'Fugue paste sample'";
    view.update_in(cx, |v, _, _| {
        v.fixture_copy = Some(sample.into());
    })
    .unwrap();
    assert!(terminal.paste_needs_confirmation(sample));
    right(420., 260.);
    wait!(125);
    target.send(WM_MOUSEMOVE, 470., 302., false);
    shot!("terminal-menu-paste");
    target.click(470., 302.);
    shot!("terminal-paste-review");
    target.expect_locked_frame();
    target.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CLOSE, 0., 0., false);
    wait!(100);
    view.update_in(cx, |v, _, _| {
        assert!(v.paste_prompt.is_some() && v.close_prompt.is_none());
        assert_eq!(v.focused_pane().unwrap().id, terminal.id);
    }).unwrap();
    // Centering the 64pt warning icon and its 12pt gap shifts the review
    // field and both actions down by half that total.
    let review_y = |y: f32| y + 38.;
    // Neither a secondary release nor a late primary up after capture
    // loss may approve the pending multiline command.
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_CANCELMODE};
        let (x, y) = (725., review_y(495.));
        let held = |cx: &mut gpui::AsyncWindowContext| {
            view.update_in(cx, |v, _, _| {
                v.paste_prompt.as_ref().expect("paste review was dismissed").confirm_held()
            }).unwrap()
        };
        target.send(WM_MOUSEMOVE, x, y, false);
        target.send(WM_LBUTTONDOWN, x, y, true);
        wait!(100);
        assert!(held(cx));
        for (msg, mask) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe { PostMessageW(target.hwnd as _, msg, mask, target.position(x, y)) }, 0);
        }
        wait!(100);
        assert!(held(cx));
        assert_ne!(unsafe { PostMessageW(target.hwnd as _, WM_CANCELMODE, 0, 0) }, 0);
        target.send(WM_LBUTTONUP, x, y, false);
        wait!(110);
        assert!(!held(cx));
        assert_eq!(terminal.search("Ready for review").total(), 0);
    }
    keys(cx, "ctrl-a ctrl-c tab");
    shot!("terminal-paste-selected");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), Some(sample))
    })
    .unwrap();
    keys(cx, "enter");
    wait!(110);
    view.update_in(cx, |v, _, _| assert!(v.paste_prompt.is_none()))
        .unwrap();
    assert_eq!(terminal.search("Ready for review").total(), 0);
    assert_eq!(terminal.selected_text().as_deref(), Some("alpha"));

    // Review a long clipboard without sending any of it to the live shell.
    let prefix = "中e\u{301}👩‍💻";
    let mut long = format!("{prefix} Review only\n");
    for i in 1..=24 {
        long.push_str(&format!("# preview-row-{i:02} {}\n", "x".repeat(i)));
    }
    long.push_str("# end-of-review");
    view.update_in(cx, |v, _, _| v.fixture_copy = Some(long.clone())).unwrap();
    keys(cx, "ctrl-shift-v");
    shot!("terminal-paste-long");
    keys(cx, "ctrl-space ctrl-enter");
    view.update_in(cx, |v, _, _| assert!(v.paste_prompt.is_some())).unwrap();
    keys(cx, "shift-down ctrl-c");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_deref(), long.split_inclusive('\n').next());
    }).unwrap();
    keys(cx, "shift-up");
    keys(cx, "shift-right shift-right shift-right ctrl-c");
    view.update_in(cx, |v, _, _| assert_eq!(v.fixture_copy.as_deref(), Some(prefix))).unwrap();
    keys(cx, "pagedown");
    shot!("terminal-paste-page");
    keys(cx, "ctrl-end");
    shot!("terminal-paste-tail");
    // The release can carry all the displacement without a drag event.
    target.send(WM_MOUSEMOVE, 803., review_y(451.), false);
    target.send(WM_LBUTTONDOWN, 803., review_y(451.), true);
    wait!(70);
    target.send(WM_LBUTTONUP, 803., review_y(350.), false);
    shot!("terminal-paste-thumb-released");
    keys(cx, "ctrl-end");
    wait!(120);
    // Drag the thumb back to the first line without moving the selection.
    target.send(WM_MOUSEMOVE, 803., review_y(451.), false);
    target.send(WM_LBUTTONDOWN, 803., review_y(451.), true);
    wait!(100);
    target.send(WM_MOUSEMOVE, 803., review_y(350.), true);
    shot!("terminal-paste-thumb");
    target.send(WM_LBUTTONUP, 803., review_y(350.), false);
    wait!(130);
    keys(cx, "ctrl-c");
    view.update_in(cx, |v, _, _| assert_eq!(v.fixture_copy.as_deref(), Some(prefix))).unwrap();
    target.send(WM_MOUSEMOVE, 477., review_y(368.), false);
    target.send(WM_LBUTTONDOWN, 477., review_y(368.), true);
    wait!(100);
    target.send(WM_MOUSEMOVE, 740., review_y(505.), true);
    wait!(840);
    target.send(WM_LBUTTONUP, 740., review_y(505.), false);
    shot!("terminal-paste-drag");
    keys(cx, "ctrl-c");
    view.update_in(cx, |v, _, _| {
        assert!(v.paste_prompt.is_some());
        let copied = v.fixture_copy.as_deref().unwrap();
        assert!(copied.contains("preview-row-02") && copied.contains("preview-row-10"), "{copied:?}");
    }).unwrap();
    keys(cx, "escape");
    wait!(150);
    assert_eq!(terminal.search("preview-row-").total(), 0);
    assert_eq!(terminal.selected_text().as_deref(), Some("alpha"));
    // A single logical line spans several visual rows. Check both sides
    // of the shared wrap boundary before selecting by pointer release.
    let wrapped = format!("# review {}end\n# last", "abcdefgh ".repeat(22));
    view.update_in(cx, |v, _, _| v.fixture_copy = Some(wrapped.clone())).unwrap();
    keys(cx, "ctrl-shift-v");
    shot!("terminal-paste-wrap");
    keys(cx, "shift-end ctrl-c");
    shot!("terminal-paste-wrap-selected");
    let copied = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.fixture_copy.clone().unwrap()).unwrap()
    };
    let first_row = copied(cx);
    assert!(wrapped.starts_with(&first_row) && (28..75).contains(&first_row.len()));
    keys(cx, "shift-home shift-down shift-down ctrl-c");
    let first_two = copied(cx);
    assert!(first_two.starts_with(&first_row) && first_two.len() > first_row.len());
    assert!(!first_two.contains('\n'));
    keys(cx, "shift-up ctrl-c");
    assert_eq!(copied(cx), first_row);
    // No intervening move. Windows may deliver the endpoint only on up.
    target.send(WM_MOUSEMOVE, 475., review_y(368.), false);
    target.send(WM_LBUTTONDOWN, 475., review_y(368.), true);
    wait!(80);
    target.send(WM_LBUTTONUP, 665., review_y(368.), false);
    wait!(100);
    keys(cx, "ctrl-c");
    let partial = copied(cx);
    assert!(first_row.starts_with(&partial) && (15..first_row.len()).contains(&partial.len()));
    keys(cx, "escape");
    wait!(180);
    assert_eq!(terminal.search("abcdefgh").total(), 0);
    assert_eq!(terminal.selected_text().as_deref(), Some("alpha"));
    view.update_in(cx, |v, _, _| v.fixture_copy = Some(sample.into())).unwrap();
    view.update_in(cx, |v, _, _| v.prefs.pastes_on_middle_click = false)
        .unwrap();
    target.send(WM_MBUTTONDOWN, 310., 300., false);
    target.send(WM_MBUTTONUP, 310., 300., false);
    wait!(180);
    view.update_in(cx, |v, _, _| {
        assert!(v.paste_prompt.is_none());
        v.prefs.pastes_on_middle_click = true;
    })
    .unwrap();
    // A system interruption and a stale up can be queued together.
    // Neither may paste, even when the pointer is still inside the pane.
    target.send(WM_MBUTTONDOWN, 310., 300., false);
    assert_ne!(unsafe {
        PostMessageW(target.hwnd as _, windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0, 0)
    }, 0);
    target.send(WM_MBUTTONUP, 310., 300., false);
    wait!(160);
    view.update_in(cx, |v, _, _| {
        assert!(v.paste_prompt.is_none());
        assert_eq!(v.fixture_copy.as_deref(), Some(sample));
    }).unwrap();
    target.send(WM_MBUTTONDOWN, 310., 300., true);
    target.send(WM_MBUTTONUP, 310., 48., false);
    wait!(160);
    view.update_in(cx, |v, _, cx| {
        assert!(v.paste_prompt.is_none());
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    wait!(160);
    target.send(WM_MBUTTONDOWN, 310., 300., true);
    target.send(WM_MBUTTONUP, 310., 300., false);
    shot!("terminal-paste-zh");
    view.update_in(cx, |v, _, _| assert!(v.paste_prompt.is_some()))
        .unwrap();
    keys(cx, "escape");
    wait!(130);
    right(1250., 745.);
    shot!("terminal-menu-corner");
    keys(cx, "escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.fixture_copy = Some("echo ('paste-'+(7*6))\r\n".into());
        cx.notify();
    })
    .unwrap();
    wait!(160);
    keys(cx, "ctrl-shift-v");
    wait!(250);
    view.update_in(cx, |v, _, _| assert!(v.paste_prompt.is_some()))
        .unwrap();
    keys(cx, "enter");
    for _ in 0..25 {
        wait!(100);
        if terminal.search("paste-42").total() > 0 {
            break;
        }
    }
    assert_eq!(terminal.search("paste-42").total(), 1);
    assert!(terminal.selected_text().is_none());
    shot!("terminal-paste-sent");
    view.update_in(cx, |v, w, cx| {
        v.drop_paths(
            id,
            &[r"C:\test files\O'Brien".into(), r"C:\Fugue\docs.txt".into()],
            w,
            cx,
        );
        assert!(v.paste_prompt.is_none());
    })
    .unwrap();
    shot!("terminal-drop-paths");
    assert_eq!(
        terminal
            .search(r"'C:\test files\O''Brien' 'C:\Fugue\docs.txt'")
            .total(),
        1
    );
    terminal.write_input(b"\x1b");
    wait!(170);

    right(420., 260.);
    wait!(165);
    keys(cx, "home down enter");
    wait!(750);
    let second = view
        .update_in(cx, |v, _, _| v.focused_pane().unwrap())
        .unwrap();
    assert_ne!(second.id, id);
    {
        let _guard = tile_roundtrip::FixturePointer::new(target);
        // Keep the right pane focused while tracking the left header menu.
        // Only release on Rename should transfer focus and open the editor.
        target.control_down(54., 64.);
        wait!(180);
        target.send(WM_MOUSEMOVE, 172., 106., true);
        shot!("terminal-menu-header-control");
        view.update_in(cx, |v, _, _| {
            assert!(matches!(&v.overlay, ActiveOverlay::PaneMenu(m) if m.selected_title() == Some("Relay to Agent…")));
            assert_eq!(v.focused_pane().unwrap().id, second.id);
        }).unwrap();
        target.left_up(172., 81.);
        wait!(210);
        view.update_in(cx, |v, _, _| {
            assert!(matches!(v.overlay, ActiveOverlay::Value { page: ValuePage::Pane(target), .. } if target == id));
            assert_eq!(v.focused_pane().unwrap().id, id);
        }).unwrap();
        keys(cx, "escape");
        wait!(195);
        view.update_in(cx, |v, w, cx| v.execute_command(AppCommand::FocusPane(Direction::Right), w, cx)).unwrap();
        wait!(145);
        view.update_in(cx, |v, _, _| assert_eq!(v.focused_pane().unwrap().id, second.id)).unwrap();
    }
    right(310., 260.);
    shot!("terminal-menu-split");
    view.update_in(cx, |v, _, _| assert_eq!(v.focused_pane().unwrap().id, id))
        .unwrap();
    assert_eq!(rows(cx)[7], ("Zoom Pane".into(), true));
    keys(cx, "end up up enter");
    wait!(450);
    right(420., 260.);
    shot!("terminal-menu-zoom");
    assert_eq!(rows(cx)[7].0, "Restore Pane");
    keys(cx, "end up up enter");
    wait!(430);
    right(310., 260.);
    wait!(160);
    keys(cx, "end up up up enter");
    wait!(620);
    let m = view
        .update_in(cx, |v, _, _| *v.pane_metrics[&id].lock().unwrap())
        .unwrap();
    right(m.origin_x + 100., m.origin_y + 85.);
    shot!("terminal-menu-float");
    assert_eq!(rows(cx)[6].0, "Dock Pane");
    keys(cx, "escape");
    wait!(115);
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleFloating, w, cx);
        v.fixture_copy = Some(sample.into());
        v.paste_clipboard(w, cx);
        assert!(v.paste_prompt.is_some());
        v.active_session_mut()
            .unwrap()
            .active_tab_mut()
            .unwrap()
            .focus(second.id);
        v.resolve_paste(true, w, cx);
        assert!(v.paste_prompt.is_none());
        cx.notify();
    })
    .unwrap();
    wait!(300);
    for p in [&terminal, &second] {
        assert_eq!(p.search("Ready for review").total(), 0);
    }
    // Capture exact input order without running a command. The application
    // enables DEC 2004 while the review is open. Focus must return before
    // sending the newly bracketed text, even without a render in between.
    let (agent, mut wire) = TerminalPane::fixture_focus();
    agent.fixture_output(b"\x1b[?1004h");
    view.update_in(cx, |v, w, cx| {
        let previous = v.active_session;
        let session = SessionModel::local_with_pane("Review".into(), agent.clone()).unwrap();
        v.active_session = session.id;
        v.sessions.push(session);
        v.focus_handle.focus(w);
        v.fixture_copy = Some("first\r\nsecond".into());
        v.paste_clipboard(w, cx);
        assert!(v.paste_prompt.is_some());
        assert!(!v.terminal_focus.active());
        agent.expect_input(&mut wire, &[b"\x1b[I", b"\x1b[O"]);
        v.resolve_paste(false, w, cx);
        assert!(v.terminal_focus.owns(&agent));
        agent.expect_input(&mut wire, &[b"\x1b[I"]);
        // A presentation change can precede the focus update. Even if the
        // focused pane ID is unchanged, the hidden pane must receive no text.
        v.paste_clipboard(w, cx);
        let (peer, _peer_wire) = TerminalPane::fixture_focus();
        let s = v.active_session_mut().unwrap();
        s.panes.insert(peer.id, peer.clone());
        s.tabs[0].layout = s.tabs[0].layout.split_leaf(agent.id, SplitAxis::Columns, peer.id);
        s.tabs[0].zoomed_pane = Some(peer.id);
        assert_eq!(s.tabs[0].focused_pane, agent.id);
        v.resolve_paste(true, w, cx);
        assert!(v.paste_prompt.is_none() && !v.terminal_focus.active());
        agent.expect_input(&mut wire, &[b"\x1b[O"]);
        v.active_session_mut().unwrap().tabs[0].zoomed_pane = None;
        v.sync_terminal_target(w, cx);
        agent.expect_input(&mut wire, &[b"\x1b[I"]);
        v.paste_clipboard(w, cx);
        assert!(v.paste_prompt.is_some());
        assert!(!v.terminal_focus.active());
        v.sync_terminal_target(w, cx);
        agent.fixture_output(b"\x1b[?2004h");
        v.resolve_paste(true, w, cx);
        v.resolve_paste(true, w, cx);
        agent.expect_input(&mut wire, &[
            b"\x1b[O", b"\x1b[I", b"\x1b[200~first\nsecond\x1b[201~",
        ]);
        // A new pane receives the focus report before its first mouse
        // report, even when there is no render between the two inputs.
        v.update_terminal_focus(None);
        agent.fixture_output(b"\x1b[?1002h\x1b[?1006h");
        let pane = v.focus_terminal_press(agent.id, MouseButton::Left, w, cx).unwrap();
        let metrics = TerminalCanvasMetrics {
            cell_w: 8., line_h: 16., cols: 80, rows: 24, ..Default::default()
        };
        let at = |x| metrics.mouse_at(gpui::point(px(x), px(8.)));
        v.reported_left = pane.report_button(MouseButton::Left, at(4.), Default::default());
        v.reported_left.as_mut().unwrap().motion(at(20.), Default::default());
        v.watch_terminal_press(MouseButton::Left, w, cx);
        unsafe {
            windows_sys::Win32::UI::WindowsAndMessaging::SendMessageW(
                target.hwnd as _, windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0, 0,
            );
        }
        assert!(v.cancel_interrupted_terminal());
        assert!(!v.cancel_interrupted_terminal());
        assert!(v.terminal_focus.owns(&agent));
        agent.expect_input(&mut wire, &[
            b"\x1b[O", b"\x1b[I", b"\x1b[<0;1;1M", b"\x1b[<32;3;1M", b"\x1b[<0;3;1m",
        ]);
        v.active_session = previous;
        v.sessions.pop();
        v.sync_terminal_target(w, cx);
        cx.notify();
    }).unwrap();
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().close_tab(tab);
        v.fixture_copy = None;
        cx.notify();
    })
    .unwrap();
    wait!(250);
    eprintln!("Terminal right-click actions, links, alert, middle click, real PTY and focus change verified");
}

async fn selection_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let (tab, terminal) = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut().unwrap().new_tab_at(None).unwrap();
            let session = v.active_session().unwrap();
            cx.notify();
            (session.selected_tab, v.focused_pane().unwrap())
        })
        .unwrap();
    wait!(720);
    terminal.write_input(b"cls; 1..120 | % {echo ('alpha beta gamma delta '+$_)}\r");
    for _ in 0..50 {
        wait!(100);
        if terminal.search("delta 120").total() == 1 {
            break;
        }
    }
    wait!(200);
    let id = terminal.id;
    let m = view
        .update_in(cx, |v, _, _| *v.pane_metrics[&id].lock().unwrap())
        .unwrap();
    let x = |c: f32| m.origin_x + (c + 0.5) * m.cell_w;
    let y = |r: f32| m.origin_y + (r + 0.5) * m.line_h;
    let drag = |a, b, c, d| {
        target.send(WM_MOUSEMOVE, x(a), y(b), false);
        target.send(WM_LBUTTONDOWN, x(a), y(b), true);
        target.send(WM_MOUSEMOVE, x(c), y(d), true);
        target.send(WM_LBUTTONUP, x(c), y(d), false);
    };
    target.click(x(8.), y(8.));
    target.click(x(8.), y(8.));
    shot!("selection-word");
    assert_eq!(terminal.selected_text().as_deref(), Some("beta"));
    for _ in 0..3 {
        target.click(x(15.), y(9.));
    }
    shot!("selection-line");
    assert!(terminal
        .selected_text()
        .unwrap()
        .starts_with("alpha beta gamma delta "));
    drag(6., 8., 15., 12.);
    shot!("selection-drag");
    let text = terminal.selected_text().unwrap();
    assert_eq!(text.lines().count(), 5);
    assert!(text.starts_with("beta gamma delta ") && text.ends_with("alpha beta gamma"));
    keys(cx, "ctrl-shift-c");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy.as_ref(), Some(&text));
        if !crate::config::reduce_motion() {
            assert!(v.copy_shine.contains_key(&id));
        }
    })
    .unwrap();
    wait!(94);
    let handle = target.hwnd;
    cx.background_executor()
        .spawn(async move { capture(handle, "selection-shine") })
        .await;
    wait!(360);
    assert_eq!(terminal.selected_text(), Some(text.clone()));
    view.update_in(cx, |v, _, cx| {
        assert!(v.copy_progress(id).is_none());
        v.prefs.behavior.copy_on_selection = true;
        v.prefs.terminal_colors.copy_animation = false;
        v.prefs.terminal_colors.rounded_selection = false;
        v.fixture_copy = None;
        cx.notify();
    })
    .unwrap();
    drag(15., 12., 6., 8.);
    shot!("selection-square");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.fixture_copy.as_ref(), Some(&text));
        assert!(v.copy_shine.is_empty());
        v.prefs.behavior.copy_on_selection = false;
        v.prefs.terminal_colors.copy_animation = true;
        v.prefs.terminal_colors.rounded_selection = true;
        cx.notify();
    })
    .unwrap();
    // Exercise Alt without injecting system-wide keyboard input.
    for (col, row, text, name) in [
        (9., 12., vec!["beta"; 5], "selection-rectangle"),
        (13., 37., vec!["beta gam"; 30], "selection-tall"),
    ] {
        view.update_in(cx, |v, _, cx| {
            let mods = gpui::Modifiers {
                alt: true,
                ..Default::default()
            };
            let pos = |c, r| gpui::point(px(x(c)), px(y(r)));
            v.prefs.dark_mode = true;
            v.begin_selection(id, |_| (6, 8), 1, true, pos(6., 8.));
            let end = pos(col, row);
            v.drag_selection(
                &MouseMoveEvent {
                    position: end,
                    pressed_button: Some(MouseButton::Left),
                    modifiers: mods,
                },
                cx,
            );
            v.end_selection(
                &MouseUpEvent {
                    button: MouseButton::Left,
                    position: end,
                    modifiers: mods,
                    click_count: 1,
                },
                cx,
            );
            assert_eq!(terminal.selected_text().unwrap(), text.join("\n"));
            cx.notify();
        }).unwrap();
        shot!(name);
    }
    // Freeze just the test clock to check the same three frames at any refresh rate.
    view.update_in(cx, |v, _, _| v.fixture_copy_progress = Some(0.)).unwrap();
    keys(cx, "ctrl-shift-c");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.fixture_copy, terminal.selected_text());
        assert!(v.copy_shine.contains_key(&id));
    }).unwrap();
    shot!("selection-tall-start");
    view.update_in(cx, |v, _, cx| {
        v.fixture_copy_progress = Some(1. - 0.5f32.powf(1. / 2.2));
        cx.notify();
    }).unwrap();
    shot!("selection-tall-center");
    view.update_in(cx, |v, _, cx| {
        v.fixture_copy_progress = Some(1.);
        cx.notify();
    }).unwrap();
    shot!("selection-tall-end");
    view.update_in(cx, |v, _, cx| {
        v.fixture_copy_progress = None;
        assert!(v.copy_progress(id).is_none());
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    keys(cx, "ctrl-shift-a");
    shot!("selection-all");
    let all = terminal.selected_text().unwrap();
    assert!(all.contains("delta 1\n") && all.contains("delta 120"));
    target.send(WM_LBUTTONDOWN, x(4.), y(5.), true);
    target.send(WM_MOUSEMOVE, x(4.), m.origin_y - 15., true);
    wait!(225);
    assert!(terminal.history().offset >= 3, "{:?}", terminal.history());
    target.send(WM_LBUTTONUP, x(4.), m.origin_y - 15., false);
    wait!(100);
    let frozen = terminal.history().offset;
    shot!("selection-autoscroll");
    assert_eq!(terminal.history().offset, frozen);
    assert!(terminal.selected_text().unwrap().lines().count() >= 9);
    view.update_in(cx, |v, _, _| {
        v.prefs.behavior.copy_on_selection = true;
        v.fixture_copy = Some("unchanged".into());
    }).unwrap();
    target.send(WM_LBUTTONDOWN, x(6.), y(9.), true);
    target.send(WM_MOUSEMOVE, x(6.), m.origin_y - 15., true);
    wait!(155);
    assert!(terminal.history().offset > frozen);
    assert_ne!(unsafe {
        PostMessageW(target.hwnd as _, windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0, 0)
    }, 0);
    wait!(120);
    let stopped = terminal.history().offset;
    let selected = terminal.selected_text().unwrap();
    wait!(160);
    assert_eq!(terminal.history().offset, stopped);
    target.send(WM_LBUTTONUP, x(13.), y(6.), false);
    wait!(110);
    assert_eq!(terminal.selected_text(), Some(selected));
    view.update_in(cx, |v, _, cx| {
        assert!(v.selection_drag.is_none());
        assert_eq!(v.fixture_copy.as_deref(), Some("unchanged"));
        v.prefs.behavior.copy_on_selection = false;
        v.active_session_mut().unwrap().close_tab(tab);
        v.fixture_copy = None;
        cx.notify();
    })
    .unwrap();
    wait!(200);

    // A full-screen program supplies the header and outer margins. A selection
    // covering the entire viewport must not become the new program color.
    let (editor, _peer) = TerminalPane::fixture_focus();
    let local = SessionModel::local_with_pane("Selection".into(), editor.clone()).unwrap();
    let (old, prefs) = view.update_in(cx, |v, _, cx| {
        let saved = v.prefs.clone();
        v.prefs.match_program_backgrounds = true;
        v.prefs.behavior.edge = crate::palette_options::Edge::Extend;
        v.prefs.glass = false;
        v.prefs.motion = crate::config::Motion::Snappy;
        let old = std::mem::replace(&mut v.active_session, local.id);
        v.sessions.push(local);
        cx.notify();
        (old, saved)
    }).unwrap();
    wait!(360);
    editor.fixture_confirm_size();
    editor.fixture_output(b"\x1b[?1049h\x1b[?25l\x1b[48;2;21;48;80m\x1b[2J\x1b[Heditor");
    wait!(260);
    shot!("selection-program");
    let m = view.update_in(cx, |v, _, _| *v.pane_metrics[&editor.id].lock().unwrap()).unwrap();
    assert_eq!(m.program_background.map(crate::theme::hex), Some(0x153050));
    let (_, _, _, cols, rows) = editor.snapshot_lines(FugueTheme::default_light(), Default::default());
    editor.select_cells((0, 0), (cols - 1, rows - 1));
    view.update_in(cx, |_, _, cx| cx.notify()).unwrap();
    shot!("selection-program-all");
    keys(cx, "ctrl-shift-p");
    shot!("selection-program-palette");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::CommandPalette { .. }));
    }).unwrap();
    keys(cx, "escape");
    wait!(260);
    assert_eq!(editor.selected_text().as_deref(), Some("editor"));
    view.update_in(cx, |v, _, cx| {
        let after = *v.pane_metrics[&editor.id].lock().unwrap();
        assert_eq!(after.program_background, m.program_background);
        v.copy_from_pane(cx);
        assert_eq!(v.fixture_copy.as_deref(), Some("editor"));
        assert_eq!(v.copy_shine.contains_key(&editor.id), !crate::config::reduce_motion());
        v.active_session = old;
        cx.notify();
    }).unwrap();
    wait!(125);
    let (other, _other_wire) = TerminalPane::fixture_focus();
    view.update_in(cx, |v, _, cx| {
        assert!(v.copy_shine.is_empty(), "hidden session retained the copy timer");
        assert_eq!(editor.selected_text().as_deref(), Some("editor"));
        let s = v.sessions.last_mut().unwrap();
        s.panes.insert(other.id, other.clone());
        s.tabs[0].split_at(editor.id, Direction::Right, other.id, Uuid::new_v4());
        v.active_session = s.id;
        v.prefs.match_program_backgrounds = false;
        cx.notify();
    }).unwrap();
    wait!(420);
    for pane in [&editor, &other] {
        pane.fixture_confirm_size();
        pane.fixture_output(b"\x1b[?25l\x1b[0m\x1b[2J\x1b[10;6H01234567890123456789012345678901");
        pane.select_cells((5, 9), (36, 9));
    }
    view.update_in(cx, |v, _, cx| {
        v.fixture_copy_progress = Some(0.);
        for pane in [&editor, &other] {
            v.active_session_mut().unwrap().tabs[0].focus(pane.id);
            v.copy_from_pane(cx);
            assert_eq!(v.fixture_copy.as_deref(), Some("01234567890123456789012345678901"));
        }
    }).unwrap();
    shot!("selection-split-start");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.copy_shine.len(), 2);
        v.fixture_copy_progress = Some(1. - 0.5f32.powf(1. / 2.2));
        cx.notify();
    }).unwrap();
    shot!("selection-split-both");
    view.update_in(cx, |v, _, cx| {
        // Restart the same selection on the right. Only its band should disappear.
        v.begin_selection(other.id, |_| (5, 9), 1, false, Default::default());
        v.retain_local_drag(None);
        other.select_cells((5, 9), (36, 9));
        assert!(!v.copy_shine.contains_key(&other.id));
        assert!(v.copy_shine.contains_key(&editor.id));
        cx.notify();
    }).unwrap();
    shot!("selection-split-left");
    view.update_in(cx, |v, _, cx| {
        v.fixture_copy_progress = None;
        v.active_session = old;
        v.sessions.pop();
        v.prefs = prefs;
        v.fixture_copy = None;
        cx.notify();
    }).unwrap();
    wait!(200);
}
async fn selection_preferences(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("selection", 269.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    use crate::terminal_colors::SelectionSource;
    shot!("settings-selection");
    target.click(692., 360.);
    target.click(692., 396.);
    target.click(692., 504.);
    wait!(225);
    let p = FuguePreferences::load();
    assert!(
        p.behavior.copy_on_selection
            && !p.terminal_colors.copy_animation
            && !p.terminal_colors.rounded_selection
    );
    target.click(694., 432.);
    shot!("settings-selection-options");
    target.click(610., 490.);
    wait!(160);
    target.click(694., 468.);
    wait!(170);
    target.click(610., 498.);
    shot!("settings-selection-inverse");
    let colors = FuguePreferences::load().terminal_colors;
    assert_eq!(colors.selection_fg, SelectionSource::Background);
    assert_eq!(colors.selection_bg, SelectionSource::Foreground);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    // A translated footer above this section may wrap onto a different number of lines.
    wait!(180);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("selection", 269.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-selection-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.behavior.copy_on_selection = false;
        v.prefs.terminal_colors.copy_animation = true;
        v.prefs.terminal_colors.rounded_selection = true;
        v.prefs.terminal_colors.selection_fg = SelectionSource::Theme;
        v.prefs.terminal_colors.selection_bg = SelectionSource::Theme;
        v.prefs.save();
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
    })
    .unwrap();
    wait!(210);
}

#[path="visual_restore_agent.rs"]
mod restore_agent;
#[path="visual_find_agent.rs"]
mod find_agent;
#[path="visual_deck.rs"]
mod deck_roundtrip;
#[path="visual_switch.rs"]
mod switch_roundtrip;
#[path="visual_find_history.rs"]
mod find_history;
async fn find_states(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let terminal = view
        .update_in(cx, |v, _, _| {
            let p = v.focused_pane().unwrap();
            assert!(p.block_id.is_none());
            let bar = &v.find_bars[&p.id];
            assert!(!bar.enabled(1) && !bar.enabled(-1));
            assert_eq!(bar.count(), "");
            p
        })
        .unwrap();
    let id = terminal.id;
    let bounds = view
        .update_in(cx, |v, _, _| v.find_bars[&id].bounds.get())
        .unwrap();
    let x = f32::from(bounds.right());
    let y = f32::from(bounds.center().y);
    assert!((x - 1264.).abs() < 3. && (y - 107.).abs() < 3.);
    terminal.write_input(b"1..3 | % { echo ('Fugue'+(7*6)+' entry '+$_) }\r");
    for _ in 0..40 {
        wait!(95);
        if terminal.search("fugue42").total() == 3 {
            break;
        }
    }
    assert_eq!(terminal.search("fugue42").total(), 3);
    terminal.select_cells((0, 0), (1, 0));
    let selected = *terminal.selection.lock().unwrap();
    keys(cx, "f u g u e 4 2");
    macro_rules! check {
        ($count:expr,$prev:expr) => {{
            view.update_in(cx, |v, _, _| {
                let b = &v.find_bars[&id];
                assert_eq!(b.count(), $count);
                assert_eq!(b.enabled(-1), $prev);
            })
            .unwrap();
        }};
    }
    let pointer_guard = tile_roundtrip::FixturePointer::new(target);
    tile_roundtrip::activate(target, cx).await;
    shot!("find-first");
    check!("Match 1 of 3", false);
    // The drag and its final release cross the terminal surface. Neither
    // event should start a terminal selection or send input to the shell.
    let left = f32::from(bounds.left()) + 11.;
    target.send(WM_MOUSEMOVE, left, y, false);
    target.send(WM_LBUTTONDOWN, left, y, true);
    target.send(WM_MOUSEMOVE, left + 110., y + 60., true);
    shot!("find-drag-out");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..7);
    }).unwrap();
    target.send(WM_LBUTTONUP, left + 110., y + 60., false);
    target.send(WM_MOUSEMOVE, left, y, false);
    wait!(140);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..7);
        assert!(!v.palette_query.dragging());
    }).unwrap();
    assert_eq!(*terminal.selection.lock().unwrap(), selected);
    keys(cx, "end");
    eprintln!("Find selection crossed the bar and left the terminal selection intact");
    target.click(x - 60., y);
    wait!(145);
    check!("Match 1 of 3", false);
    target.send(WM_MOUSEMOVE,x-38.,y,false);
    wait!(810);
    shot!("find-next-tip");
    capture_tip_popup(view, cx, "find-next-tip").await;
    view.update_in(cx,|v,_,_|assert_eq!(v.tips.visible_control(),
        Some(ChromeControl::Find(id,find::Control::Next)))).unwrap();
    tile_roundtrip::leave_window(target);
    wait!(230);
    view.update_in(cx,|v,_,_|assert!(v.tips.visible_control().is_none())).unwrap();
    target.send(WM_MOUSEMOVE,x-38.,y,false);
    target.send(WM_LBUTTONDOWN,x-38.,y,true);
    shot!("find-next-pressed");
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW,WM_MBUTTONDOWN,WM_MBUTTONUP};
        for (msg,flags) in [(WM_MBUTTONDOWN,17),(WM_MBUTTONUP,1)] {
            assert_ne!(unsafe{PostMessageW(target.hwnd as _,msg,flags,target.position(x-38.,y))},0);
        }
    }
    wait!(120);
    check!("Match 1 of 3",false);
    target.send(WM_MOUSEMOVE,x-16.,y,true);
    shot!("find-next-out");
    target.send(WM_LBUTTONUP,x-16.,y,false);
    wait!(160);
    check!("Match 1 of 3",false);
    // The new query returns to the original text and row count before release.
    target.send(WM_MOUSEMOVE, x - 38., y, false);
    target.send(WM_LBUTTONDOWN, x - 38., y, true);
    wait!(90);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.chrome_press, Some(ChromeControl::Find(id, find::Control::Next)));
    }).unwrap();
    keys(cx, "end x backspace");
    shot!("find-next-replaced");
    check!("Match 1 of 3", false);
    view.update_in(cx, |v, _, _| assert!(v.chrome_press.is_none())).unwrap();
    target.send(WM_LBUTTONUP, x - 38., y, false);
    wait!(140);
    check!("Match 1 of 3", false);
    eprintln!("Find Next cancelled after same-frame query replacement");
    target.send(WM_MOUSEMOVE,630.,380.,false);
    keys(cx, "ctrl-f ctrl-shift-g");
    check!("Match 3 of 3", true);
    keys(cx, "ctrl-g shift-enter");
    shot!("find-wrap");
    check!("Match 3 of 3", true);
    target.click(x - 60., y);
    shot!("find-previous");
    check!("Match 2 of 3", true);
    target.click(x - 38., y);
    wait!(155);
    check!("Match 3 of 3", true);
    keys(cx, "enter ctrl-g");
    wait!(150);
    check!("Match 2 of 3", true);
    assert_eq!(*terminal.selection.lock().unwrap(), selected);
    keys(cx, "ctrl-shift-p ctrl-shift-g");
    wait!(150);
    // Shift+G belongs to Go to Directory while the palette is in front.
    // The Find bar behind it must retain its selected match.
    view.update_in(cx, |v, _, _| assert!(v.directory_open())).unwrap();
    check!("Match 2 of 3", true);
    keys(cx, "escape escape");
    view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::CommandPalette { .. }))).unwrap();
    keys(cx, "ctrl-g");
    check!("Match 3 of 3", true);
    keys(cx, "ctrl-shift-g ctrl-shift-g");
    wait!(150);
    check!("Match 1 of 3", true);
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::Find { pane, query } = &v.overlay else {
            panic!("Find Previous did not restore the query editor");
        };
        assert_eq!(*pane, id);
        assert_eq!(query, "fugue42");
        assert_eq!(v.palette_query.selected(query), 0..7);
        assert!(!v.terminal_focus.active());
    }).unwrap();
    keys(cx, "f10 right right end right down");
    shot!("app-menu-find-next");
    view.update_in(cx, |v,_,_|assert!(matches!(v.overlay,ActiveOverlay::AppMenu(AppMenuCategory::Find,Some(2))))).unwrap();
    keys(cx, "enter");
    wait!(140);
    check!("Match 2 of 3",true);
    keys(cx,"ctrl-f f10 right right");
    shot!("app-menu-edit-field");
    view.update_in(cx,|v,w,_|{
        let edit=v.menu_items(AppMenuCategory::Edit,w);
        for row in [0,3,4,6,7] {assert!(edit[row].enabled,"disabled {}",edit[row].title);}
        assert!(!edit[1].enabled);
    }).unwrap();
    keys(cx,"end up up up enter");
    wait!(170);
    check!("",false);
    keys(cx,"f10 right right home enter");
    wait!(370);
    // TerminalPane.hasNavigatedSearch resets only when the bar closes.
    check!("Match 1 of 3",true);
    keys(cx,"ctrl-shift-g");
    wait!(110);
    check!("Match 3 of 3",true);
    keys(cx,"ctrl-g ctrl-g");
    wait!(110);
    check!("Match 2 of 3",true);
    assert_eq!(*terminal.selection.lock().unwrap(), selected);
    keys(cx, "ctrl-f");
    shot!("find-selection");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..7);
        v.replace_and_mark_text_in_range(None, "查找", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    shot!("find-ime");
    keys(cx,"down enter");
    check!("Match 2 of 3", true);
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "未找到", w, cx)
    })
    .unwrap();
    shot!("find-empty");
    check!("No matches", false);
    keys(cx, "ctrl-z");
    wait!(185);
    check!("Match 1 of 3", true);
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    shot!("find-dark");
    view.update_in(cx, |v,_,cx| {
        v.prefs.glass=true;
        v.prefs.tint_with_theme=false;
        cx.notify()
    }).unwrap();
    shot!("find-dark-glass");
    view.update_in(cx, |v,_,cx| {
        v.prefs.glass=false;
        v.prefs.tint_with_theme=true;
        cx.notify()
    }).unwrap();
    wait!(160);
    target.click(x - 16., y);
    wait!(170);
    view.update_in(cx, |v, _, cx| {
        assert!(!v.find_bars.contains_key(&id) && matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(*terminal.selection.lock().unwrap(), selected);
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    shot!("find-closed");
    keys(cx, "ctrl-f f u g u e 4 2");
    wait!(210);
    terminal.write_input(b"echo ('Fugue'+(7*6)+' entry 4')\r");
    for _ in 0..50 {
        wait!(90);
        if view
            .update_in(cx, |v, _, _| v.find_bars[&id].count() == "Match 1 of 4")
            .unwrap()
        {
            break;
        }
    }
    shot!("find-output");
    check!("Match 1 of 4", false);
    let second = view
        .update_in(cx, |v, _, cx| {
            v.active_session_mut()
                .unwrap()
                .split_focused(SplitAxis::Columns)
                .unwrap();
            cx.notify();
            v.focused_pane().unwrap().id
        })
        .unwrap();
    wait!(650);
    keys(cx, "ctrl-f z z q x");
    shot!("find-split");
    let selected_query = |cx: &mut gpui::AsyncWindowContext, owner, value: &str| {
        view.update_in(cx, |v, _, _| {
            let ActiveOverlay::Find {pane, query} = &v.overlay else {
                panic!("Missing Find after navigating to {value}");
            };
            assert_eq!(*pane, owner);
            assert_eq!(v.focused_pane().unwrap().id, owner);
            assert_eq!(query, value);
            assert_eq!(v.palette_query.selected(query), 0..value.len());
            assert!(!v.terminal_focus.active());
        }).unwrap()
    };
    keys(cx, "ctrl-alt-left");
    shot!("find-focus-left");
    selected_query(cx, id, "fugue42");
    keys(cx, "ctrl-]");
    shot!("find-focus-right");
    selected_query(cx, second, "zzqx");
    keys(cx, "ctrl-[");
    wait!(170);
    selected_query(cx, id, "fugue42");
    // The terminal surface is an explicit request to type in the shell.
    target.click(320., 345.);
    wait!(200);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(v.terminal_focus.owns(&terminal));
        assert_eq!(v.find_bars.len(), 2);
    }).unwrap();
    shot!("find-focus-terminal");
    keys(cx, "ctrl-alt-right");
    wait!(190);
    selected_query(cx, second, "zzqx");
    target.click(54., 64.);
    wait!(190);
    selected_query(cx, id, "fugue42");
    target.click(690., 64.);
    wait!(190);
    selected_query(cx, second, "zzqx");
    target.send(WM_MOUSEMOVE, 640., 360., false);
    eprintln!("Both split Find fields restored their own queries. Terminal clicks and header clicks chose their respective input targets.");
    let (primary,secondary) = view.update_in(cx,|v,_,_|(
        v.find_bars[&id].bounds.get(),v.find_bars[&second].bounds.get()
    )).unwrap();
    let left=f32::from(primary.right());
    let right=f32::from(secondary.right());
    // Dragging from one Done button to the next cannot dismiss either bar.
    target.send(WM_LBUTTONDOWN,left-16.,y,true);
    wait!(95);
    target.send(WM_MOUSEMOVE,right-16.,y,true);
    target.send(WM_LBUTTONUP,right-16.,y,false);
    wait!(165);
    view.update_in(cx,|v,_,_|assert_eq!(v.find_bars.len(),2)).unwrap();
    target.click(left-38.,y);
    shot!("find-resume");
    check!("Match 2 of 4",true);
    selected_query(cx, id, "fugue42");
    keys(cx, "q");
    wait!(150);
    let left_count = view.update_in(cx, |v, _, _| {
        assert!(matches!(&v.overlay, ActiveOverlay::Find { pane, query } if *pane == id && query == "q"));
        v.find_bars[&id].count()
    }).unwrap();
    target.click(right-320.,y);
    wait!(150);
    keys(cx, "ctrl-z");
    wait!(200);
    view.update_in(cx, |v,_,_| {
        assert!(matches!(&v.overlay,ActiveOverlay::Find{pane,query} if *pane==second && query!="zzqx"));
        assert_eq!(v.find_bars[&id].count(), left_count);
    }).unwrap();
    keys(cx, "ctrl-y");
    wait!(210);
    target.click(left-16.,y);
    wait!(185);
    view.update_in(cx,|v,_,_|{
        assert!(!v.find_bars.contains_key(&id));
        assert!(matches!(&v.overlay,ActiveOverlay::Find{pane,query} if *pane==second && query=="zzqx"));
    }).unwrap();
    target.send(WM_MOUSEMOVE,630.,380.,false);
    drop(pointer_guard);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.find_bars[&second].count(), "No matches");
        let tab = v.active_session_mut().unwrap().active_tab_mut().unwrap();
        let PaneLayout::Split { ratio, .. } = &mut tab.layout else {
            panic!()
        };
        *ratio = 0.8;
        cx.notify();
    })
    .unwrap();
    wait!(360);
    shot!("find-narrow");
    view.update_in(cx, |v, _, _| {
        let b = v.find_bars[&second].bounds.get();
        assert!(b.size.width < px(300.) && b.size.width > px(140.), "{b:?}");
    })
    .unwrap();
    keys(cx, "escape");
    view.update_in(cx, |v, _, cx| {
        assert!(v.find_bars.is_empty() && matches!(v.overlay,ActiveOverlay::None));
        v.active_session_mut().unwrap().close_pane(second);
        cx.notify();
    })
    .unwrap();
    wait!(335);
    keys(cx, "ctrl-f f u g u e 4 2");
    wait!(220);
    check!("Match 1 of 4",false);
    terminal.write_input(b"1..180 | % { echo ('RowLine '+$_) }; echo ('Fugue'+(7*6)+' last')\r");
    for _ in 0..50 {
        wait!(95);
        if view
            .update_in(cx, |v, _, _| v.find_bars[&id].count() == "Match 1 of 5")
            .unwrap()
        {
            break;
        }
    }
    check!("Match 1 of 5", false);
    terminal.select_cells((0, 0), (4, 0));
    let copied = terminal.selected_text().unwrap();
    keys(cx, "shift-enter");
    shot!("find-scrollback");
    check!("Match 5 of 5", true);
    let top = || {
        terminal
            .snapshot_lines(FugueTheme::default_light(), Default::default())
            .0[0]
            .cells
            .iter()
            .map(|c| c.ch)
            .collect::<String>()
    };
    assert!(top().contains("Fugue42 entry 1"), "{}", top());
    keys(cx, "escape");
    shot!("find-scroll-closed");
    assert!(top().contains("Fugue42 entry 1"));
    assert_eq!(terminal.selected_text().unwrap(), copied);
    view.update_in(cx, |v, _, _| assert!(v.find_bars.is_empty()))
        .unwrap();
    *terminal.selection.lock().unwrap() = None;
    find_history::verify(view,cx).await;
    if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("find"|"1")) {
        find_agent::verify(view,cx).await;
    }
    if matches!(
        std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),
        Ok("history" | "1")
    ) {
        history_states(view, cx).await;
    }
    terminal.write_input(b"cls\r");
    wait!(160);
}

async fn history_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    let terminal = view
        .update_in(cx, |v, _, _| v.focused_pane().unwrap())
        .unwrap();
    let id = terminal.id;
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    tile_roundtrip::activate(target, cx).await;
    macro_rules! tracking {
        ($expected:expr) => {{
            view.update_in(cx, |v,_,_| assert_eq!(v.scroller.tracking(), $expected)).unwrap();
        }};
    }
    let range = terminal.history().range;
    let visible = terminal.history().visible;
    assert!(range > visible);
    target.send(WM_MOUSEMOVE, 520., 340., false);
    keys(cx, "ctrl-down");
    shot!("history-bottom");
    assert_eq!(terminal.history().offset, 0);
    target.send(WM_MOUSEMOVE, 1256., 687., false);
    shot!("history-hover");
    tile_roundtrip::leave_window(target);
    shot!("history-left-window");
    assert_eq!(terminal.history().offset,0);
    target.send(WM_MOUSEMOVE,1256.,687.,false);
    shot!("history-reentered");
    // Capture loss and button-up can be queued together before GPUI
    // runs the cancellation callback. Never apply that stale final delta.
    target.send(WM_LBUTTONDOWN,1266.,742.,true);
    wait!(110);
    tracking!(true);
    target.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
    target.send(WM_LBUTTONUP,810.,552.,false);
    wait!(110);
    tracking!(false);
    assert_eq!(terminal.history().offset, 0);
    // No intervening mouse move. The only delta arrives on mouse-up.
    target.send(WM_LBUTTONDOWN,1266.,742.,true);
    wait!(110);
    tracking!(true);
    target.send(WM_LBUTTONUP,810.,552.,false);
    target.send(WM_MOUSEMOVE,810.,552.,false);
    shot!("history-release");
    tracking!(false);
    let release_offset = terminal.history().offset;
    assert!(release_offset>0 && release_offset<range);
    keys(cx,"ctrl-down");
    wait!(120);
    target.send(WM_MOUSEMOVE,1266.,742.,false);
    target.send(WM_LBUTTONDOWN,1266.,742.,true);
    wait!(110);
    tracking!(true);
    keys(cx,"ctrl-f");
    wait!(160);
    tracking!(false);
    target.send(WM_MOUSEMOVE,800.,125.,true);
    target.send(WM_LBUTTONUP,800.,125.,false);
    shot!("history-interrupted");
    assert_eq!(terminal.history().offset,0);
    keys(cx,"escape");
    wait!(150);
    target.click(1266., 108.);
    shot!("history-page");
    let page = (visible - 1).min(range);
    assert_eq!(terminal.history().offset, page);
    keys(cx, "shift-pagedown");
    wait!(115);
    assert_eq!(terminal.history().offset, 0);
    target.send(WM_LBUTTONDOWN, 1266., 742., true);
    wait!(110);
    target.send(WM_MOUSEMOVE, 1266., 552., true);
    shot!("history-drag");
    let mid = terminal.history().offset;
    assert!(mid > 0 && mid < range, "drag {mid} of {range}");
    assert_eq!(mid,release_offset);
    target.send(WM_MOUSEMOVE, 800., 134., true);
    target.send(WM_LBUTTONUP, 800., 134., false);
    target.send(WM_MOUSEMOVE, 795., 135., false);
    shot!("history-top");
    assert_eq!(terminal.history().offset, range);
    keys(cx, "ctrl-end shift-pageup");
    wait!(170);
    assert_eq!(terminal.history().offset, page);
    terminal.select_cells((0, 0), (4, 0));
    let selection = terminal.selected_text().unwrap();
    keys(cx, "ctrl-home");
    assert_eq!(terminal.history().offset, range);
    assert_eq!(terminal.selected_text().unwrap(), selection);
    keys(cx, "ctrl-f r o w l i n e");
    wait!(260);
    keys(cx, "home right ctrl-up");
    shot!("history-find");
    // The 18 point sensor reaches above the reserved 50 point search inset.
    target.send(WM_MOUSEMOVE,1267.,106.,false);
    shot!("history-find-edge");
    target.send(WM_MOUSEMOVE,795.,135.,false);
    wait!(190);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 1..1);
        assert_eq!(v.find_bars[&id].search.total(), 181);
        assert_eq!(terminal.history().offset, range);
    })
    .unwrap();
    keys(cx, "escape ctrl-down");
    *terminal.selection.lock().unwrap() = None;
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleSmoothScrolling, w, cx);
        assert!(FuguePreferences::load().smooth_scrolling);
        assert_eq!(
            v.palette_rows("scroll page up", w, cx)[0].target,
            palette_results::Target::Command(AppCommand::ScrollPage(true))
        );
        assert_eq!(
            v.palette_rows("smooth scrolling", w, cx)[0].target,
            palette_results::Target::Command(AppCommand::ToggleSmoothScrolling)
        );
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    keys(cx, "shift-pageup");
    shot!("history-dark");
    fn wheel(target: LightTarget, delta: i16) {
        use windows_sys::Win32::{Foundation::POINT, UI::WindowsAndMessaging::WM_MOUSEWHEEL};
        unsafe {
            let mut pt = POINT {
                x: (540. * target.scale) as i32,
                y: (377. * target.scale) as i32,
            };
            assert_ne!(ClientToScreen(target.hwnd as _, &mut pt), 0);
            let pos = ((pt.y as isize & 65535) << 16) | (pt.x as isize & 65535);
            assert_ne!(
                PostMessageW(
                    target.hwnd as _,
                    WM_MOUSEWHEEL,
                    ((delta as u16) as usize) << 16,
                    pos
                ),
                0
            );
        }
    }
    keys(cx, "ctrl-down");
    wheel(target, 20);
    shot!("history-smooth");
    let h = terminal.history();
    assert!(h.fraction > 0. && h.fraction < 1., "{h:?}");
    view.update_in(cx, |v, _, _| {
        let m = *v.pane_metrics[&id].lock().unwrap();
        assert_eq!(m.fraction, h.fraction);
        assert_eq!(
            m.cell_at(m.origin_x, m.origin_y + (1.05 - h.fraction) * m.line_h)
                .1,
            1
        );
    })
    .unwrap();
    target.send(WM_MOUSEMOVE,1266.,742.,false);
    target.send(WM_LBUTTONDOWN,1266.,742.,true);
    wait!(120);
    tracking!(true);
    target.send(WM_LBUTTONUP,1266.,742.,false);
    wait!(160);
    tracking!(false);
    assert_eq!(terminal.history().fraction,h.fraction);
    keys(cx, "ctrl-f");
    wait!(180);
    assert_eq!(terminal.history().fraction, 0.);
    keys(cx, "escape ctrl-down");
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::ToggleSmoothScrolling, w, cx);
        v.prefs.dark_mode = false;
        v.active_session_mut()
            .unwrap()
            .split_focused(SplitAxis::Columns)
            .unwrap();
        cx.notify();
    })
    .unwrap();
    wait!(650);
    wheel(target, 120);
    shot!("history-split");
    assert!(terminal.history().offset > 0);
    let background_offset=terminal.history().offset;
    target.send(WM_MOUSEMOVE,630.,726.,false);
    target.send(WM_LBUTTONDOWN,630.,726.,true);
    wait!(120);
    tracking!(true);
    view.update_in(cx,|v,_,cx|{
        v.active_session_mut().unwrap().active_tab_mut().unwrap().focus(id);
        cx.notify()
    }).unwrap();
    wait!(170);
    tracking!(false);
    target.send(WM_MOUSEMOVE,620.,140.,true);
    target.send(WM_LBUTTONUP,620.,140.,false);
    wait!(140);
    assert_eq!(terminal.history().offset,background_offset);
    view.update_in(cx,|v,_,cx|{
        let tab=v.active_session_mut().unwrap().active_tab_mut().unwrap();
        let other=tab.pane_ids().into_iter().find(|p|*p!=id).unwrap();
        tab.focus(other);
        cx.notify()
    }).unwrap();
    wait!(150);
    view.update_in(cx, |v, _, cx| {
        let second = v.focused_pane().unwrap();
        assert_ne!(id, second.id);
        assert_eq!(second.history().offset, 0);
        v.active_session_mut().unwrap().close_pane(second.id);
        cx.notify();
    })
    .unwrap();
    wait!(290);
    keys(cx, "ctrl-down");
    wait!(120);
    target.send(WM_MOUSEMOVE,1266.,742.,false);
    target.send(WM_LBUTTONDOWN,1266.,742.,true);
    wait!(120);
    target.send(WM_MOUSEMOVE,1266.,552.,true);
    wait!(145);
    tracking!(true);
    let before=terminal.history();
    assert!(before.offset>0);
    terminal.fixture_output(b"\r\nAgent background update\r\nWorking\r\n");
    wait!(170);
    let after=terminal.history();
    assert!(after.range>before.range);
    target.send(WM_LBUTTONUP,1266.,552.,false);
    target.send(WM_MOUSEMOVE,480.,440.,false);
    shot!("history-pinned");
    assert_eq!(before.range-before.offset,after.range-after.offset);
    assert_eq!(terminal.history().offset,after.offset);
    keys(cx,"ctrl-down");
    terminal.fixture_output(b"\r\nAgent live again\r\n");
    shot!("history-following");
    assert_eq!(terminal.history().offset,0);
    assert!(terminal.snapshot_lines(FugueTheme::default_light(),Default::default()).0.iter()
        .any(|row| row.cells.iter().map(|c|c.ch).collect::<String>().contains("Agent live again")));
    eprintln!("History thumb: exit, re-entry, final delta, Find, focus, fractional click, pinned output and follow passed");
}
async fn scrolling_settings(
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
    let target = view
        .update_in(cx, |v, _, cx| {
            v.place_terminal_section("scrolling", 398.);
            cx.notify();
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }

    shot!("settings-scrolling");
    target.click(692., 442.);
    shot!("settings-scrolling-on");
    assert!(FuguePreferences::load().smooth_scrolling);
    target.click(694., 478.);
    shot!("settings-scrolling-options");
    target.click(625., 485.);
    shot!("settings-scrolling-64");
    assert_eq!(FuguePreferences::load().scrollback_mib, 64);
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    // A translated footer above this section may wrap onto a different number of lines.
    wait!(180);
    view.update_in(cx, |v, _, cx| {
        v.place_terminal_section("scrolling", 398.);
        cx.notify();
    })
    .unwrap();
    shot!("settings-scrolling-zh");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        v.prefs.scrollback_mib = 16;
        v.prefs.smooth_scrolling = false;
        v.prefs.save();
        v.font_ui.scroll.set_offset(gpui::point(px(0.), px(0.)));
        cx.notify();
    })
    .unwrap();
    wait!(210);
}

async fn session_switcher_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(230);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }
    macro_rules! check {
        ($q:expr,$i:expr) => {{
            view.update_in(cx, |v, _, cx| {
                let ActiveOverlay::SessionSwitcher {
                    query, selected, anchor, ..
                } = &v.overlay
                else {
                    panic!("Missing session picker for {}", $q)
                };
                let row = v.switcher_content(query, *selected, *anchor, cx).selected;
                assert_eq!((query.as_str(), row), ($q, $i));
            })
            .unwrap();
        }};
    }
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    check!("", 0);
    let (original, prefs, hosts, terminal, old_dir) = view
        .update_in(cx, |v, _, _| {
            let terminal = v.focused_pane().unwrap();
            let path = FuguePreferences::config_path().with_file_name("picker-cwd");
            std::fs::create_dir_all(&path).unwrap();
            let old_dir = std::mem::replace(
                &mut *terminal.cwd.lock().unwrap(),
                path.to_string_lossy().into_owned(),
            );
            (
                v.active_session,
                v.prefs.clone(),
                std::mem::take(&mut v.remote_hosts),
                terminal,
                old_dir,
            )
        })
        .unwrap();
    keys(cx, "ctrl-k");
    wait!(200);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None))
    })
    .unwrap();
    let title = |cx: &mut gpui::AsyncWindowContext| {
        view.update_in(cx, |v, _, _| v.close_anchors.frame(v.active_session).unwrap()).unwrap()
    };
    macro_rules! test_title {
        ($compact:expr) => {{
            let b = title(cx);
            let (l, r) = (f32::from(b.left()), f32::from(b.right()));
            let (top, bottom) = (f32::from(b.top()), f32::from(b.bottom()));
            assert!((bottom - top - 34.).abs() < 1.);
            let expected_left = if $compact { 81. } else { 85. };
            assert!((l - expected_left).abs() < 1., "session origin {l}");
            assert!(r - l <= if $compact { 156. } else { 158. });
            for x in [l + 1., r - 1.] {
                for y in [top + 6., bottom - 6.] {
                    target.expect_hit(x, y, true, cx).await;
                }
                target.expect_hit(x, top + 17., false, cx).await;
            }
            target.expect_hit(l + 1., bottom - 6., true, cx).await;
            wait!(860);
            view.update_in(cx, |v, _, _| assert_ne!(v.tips.visible(), Some(AppCommand::OpenSessionSwitcher))).unwrap();
            if !$compact { shot!("session-corner"); }
            cursor_roundtrip::move_caption(target, l + 1., bottom - 6., cx).await;
            target.expect_hit(l + 18., top + 17., false, cx).await;
            target.send(WM_LBUTTONDOWN, l + 18., top + 17., true);
            target.send(WM_MOUSEMOVE, r - 1., bottom - 6., true);
            target.send(WM_LBUTTONUP, r - 1., bottom - 6., false);
            wait!(150);
            view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::None))).unwrap();
        }};
    }
    test_title!(false);
    target.expect_hit(123., 22., false, cx).await;
    shot!("session-capsule");
    target.right_click(123., 22.);
    wait!(240);
    let menu_title = |cx: &mut gpui::AsyncWindowContext, expected: &str| {
        view.update_in(cx, |v, _, _| {
            let ActiveOverlay::TabMenu(m) = &v.overlay else { panic!("missing session title menu") };
            assert_eq!(m.selected_title(), Some(expected));
            assert_eq!(v.active_session, original);
        }).unwrap();
    };
    for (i, name) in [
        "New Tab", "Change Session…", "New Session", "Rename Session…",
        "Close Session", "New Window", "Close Window", "Customize View",
    ].into_iter().enumerate() {
        keys(cx, if i == 0 { "home" } else { "down" });
        menu_title(cx, name);
    }
    keys(cx, "right");
    menu_title(cx, "Change Theme…");
    shot!("session-title-customize");
    keys(cx, "left home down");
    menu_title(cx, "Change Session…");
    shot!("session-title-menu");
    keys(cx, "escape");
    wait!(220);
    target.control_click(123., 22.);
    wait!(220);
    keys(cx, "home down");
    menu_title(cx, "Change Session…");
    view.update_in(cx, |v, _, _| assert!(v.chrome_press.is_none())).unwrap();
    shot!("session-title-menu-control");
    keys(cx, "enter");
    wait!(250);
    check!("", 0);
    shot!("session-title-popup");
    keys(cx, "escape");
    wait!(220);
    target.click(123., 22.);
    wait!(250);
    check!("", 0);
    keys(cx, "r e g down");
    let original_name = view.update_in(cx, |v, _, cx| {
        cx.notify();
        std::mem::replace(&mut v.active_session_mut().unwrap().name, "regression workspace with a long name".into())
    }).unwrap();
    wait!(180);
    check!("reg", 1);
    shot!("session-title-wide");
    let wide = title(cx);
    assert!((f32::from(wide.size.width) - 157.).abs() < 1.);
    let check_anchor = |cx: &mut gpui::AsyncWindowContext| {
        let b = title(cx);
        view.update_in(cx, |v, _, _| {
            let ActiveOverlay::SessionSwitcher { anchor: Some((x, y)), .. } = v.overlay else { panic!("missing session popover") };
            assert_eq!(x, (f32::from(b.center().x) - 3.).floor().max(104.));
            assert_eq!(y, f32::from(b.bottom()) + 13.);
        }).unwrap();
    };
    check_anchor(cx);
    view.update_in(cx, |v, _, cx| {
        v.active_session_mut().unwrap().name = original_name;
        cx.notify();
    }).unwrap();
    wait!(190);
    assert!(title(cx).size.width < wide.size.width);
    check_anchor(cx);
    check!("reg", 1);
    eprintln!("Session capsule drag and live title resizing preserved query and selection");
    check!("reg", 1);
    shot!("session-create");
    target.send(WM_MOUSEMOVE, 115., 139., false);
    wait!(120);
    target.send(WM_LBUTTONDOWN, 115., 139., true);
    wait!(100);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_MBUTTONDOWN, WM_MBUTTONUP};
        for (msg, flags) in [(WM_MBUTTONDOWN, 17), (WM_MBUTTONUP, 1)] {
            assert_ne!(unsafe { PostMessageW(target.hwnd as _, msg, flags, target.position(115., 139.)) }, 0);
        }
    }
    shot!("session-create-held");
    view.update_in(cx, |v, w, _| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher {pressed: Some(_), ..}),
            "creation press lost before release at {:?}", w.mouse_position());
    }).unwrap();
    check!("reg", 1);
    target.send(WM_MOUSEMOVE, 118., 111., true);
    shot!("session-create-out");
    target.send(WM_LBUTTONUP, 118., 111., false);
    wait!(130);
    check!("reg", 1);
    keys(cx, "enter");
    let second = view
        .update_in(cx, |v, _, _| {
            let s = v.active_session().unwrap();
            assert_ne!(s.id, original);
            assert_eq!(s.name, "reg");
            assert_eq!(s.cwd, *terminal.cwd.lock().unwrap());
            *terminal.cwd.lock().unwrap() = old_dir;
            s.id
        })
        .unwrap();
    wait!(180);
    keys(cx, "ctrl-k");
    check!("", 1);
    shot!("session-current");
    keys(cx, "down");
    check!("", 0);
    keys(cx, "up");
    check!("", 1);
    // The pointer is still where the creation press was canceled. A synthetic
    // stationary move must not overwrite the keyboard selection.
    target.send(WM_MOUSEMOVE, 118., 111., false);
    wait!(120);
    check!("", 1);
    target.send(WM_MOUSEMOVE, 114., 111., false);
    wait!(120);
    check!("", 0);
    target.send(WM_MOUSEMOVE, 120., 174., false);
    shot!("session-hover");
    check!("", 0);
    target.send(WM_LBUTTONDOWN, 120., 174., true);
    shot!("session-new-held");
    // Simulate a transient directory entry moving the pressed footer, then leaving
    // it under the same stationary pointer. No additional PTY is needed.
    let before_refresh = view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher { pressed: Some(_), .. }));
        let count = v.sessions.len();
        let mut item = v.active_session().unwrap().clone();
        item.id = Uuid::new_v4();
        item.name = "Temporary".into();
        item.panes.clear();
        item.tabs.clear();
        v.sessions.push(item);
        cx.notify();
        count
    }).unwrap();
    shot!("session-new-moved");
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher { pressed: None, .. }));
        assert_eq!(v.sessions.pop().unwrap().name, "Temporary");
        cx.notify();
    }).unwrap();
    shot!("session-new-return");
    target.send(WM_LBUTTONUP, 120., 174., false);
    wait!(130);
    check!("", 0);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.sessions.len(), before_refresh);
        assert_eq!(v.active_session, second);
    }).unwrap();
    eprintln!("Session footer stayed cancelled after a directory insertion and removal");
    target.send(WM_LBUTTONDOWN, 120., 174., true);
    target.send(WM_MOUSEMOVE, 115., 139., true);
    target.send(WM_LBUTTONUP, 115., 139., false);
    wait!(130);
    check!("", 0);
    keys(cx, "ctrl-1");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.active_session, original);
        let remote = v.sessions.iter_mut().find(|s| s.id == second).unwrap();
        remote.name = "Build on the staging cluster 42".into();
        remote.remote_host_name = Some("Studio".into());
        let addr = "https://studio.example.org";
        v.remote_hosts.push(RemoteHostRuntime {
            record: RemoteHostRecord {
                id: Uuid::new_v4(),
                label: "Studio".into(),
                address: addr.into(),
                kind: ParsedRemoteAddress::parse(addr).unwrap().kind,
                token: None,
            },
            status: RemoteHostStatus::Disconnected("Offline".into()),
            client: None,
        });
        cx.notify();
    })
    .unwrap();
    wait!(230);
    keys(cx, "ctrl-k");
    shot!("session-host");
    target.send(WM_MOUSEMOVE, 110., 202., false);
    target.send(WM_LBUTTONDOWN, 110., 202., true);
    shot!("session-host-held");
    target.send(WM_MOUSEMOVE, 120., 174., true);
    target.send(WM_LBUTTONUP, 120., 174., false);
    wait!(120);
    check!("", 0);
    keys(cx, "s t u");
    shot!("session-host-filter");
    check!("stu", 0);
    keys(cx, "enter");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.active_session, second);
        v.prefs.tab_style = TabStyle::Left;
        v.prefs.sidebar_visible = true;
        cx.notify();
    })
    .unwrap();
    wait!(250);
    keys(cx, "ctrl-k");
    check!("", 1);
    shot!("session-sidebar-left");
    target.send(WM_LBUTTONDOWN, 606., 176., true);
    shot!("session-sidebar-held");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher {pressed: Some(_), ..}));
    }).unwrap();
    // A directory refresh may move the current session while the picker
    // is visible. The untouched selection must stay on the checkmark.
    let remote_name = view.update_in(cx, |v, _, cx| {
        v.sessions.swap(0, 1);
        assert_eq!(v.sessions[0].id, second);
        cx.notify();
        std::mem::replace(&mut v.sessions[0].name, "Café".into())
    }).unwrap();
    shot!("session-reordered");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::SessionSwitcher {pressed: None, ..}));
    }).unwrap();
    target.send(WM_LBUTTONUP, 606., 176., false);
    wait!(120);
    check!("", 0);
    eprintln!("Session picker primary presses, middle release, drag cancellation and reordered directory passed");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "CAFE\u{301}", w, cx)).unwrap();
    keys(cx, "down");
    check!("CAFE\u{301}", 0);
    shot!("session-equivalent");
    keys(cx, "enter");
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, second);
        assert_eq!(v.sessions.len(), 2);
        v.sessions[0].name = remote_name;
        v.sessions.swap(0, 1);
        cx.notify();
    }).unwrap();
    wait!(220);
    keys(cx, "ctrl-k");
    wait!(200);
    check!("", 1);
    keys(cx, "up");
    shot!("session-sidebar-up");
    keys(cx, "b u i l d");
    check!("build", 0);
    keys(cx, "escape");
    check!("", 1);
    // Wait for the unfiltered rows to be painted before clicking the first one.
    wait!(170);
    target.click(618., 151.);
    wait!(220);
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, original);
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.prefs.tab_style = TabStyle::Right;
        cx.notify();
    })
    .unwrap();
    wait!(220);
    keys(cx, "ctrl-k");
    shot!("session-sidebar-right-zh");
    view.update_in(cx, |v, w, cx| {
        v.replace_and_mark_text_in_range(None, "构建", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
    })
    .unwrap();
    keys(cx, "down enter");
    check!("", 0);
    view.update_in(cx, |v,w,cx| assert_eq!(v.marked_text_range(w,cx),Some(0..2))).unwrap();
    shot!("session-ime");
    view.update_in(cx, |v, w, cx| v.replace_text_in_range(None, "构建", w, cx))
        .unwrap();
    shot!("session-create-zh");
    check!("构建", 0);
    keys(cx, "ctrl-a");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..2);
        v.replace_text_in_range(None, &"a".repeat(129), w, cx);
    })
    .unwrap();
    keys(cx, "enter");
    check!("a".repeat(129).as_str(), 0);
    shot!("session-invalid");
    keys(cx, "escape");
    // 2 session rows + 2 fixed footer actions.
    wait!(170);
    target.click(588., 242.);
    wait!(210);
    view.update_in(cx, |v, _, cx| {
        assert!(
            matches!(&v.overlay,ActiveOverlay::Hosts(p) if p.kind==host_palette::Kind::Session)
        );
        v.overlay = ActiveOverlay::None;
        v.prefs = prefs;
        v.remote_hosts = hosts;
        let mut session = v.sessions.pop().unwrap();
        assert_eq!(session.id, second);
        session.detach_all();
        cx.notify();
    })
    .unwrap();
    wait!(230);
    keys(cx, "ctrl-shift-p enter");
    wait!(210);
    check!("", 0);
    target.click(560., 340.);
    wait!(220);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, original);
    })
    .unwrap();
    let (style, bindings, count) = view
        .update_in(cx, |v, _, cx| {
            let style = v.prefs.pane_style;
            let bindings = v.prefs.shortcuts.clone();
            let count = v.sessions.len();
            v.prefs.pane_style = PaneStyle::Compact;
            let bind = *crate::shortcuts::ACTIONS
                .iter()
                .find(|a| a.command == AppCommand::NewSession)
                .unwrap();
            v.prefs.shortcuts =
                bindings.edited(bind, crate::shortcuts::Edit::Bind(Some(0), "alt-n".into()));
            cx.notify();
            (style, bindings, count)
        })
        .unwrap();
    wait!(220);
    test_title!(true);
    target.expect_hit(123., 19., false, cx).await;
    shot!("session-capsule-compact");
    let before = view.update_in(cx, |v, _, cx| {
        cx.notify();
        std::mem::replace(&mut v.prefs.language, Language::SimplifiedChinese)
    }).unwrap();
    wait!(160);
    target.right_click(123., 19.);
    wait!(230);
    keys(cx, "home down down down");
    menu_title(cx, "重命名会话…");
    shot!("session-title-menu-zh");
    keys(cx, "escape");
    view.update_in(cx, |v, _, cx| {
        v.prefs.language = before;
        cx.notify();
    }).unwrap();
    wait!(180);
    keys(cx, "ctrl-k");
    shot!("session-compact");
    check_anchor(cx);
    eprintln!("Compact capsule excluded all four corners and preserved normal button activation");
    target.click(111., 144.);
    wait!(250);
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.sessions.len(), count + 1);
        let mut created = v.sessions.pop().unwrap();
        assert_eq!(v.active_session, created.id);
        created.detach_all();
        v.active_session = original;
        v.prefs.pane_style = style;
        v.prefs.shortcuts = bindings;
        // Fill the list without launching 16 additional shells or connecting hosts.
        let mut item = v.active_session().unwrap().clone();
        item.panes.clear();
        item.tabs.clear();
        for i in 1..=16 {
            item.id = Uuid::new_v4();
            item.name = format!("Lab {i:02}");
            v.sessions.push(item.clone());
        }
        cx.notify();
    })
    .unwrap();
    wait!(220);
    keys(cx, "ctrl-k");
    wait!(180);
    keys(cx, "up");
    shot!("session-list-bottom");
    view.update_in(cx,|v,_,_|{
        assert!(matches!(v.overlay,ActiveOverlay::SessionSwitcher{selected:Some(selected),..} if selected+1==v.sessions.len()));
        assert!(v.menu_scroll.offset().y < px(-100.));
    }).unwrap();
    // Retain the last scrolled rows during fade-out, then reverse the
    // transition with an independently scrolled, freshly opened list.
    view.update_in(cx, |v, _, _| {
        v.palette_transition.fixture_close_at = Some(Duration::from_millis(30));
    }).unwrap();
    keys(cx, "escape");
    shot!("session-list-fading");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!((0.65..0.72).contains(&v.palette_transition.progress()));
        v.palette_transition.fixture_close_at = None;
    }).unwrap();
    keys(cx, "ctrl-k");
    shot!("session-list-reopened");
    check!("", 0);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.palette_transition.progress(), 1.);
        assert!(v.menu_scroll.offset().y >= px(-4.));
    }).unwrap();
    eprintln!("Session list closed at 30 ms and reopened at the first row");
    // A pending scroll from the previous list must not carry over to a new query.
    view.update_in(cx, |v, w, cx| {
        v.menu_scroll.scroll_to_bottom();
        v.replace_text_in_range(None, "lab", w, cx);
    }).unwrap();
    shot!("session-list-filtered");
    check!("lab", 0);
    view.update_in(cx, |v, _, _| assert_eq!(v.menu_scroll.offset().y, px(0.))).unwrap();
    keys(cx, "escape");
    wait!(180);
    check!("", 0);
    eprintln!("Session filter ignored a queued end jump and selected the first match");
    keys(cx, "up");
    wait!(180);
    keys(cx, "down");
    shot!("session-list-top");
    check!("", 0);
    view.update_in(cx, |v, _, _| assert!(v.menu_scroll.offset().y >= px(-4.)))
        .unwrap();
    // Reopen with an implicit selection, then move its row out of view.
    keys(cx, "escape");
    wait!(200);
    keys(cx, "ctrl-k");
    wait!(200);
    view.update_in(cx, |v, _, cx| {
        v.sessions.rotate_left(1);
        cx.notify();
    }).unwrap();
    shot!("session-list-follow");
    check!("", 16);
    view.update_in(cx, |v, _, _| assert!(v.menu_scroll.offset().y < px(-100.))).unwrap();
    keys(cx, "enter");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.active_session, original);
        v.sessions.rotate_right(1);
        cx.notify();
    }).unwrap();
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        v.sessions.truncate(count);
        cx.notify();
    })
    .unwrap();
    eprintln!("Session picker: title hit, toggle, hover, wrap, cwd, remote filter, both sidebars, Chinese IME, validation, host footer and outside click verified");
}

async fn palette_states(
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
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|win, cx| win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let target = cx
        .update(|w, _| {
            w.activate_window();
            LightTarget::new(w)
        })
        .unwrap();
    macro_rules! shot {
        ($name:expr) => {{
            wait!(250);
            let handle = target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }
    wait!(220);
    target.send(WM_MOUSEMOVE, 560., 181., false);
    wait!(120);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(
            v.overlay,
            ActiveOverlay::CommandPalette { selected: 1, .. }
        ))
    })
    .unwrap();
    // End the synthetic hover at the actual stationary cursor before scrolling.
    // Windows can re-send it when the cursor shape changes.
    let mut point = windows_sys::Win32::Foundation::POINT { x: 0, y: 0 };
    unsafe {
        assert_ne!(
            windows_sys::Win32::UI::WindowsAndMessaging::GetCursorPos(&mut point),
            0
        );
        assert_ne!(ScreenToClient(target.hwnd as _, &mut point), 0);
    }
    target.send(
        WM_MOUSEMOVE,
        point.x as f32 / target.scale,
        point.y as f32 / target.scale,
        false,
    );
    wait!(90);
    let start = view
        .update_in(cx, |v, _, _| {
            let ActiveOverlay::CommandPalette { selected, .. } = v.overlay else {
                panic!()
            };
            selected
        })
        .unwrap();
    keys(cx, &"up ".repeat(start + 1));
    shot!("palette-last");
    view.update_in(cx, |v, w, cx| {
        let ActiveOverlay::CommandPalette { selected, .. } = v.overlay else {
            panic!()
        };
        assert_eq!(selected + 1, v.palette_rows("", w, cx).len());
        assert!(v.menu_scroll.offset().y < px(-500.));
    })
    .unwrap();
    keys(cx, "down");
    wait!(180);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(
            v.overlay,
            ActiveOverlay::CommandPalette { selected: 0, .. }
        ));
        assert!(v.menu_scroll.offset().y >= px(-4.));
    })
    .unwrap();
    keys(cx, "c h a n g x home right ctrl-end backspace e");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(&v.overlay,ActiveOverlay::CommandPalette{query,..} if query=="change"))
    })
    .unwrap();
    wait!(140);
    target.send(WM_LBUTTONDOWN, 517., 112., true);
    target.send(WM_MOUSEMOVE, 591., 112., true);
    target.send(WM_LBUTTONUP, 591., 112., false);
    wait!(130);
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..6)
    })
    .unwrap();
    keys(cx, "right ctrl-a");
    shot!("palette-text-selection");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..6);
        v.replace_and_mark_text_in_range(None, "窗格", Some(2..2), w, cx);
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        assert_eq!(
            v.text_for_range(0..2, &mut None, w, cx).as_deref(),
            Some("窗格")
        );
        assert!(
            v.bounds_for_range(0..2, Default::default(), w, cx)
                .unwrap()
                .origin
                .x
                > px(480.)
        );
    })
    .unwrap();
    shot!("palette-text-ime");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "窗格", w, cx);
        assert_eq!(v.marked_text_range(w, cx), None);
        assert!(matches!(&v.overlay,ActiveOverlay::CommandPalette{query,..} if query=="窗格"));
    })
    .unwrap();
    keys(cx, "ctrl-z");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(&v.overlay,ActiveOverlay::CommandPalette{query,..} if query=="change"))
    })
    .unwrap();
    keys(cx, "escape");
    wait!(150);
    let (session, original_name, original_label, next, first, second) = view
        .update_in(cx, |v, _, cx| {
            let s = v.active_session_mut().unwrap();
            let old = std::mem::replace(&mut s.name, "Quasar Lab".into());
            let label = s
                .tabs
                .iter_mut()
                .find(|t| t.id == s.selected_tab)
                .unwrap()
                .label
                .replace("Quasar Notes".into());
            let id = s.id;
            let mut b = SessionModel::new_local("Quasar Build".into(), None).unwrap();
            b.new_tab().unwrap();
            b.collapsed = true;
            for t in &mut b.tabs {
                t.label = Some("Quasar Log".into());
            }
            let ids = (id, old, label, b.id, b.tabs[0].id, b.tabs[1].id);
            v.sessions.push(b);
            v.insert_committed_text("QUASAR");
            cx.notify();
            ids
        })
        .unwrap();
    shot!("palette-destinations");
    view.update_in(cx, |v, w, cx| {
        let rows = v.palette_rows("QUASAR", w, cx);
        assert_eq!(rows.len(), 5);
        assert_eq!(rows[0].section, Some("Sessions"));
        assert_eq!(rows[2].section, Some("Tabs"));
        assert_eq!(
            rows[4].target,
            palette_results::Target::Session(next, Some(second))
        );
    })
    .unwrap();
    keys(cx, "ctrl-enter up");
    shot!("palette-destination-last");
    keys(cx, "up enter");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, next);
        assert_eq!(v.active_session().unwrap().selected_tab, first);
        assert!(!v.active_session().unwrap().collapsed);
    })
    .unwrap();
    keys(cx, "ctrl-2");
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.active_session().unwrap().selected_tab, second);
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        cx.notify();
    })
    .unwrap();
    keys(cx, "ctrl-shift-p q u a s a r");
    shot!("palette-destinations-zh");
    target.click(580., 170.);
    wait!(240);
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert_eq!(v.active_session, session);
        let mut b = v.sessions.pop().unwrap();
        assert_eq!(b.id, next);
        b.detach_all();
        let s = v.active_session_mut().unwrap();
        s.name = original_name;
        s.tabs
            .iter_mut()
            .find(|t| t.id == s.selected_tab)
            .unwrap()
            .label = original_label;
        v.prefs.language = Language::English;
        v.prefs.dark_mode = false;
        cx.notify();
    })
    .unwrap();
    keys(cx, "ctrl-shift-p p a n e");
    shot!("palette-grouped");
    view.update_in(cx, |v, w, cx| {
        let rows = v.palette_rows("pane", w, cx);
        assert!(rows.iter().any(|r| r.section == Some("Pane")));
        assert!(rows.iter().any(|r| r.section == Some("Commands")));
    })
    .unwrap();
    keys(cx, "escape");
    wait!(150);
    target.click(357., 200.);
    wait!(180);
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None))
    })
    .unwrap();
    let motion = view
        .update_in(cx, |v, _, _| {
            std::mem::replace(&mut v.prefs.motion, Motion::Off)
        })
        .unwrap();
    keys(cx, "ctrl-shift-p");
    wait!(100);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.palette_transition.progress(), 1.)
    })
    .unwrap();
    keys(cx, "escape");
    wait!(100);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.palette_transition.progress(), 0.);
        v.prefs.motion = motion;
    })
    .unwrap();
    keys(cx, "ctrl-shift-p");
    wait!(220);
    eprintln!("Palette: hover, wrapped scrolling, editing, IME, grouped results, duplicate destinations, tab shortcuts and mouse selection verified");
}

async fn app_menu_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use AppCommand::*;
    use AppMenuCategory as Cat;
    fn keys(cx: &mut gpui::AsyncWindowContext, sequence: &str) {
        for key in sequence.split_whitespace() {
            cx.update(|win, cx| {
                win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
            })
            .unwrap();
        }
    }
    let target = cx.update(|win, _| LightTarget::new(win)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    let handle = target.hwnd;
    for (name, seq, expected, selection) in [
        (
            "app-menu-fugue",
            "f10 down down down",
            Cat::Fugue,
            OpenSettings,
        ),
        ("app-menu-file", "right end", Cat::File, CloseWindow),
        ("app-menu-edit", "right end up", Cat::Edit, InsertPath),
        (
            "app-menu-view",
            "right down down",
            Cat::View,
            RefreshSessions,
        ),
        ("app-menu-pane", "down right", Cat::Pane, SplitLeft),
        ("app-menu-window", "left home right down down down down down down down", Cat::Window, CopyDebugInfo),
        ("app-menu-zh", "home", Cat::Window, MinimizeWindow),
        ("app-menu-dark", "down", Cat::Window, ZoomWindow),
        (
            "app-menu-fullscreen",
            "f10 left left",
            Cat::Window,
            OpenDiagnostics,
        ),
        (
            "app-menu-exit",
            "left end",
            Cat::View,
            ToggleFullScreen,
        ),
    ] {
        if name == "app-menu-fullscreen" {
            keys(cx, "left end enter");
            cx.background_executor()
                .timer(Duration::from_millis(500))
                .await;
            cx.update(|win, _| assert!(win.is_fullscreen())).unwrap();
        }
        view.update_in(cx, |v, _, cx| {
            v.prefs.language = if name == "app-menu-zh" {
                Language::SimplifiedChinese
            } else {
                Language::English
            };
            v.prefs.dark_mode = name == "app-menu-dark";
            cx.notify();
        })
        .unwrap();
        keys(cx, seq);
        cx.background_executor()
            .timer(Duration::from_millis(240))
            .await;
        view.update_in(cx, |v, win, _| {
            let ActiveOverlay::AppMenu(cat, Some(row)) = v.overlay else {
                panic!("Missing selection in {name}")
            };
            assert_eq!(cat, expected, "{name}");
            let items = v.menu_items(cat, win);
            assert_eq!(items[row].command, Some(selection), "{name}");
            if name == "app-menu-view" {
                assert_eq!(v.prefs.tab_style, TabStyle::Above);
                for command in [ToggleSidebar, FocusTabFilter] {
                    assert!(!items.iter().find(|i| i.command == Some(command)).unwrap().enabled);
                }
                let activity = items.iter().position(|i| i.command == Some(ToggleActivity)).unwrap();
                let last = items.iter().position(|i| i.command == Some(ToggleFullScreen)).unwrap();
                assert_eq!(AppMenuItemSpec::navigate(&items, Some(last), false), Some(activity));
            } else if name == "app-menu-pane" {
                assert_eq!(items.len(), 23);
                assert_eq!(items.iter().filter(|item| item.title.is_empty()).count(), 3);
                for cmd in [MinimizeFloating, MinimizeAllFloating, ZoomPane, MovePane(Direction::Left)] {
                    assert!(!items.iter().find(|item| item.command == Some(cmd)).unwrap().enabled);
                }
            } else if name == "app-menu-fullscreen" {
                assert!(items[..2]
                    .iter()
                    .all(|item| item.command.is_some() && !item.enabled));
            } else if name == "app-menu-exit" {
                assert_eq!(items[row].title, "Exit Full Screen");
            }
        })
        .unwrap();
        cx.background_executor()
            .spawn(async move { capture(handle, name) })
            .await;
    }
    keys(cx, "enter");
    cx.background_executor()
        .timer(Duration::from_millis(500))
        .await;
    keys(cx, "f10 left left escape");
    view.update_in(cx, |v, w, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!(!w.is_fullscreen());
    })
    .unwrap();
    keys(cx, "f10 left left");
    cx.background_executor()
        .timer(Duration::from_millis(180))
        .await;
    // With one tab, Previous/Next still restore a zoomed split. Moving
    // the tab has no destination and must leave the menu open.
    view.update_in(cx, |v, w, _| {
        let items = v.menu_items(Cat::Window, w);
        let enabled = |cmd| items.iter().find(|item| item.command == Some(cmd)).unwrap().enabled;
        assert!(enabled(PreviousTab) && enabled(NextTab));
        assert!(!enabled(MoveTab(-1)) && !enabled(MoveTab(1)));
    }).unwrap();
    target.click(101., 408.); // Move Tab Backward.
    cx.background_executor()
        .timer(Duration::from_millis(150))
        .await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::AppMenu(Cat::Window, _)))
    })
    .unwrap();
    for maximized in [true, false] {
        target.click(100., 127.); // Window > Zoom.
        cx.background_executor()
            .timer(Duration::from_millis(550))
            .await;
        view.update_in(cx, |v, w, _| {
            assert!(matches!(v.overlay, ActiveOverlay::None));
            assert_eq!(w.is_maximized(), maximized);
        })
        .unwrap();
        keys(cx, "f10 left left");
        cx.background_executor()
            .timer(Duration::from_millis(200))
            .await;
    }
    target.click(560., 229.);
    cx.background_executor()
        .timer(Duration::from_millis(180))
        .await;
    view.update_in(cx, |v, _, _| {
        assert!(matches!(v.overlay, ActiveOverlay::None))
    })
    .unwrap();
    tile_roundtrip::help_menu(view, cx, target).await;
    tile_roundtrip::view_menu(view,cx,target).await;
    tile_roundtrip::file_menu(view,cx,target).await;
    tile_roundtrip::find_menu(view,cx,target).await;
    if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("traffic"|"window-menus"|"view-menus"|"agents-window"|"1"|"window-list")) {
        tile_roundtrip::window_list(view,cx,target).await;
    }
    eprintln!("F10 menus: category navigation, separators, disabled rows, Enter, Escape and outside click verified");
}

async fn settings_switch_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    target: LightTarget,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    let handle = target.hwnd;
    macro_rules! check {
        ($name:literal, $fill:expr) => {{
            cx.background_executor().timer(Duration::from_millis(390)).await;
            view.update_in(cx, |v, _, _| {
                assert!(v.prefs.tint_with_theme, "unrelated tint changed at {}", $name);
                assert_eq!(v.prefs.fill_tabs, $fill, "{}", $name);
            }).unwrap();
            cx.background_executor().spawn(async move { capture(handle, $name) }).await;
        }};
    }
    tile_roundtrip::activate(target, cx).await;
    target.expect_hit(692., 376., false, cx).await;
    // The transparent corner of the 36 by 16 track is outside its capsule.
    target.click(675., 370.);
    check!("switch-corner", false);
    target.send(WM_MOUSEMOVE, 692., 376., false);
    target.send(WM_LBUTTONDOWN, 692., 376., true);
    target.send(WM_RBUTTONDOWN, 692., 376., true);
    target.send(WM_RBUTTONUP, 692., 376., true);
    check!("switch-held", false);
    target.send(WM_MOUSEMOVE, 692., 235., true);
    check!("switch-away", false);
    target.send(WM_MOUSEMOVE, 692., 376., true);
    check!("switch-return", false);
    target.send(WM_LBUTTONUP, 692., 376., false);
    check!("switch-on", true);
    assert!(FuguePreferences::load().fill_tabs);
    target.send(WM_LBUTTONDOWN, 692., 376., true);
    check!("switch-on-held", true);
    target.send(WM_MOUSEMOVE, 692., 235., true);
    target.send(WM_LBUTTONUP, 692., 235., false);
    check!("switch-cancel", true);
    // Send down and up together, without an intervening render.
    target.click(692., 376.);
    check!("switch-restored", false);
    assert!(!FuguePreferences::load().fill_tabs);
    target.send(WM_MOUSEMOVE, 105., 26., false);
    eprintln!("Settings switches passed capsule corners, mixed mouse buttons, drag out, reentry, cross-control cancellation and same-frame release");
}

async fn appearance_card_states(
    name: &str,
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_RBUTTONDOWN, WM_RBUTTONUP};
    let (settings, main, original) = view.update_in(cx, |v, w, _| {
        (v.settings_window.unwrap(), LightTarget::new(w), v.prefs.clone())
    }).unwrap();
    let t = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    tile_roundtrip::activate(t, cx).await;
    macro_rules! wait {
        () => { cx.background_executor().timer(Duration::from_millis(210)).await };
    }
    macro_rules! shot {
        ($label:literal) => {{
            wait!();
            cx.background_executor().spawn(async move { capture(t.hwnd, $label) }).await;
        }};
    }
    macro_rules! inspect {
        ($f:expr) => { view.update_in(cx, |v, _, _| ($f)(v)).unwrap() };
    }
    if name == "settings-interface" {
        let dark = |v: &FugueWorkspace| v.prefs.dark_mode;
        assert!(!inspect!(dark));
        t.send(WM_MOUSEMOVE,465.,152.,false);
        t.send(WM_LBUTTONDOWN,465.,152.,true);
        shot!("settings-card-held");
        t.send(WM_MOUSEMOVE,374.,152.,true);
        shot!("settings-card-out");
        t.send(WM_MOUSEMOVE,465.,152.,true);
        shot!("settings-card-reenter");
        t.send(WM_LBUTTONUP,374.,152.,false);
        wait!();
        assert!(!inspect!(dark));
        t.send(WM_LBUTTONDOWN,465.,152.,true);
        wait!();
        tile_roundtrip::activate(main,cx).await;
        tile_roundtrip::activate(t,cx).await;
        t.send(WM_LBUTTONUP,465.,152.,false);
        wait!();
        assert!(!inspect!(dark), "deactivated card must cancel");
        t.click(465.,152.);
        wait!();
        assert!(inspect!(dark));
        t.click(374.,152.);
        shot!("settings-card-quick");
        assert!(!inspect!(dark));
        assert!(!FuguePreferences::load().dark_mode);
    } else if name == "settings-interface-icon" {
        use crate::app_icon::Choice;
        t.send(WM_LBUTTONDOWN,532.,117.,true);
        shot!("settings-card-icon-held");
        t.send(WM_LBUTTONUP,650.,117.,false);
        wait!();
        assert_eq!(inspect!(|v:&FugueWorkspace| v.prefs.app_icon),original.app_icon);
        t.click(532.,117.);
        wait!();
        assert_eq!(FuguePreferences::load().app_icon,Choice::Bright);
        t.click(355.,117.);
        wait!();
        assert_eq!(FuguePreferences::load().app_icon,Choice::Dynamic);
    } else {
        let theme = |v: &FugueWorkspace| v.prefs.light_theme_id.clone();
        let popover = |cx: &mut gpui::AsyncWindowContext| {
            view.update_in(cx,|v,_,cx|v.theme_popover(cx).is_some()).unwrap()
        };
        t.send(WM_LBUTTONDOWN,544.,160.,true);
        shot!("settings-card-theme-held");
        t.send(WM_LBUTTONUP,424.,160.,false);
        wait!();
        assert_eq!(inspect!(theme),original.light_theme_id);
        t.click(544.,160.);
        wait!();
        let picked=inspect!(theme);
        assert_ne!(picked,original.light_theme_id);
        assert_eq!(FuguePreferences::load().light_theme_id,picked);
        // A secondary press over a pending primary must not choose the
        // second card when either button is released.
        // With the new selection centered, the preceding card center is
        // one 120-point stride to its left (421 falls in the gutter).
        let previous = 357.;
        t.send(WM_LBUTTONDOWN,previous,160.,true);
        t.send(WM_RBUTTONDOWN,previous,160.,false);
        t.send(WM_RBUTTONUP,previous,160.,false);
        t.send(WM_LBUTTONUP,previous,160.,false);
        shot!("settings-card-context");
        assert_eq!(inspect!(theme),picked);
        assert!(popover(cx));
        let key = |cx: &mut gpui::AsyncWindowContext, chord: &str| {
            gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
            }).unwrap();
        };
        key(cx, "down");
        key(cx, "ctrl-w");
        shot!("settings-card-context-selected");
        assert!(inspect!(|v: &FugueWorkspace| v.themes.menu_visible()));
        assert_eq!(inspect!(theme), picked);
        t.click(571.,72.);
        wait!();
        assert!(!popover(cx));
        // Capture cancellation must beat the release, including when the
        // pointer is still inside the highlighted menu row.
        t.right_click(previous, 160.);
        wait!();
        t.left_down(410., 178.);
        wait!();
        assert!(inspect!(|v: &FugueWorkspace| v.themes.menu_visible() && !v.settings_sheet_visible()));
        t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
        t.left_up(410., 178.);
        wait!();
        assert!(!popover(cx));
        t.right_click(previous, 160.);
        wait!();
        key(cx, "down");
        key(cx, "enter");
        wait!();
        assert!(inspect!(|v: &FugueWorkspace| v.settings_sheet_visible() && !v.themes.menu_visible()));
        key(cx, "escape");
        wait!();
        // No intervening frame or move between opening and releasing.
        t.send(WM_MOUSEMOVE, previous, 160., false);
        t.send(WM_RBUTTONDOWN, previous, 160., false);
        t.send(WM_RBUTTONUP, 410., 178., false);
        wait!();
        assert!(inspect!(|v: &FugueWorkspace| v.settings_sheet_visible()));
        key(cx, "escape");
        wait!();
        assert_eq!(inspect!(theme), picked);
        t.click(683.,72.);
        wait!();
        assert!(popover(cx), "New Light Theme editor");
        gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| { w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(),cx); }).unwrap();
        wait!();
        assert!(!popover(cx));
        t.send(WM_MOUSEMOVE, 544., 160., false);
        wait!();
        let (x, y, _, _) = inspect!(|v: &FugueWorkspace| v.theme_thumb(false));
        t.left_down(x, y);
        t.send(WM_MOUSEMOVE, 732., y + 40., true);
        shot!("settings-card-theme-grip");
        let (_, _, offset, held) = inspect!(|v: &FugueWorkspace| v.theme_thumb(false));
        assert!(held && offset == 1.);
        t.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
        t.left_up(145., y);
        t.send(WM_MOUSEMOVE, 620., 26., false);
        wait!();
        shot!("settings-card-theme-end");
        let (_, _, offset, held) = inspect!(|v: &FugueWorkspace| v.theme_thumb(false));
        assert!(!held && offset == 1.);
        let edge = inspect!(|v: &FugueWorkspace| v.settings_split.sidebar());
        let before = inspect!(|v: &FugueWorkspace| v.light_theme_offset());
        t.left_down(edge, 184.);
        t.left_up(edge + 24., 184.);
        wait!();
        let wider = inspect!(|v: &FugueWorkspace| v.settings_split.sidebar());
        assert!((wider - edge - 24.).abs() < 1.);
        assert_eq!(inspect!(|v: &FugueWorkspace| v.light_theme_offset()), before);
        t.left_down(wider, 184.);
        t.left_up(edge, 184.);
        wait!();
        assert_eq!(inspect!(theme), picked);
    }
    view.update_in(cx, |v, _, cx| {
        v.prefs = original;
        v.prefs.save();
        cx.notify();
    }).unwrap();
    t.send(WM_MOUSEMOVE, 620.,26.,false);
    wait!();
    println!("Appearance controls verified {name}");
}

async fn notification_settings_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (settings, initial, language, dark) = view.update_in(cx, |v, _, _| {
        assert_eq!(v.settings_page, SettingsTab::Notifications);
        (v.settings_window.unwrap(), v.prefs.notifications.clone(), v.prefs.language, v.prefs.dark_mode)
    }).unwrap();
    let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    tile_roundtrip::activate(target, cx).await;
    let handle = target.hwnd;
    macro_rules! wait {
        ($ms:expr) => { cx.background_executor().timer(Duration::from_millis($ms)).await };
    }
    macro_rules! shot {
        ($name:expr) => {{
            wait!(390);
            cx.background_executor().spawn(async move { capture(handle, $name) }).await;
        }};
    }
    macro_rules! key {
        ($key:expr) => {{
            gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
            }).unwrap();
            wait!(120);
        }};
    }
    // The top-left point is inside the outer button but outside its capsule.
    for i in 0..6 {
        target.click(601. + (i % 3) as f32 * 37., 104. + (i / 3) as f32 * 38.);
        wait!(135);
        assert_eq!(FuguePreferences::load().notifications.position, i);
        if i == 0 {
            target.send(WM_MOUSEMOVE, 406., 181., false);
            shot!("settings-notify-top");
        }
    }
    target.send(WM_MOUSEMOVE, 694., 150., false);
    target.send(WM_LBUTTONDOWN, 694., 150., true);
    shot!("settings-notify-press");
    target.send(WM_MOUSEMOVE, 620., 111., true);
    target.send(WM_LBUTTONUP, 620., 111., false);
    target.send(WM_MOUSEMOVE, 406., 181., false);
    shot!("settings-notify-cancel");
    assert_eq!(FuguePreferences::load().notifications.position, 5);
    target.click(386., 476.);
    shot!("settings-notify-blocked");
    let policy = || FuguePreferences::load().notifications.policy(Status::Blocked);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.settings_page, SettingsTab::Activity(Status::Blocked));
    }).unwrap();
    assert!(policy().sound_picker_visible());
    let original = policy();
    let _ = crate::notifications::take_preview();
    target.click(657., 304.);
    shot!("settings-notify-sounds");
    key!("end");
    key!("escape");
    assert_eq!(policy(), original);
    target.click(657., 304.);
    wait!(180);
    key!("home");
    key!("down");
    key!("enter");
    assert_eq!(policy().tone, Tone::Warning);
    assert_eq!(crate::notifications::take_preview(), None);
    target.send(WM_LBUTTONDOWN, 697., 304., true);
    wait!(140);
    target.send(WM_MOUSEMOVE, 400., 362., true);
    target.send(WM_LBUTTONUP, 400., 362., false);
    wait!(125);
    assert_eq!(crate::notifications::take_preview(), None);
    target.click(697., 304.);
    target.send(WM_MOUSEMOVE, 400., 362., false);
    shot!("settings-notify-preview");
    assert_eq!(crate::notifications::take_preview(), Some(Tone::Warning));
    target.click(692., 263.);
    shot!("settings-notify-muted");
    assert!(!policy().sound_picker_visible());
    target.click(697., 304.);
    wait!(100);
    assert_eq!(crate::notifications::take_preview(), None);
    target.click(692., 263.);
    wait!(210);
    target.click(692., 85.);
    shot!("settings-notify-disabled");
    assert!(!policy().enabled);
    assert_eq!(policy().tone, Tone::Warning);
    target.click(692., 85.);
    wait!(280);
    assert!(policy().sound_picker_visible());
    assert_eq!(policy().tone, Tone::Warning);
    target.click(657., 304.);
    wait!(180);
    key!("end");
    // Navigate away with a pending menu selection. It must not carry over.
    for (status, name) in [(Status::Working, "settings-notify-working"),
                           (Status::Error, "settings-notify-error"),
                           (Status::Done, "settings-notify-done")] {
        view.update_in(cx, |v, _, cx| {
            v.prefs.dark_mode = status != Status::Working;
            v.prefs.language = if status == Status::Done { Language::SimplifiedChinese } else { Language::English };
            v.open_settings_page(SettingsTab::Activity(status));
            cx.notify();
        }).unwrap();
        target.send(WM_MOUSEMOVE, 400., 350., false);
        shot!(name);
        view.update_in(cx, |v, _, _| {
            assert!(v.interface.menu.is_none());
            assert_eq!(v.settings_page.label(), status.name());
            if status == Status::Done {
                assert_eq!(v.tr(v.settings_page.label()), "已完成");
            }
            assert_eq!(v.prefs.notifications.policy(status), initial.policy(status));
        }).unwrap();
    }
    assert_eq!(policy().tone, Tone::Warning);
    view.update_in(cx, |v, _, cx| {
        v.prefs.notifications = initial;
        v.prefs.language = language;
        v.prefs.dark_mode = dark;
        v.prefs.save();
        v.open_settings_page(SettingsTab::Notifications);
        cx.notify();
    }).unwrap();
    wait!(200);
    eprintln!("Notification position targets, four policy pages, disabled state, sound choice, cancel, preview and retention passed");
}


async fn settings_search_actions(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use windows_sys::Win32::UI::WindowsAndMessaging::{WM_MBUTTONDOWN, WM_MBUTTONUP};
    let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
    let t = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let _pointer = tile_roundtrip::FixturePointer::new(t);
    macro_rules! wait {
        () => { cx.background_executor().timer(Duration::from_millis(220)).await };
    }
    macro_rules! shot {
        ($name:literal) => {{
            wait!();
            cx.background_executor().spawn(async move {
                capture(t.hwnd, concat!("settings-search-", $name))
            }).await;
        }};
    }
    macro_rules! keys {
        ($s:expr) => {{
            for k in $s.split_whitespace() {
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx);
                }).unwrap();
            }
            wait!();
        }};
    }
    let check = |cx: &mut gpui::AsyncWindowContext, page: SettingsTab| {
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.settings_page, page);
            assert_eq!(v.search.query, "font");
            assert!(v.search.focused);
        }).unwrap();
    };
    t.send(WM_MOUSEMOVE, 405., 118., false);
    t.send(WM_LBUTTONDOWN, 405., 118., true);
    shot!("row-held");
    t.send(WM_MOUSEMOVE, 405., 176., true);
    shot!("row-out");
    t.send(WM_LBUTTONUP, 405., 176., false);
    wait!();
    check(cx, SettingsTab::Search);
    t.send(WM_MOUSEMOVE, 405., 118., false);
    t.send(WM_LBUTTONDOWN, 405., 118., true);
    t.send(WM_MBUTTONDOWN, 405., 118., true);
    t.send(WM_MBUTTONUP, 405., 118., true);
    wait!();
    check(cx, SettingsTab::Search);
    t.send(WM_LBUTTONUP, 405., 118., false);
    wait!();
    check(cx, SettingsTab::Terminal);
    keys!("alt-left");
    check(cx, SettingsTab::Search);
    t.send(WM_MOUSEMOVE, 186., 78., false);
    t.send(WM_LBUTTONDOWN, 186., 78., true);
    shot!("clear-held");
    t.send(WM_MOUSEMOVE, 126., 78., true);
    t.send(WM_LBUTTONUP, 126., 78., false);
    wait!();
    check(cx, SettingsTab::Search);
    t.send(WM_MOUSEMOVE, 410., 26., false);
    keys!("down ".repeat(30));
    shot!("bottom");
    view.update_in(cx, |v, _, _| {
        assert!(v.search.scroll.offset().y < px(-200.));
        assert!(v.search.target.get().is_none());
        eprintln!("Settings search keyboard reached the last font result at {:?}", v.search.scroll.offset());
    }).unwrap();
    keys!("up ".repeat(30));
    shot!("first");
    check(cx, SettingsTab::Search);
    view.update_in(cx, |v, _, _| assert!(v.search.scroll.offset().y > px(-50.))).unwrap();
    t.click(186., 78.);
    wait!();
    view.update_in(cx, |v, _, _| {
        assert!(v.search.query.is_empty() && v.search.focused);
        assert_eq!(v.settings_page, SettingsTab::Interface);
    }).unwrap();
    keys!("ctrl-f f o n t");
    check(cx, SettingsTab::Search);
    eprintln!("Settings search result and clear presses, cross-row cancel, middle release, keyboard scroll and return passed");
}

async fn settings_navigation_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    target: LightTarget,
) -> LightTarget {
    use SettingsTab::{Interface, Terminal, Themes};
    // Capture release can send a physical cursor move between the scripted
    // middle-button release and the next paint. Scope the pointer to this HWND.
    let pointer_guard = tile_roundtrip::FixturePointer::new(target);
    let handle = target.hwnd;
    let settings = view
        .update_in(cx, |v, _, _| v.settings_window.unwrap())
        .unwrap();
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! key {
        ($key:expr) => {{
            gpui::AnyWindowHandle::from(settings)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                })
                .unwrap();
            wait!(150);
        }};
    }
    macro_rules! check {
        ($name:expr, $page:expr, $back:expr, $forward:expr) => {{
            wait!(180);
            view.update_in(cx, |v, _, _| {
                assert_eq!(v.settings_page, $page, "{}", $name);
                assert!(v.search.focused, "Search lost focus in {}", $name);
                assert_eq!(&v.settings_back[..], &$back, "{}", $name);
                assert_eq!(&v.settings_forward[..], &$forward, "{}", $name);
            })
            .unwrap();
            cx.background_executor()
                .spawn(async move { capture(handle, $name) })
                .await;
        }};
    }
    // Hit-test and click the disabled segment. Neither the window nor history should move.
    target.expect_hit(241., 26., false, cx).await;
    target.click(241., 26.);
    check!("settings-nav-disabled", Interface, [], []);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    wait!(180);
    target.send(WM_MOUSEMOVE, 277., 26., false);
    wait!(820);
    check!("settings-nav-disabled-tip", Interface, [], []);
    target.send(WM_MOUSEMOVE, 100., 152., false);
    check!("settings-nav-hover", Interface, [], []);
    // Losing capture before a delayed mouse-up must not navigate or add
    // a history entry, even when the pointer never leaves the category.
    target.send(WM_LBUTTONDOWN, 100., 152., true);
    wait!(100);
    assert!(view.update_in(cx, |v, _, _| v.search.press_live()).unwrap());
    target.send(windows_sys::Win32::UI::WindowsAndMessaging::WM_CANCELMODE, 0., 0., false);
    target.send(WM_LBUTTONUP, 100., 152., false);
    wait!(120);
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.settings_page, Interface);
        assert!(v.settings_back.is_empty() && !v.search.press_live());
    }).unwrap();
    // The four-point list insets are part of the highlight only.
    target.click(100., 138.);
    wait!(160);
    assert_eq!(view.update_in(cx, |v, _, _| v.settings_page).unwrap(), Interface);
    target.send(WM_MOUSEMOVE, 100., 152., false);
    target.send(WM_LBUTTONDOWN, 100., 152., true);
    check!("settings-nav-category-down", Interface, [], []);
    target.send(WM_MOUSEMOVE, 100., 197., true);
    check!("settings-nav-category-out", Interface, [], []);
    target.send(WM_LBUTTONUP, 100., 197., false);
    wait!(140);
    assert_eq!(view.update_in(cx, |v, _, _| v.settings_category_press).unwrap(), None);
    target.send(WM_MOUSEMOVE, 100., 152., false);
    target.send(WM_LBUTTONDOWN, 100., 152., true);
    target.send(WM_MOUSEMOVE, 100., 197., true);
    target.send(WM_MOUSEMOVE, 100., 152., true);
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{WM_MBUTTONDOWN, WM_MBUTTONUP};
        target.send(WM_MBUTTONDOWN, 100., 152., true);
        target.send(WM_MBUTTONUP, 100., 152., true);
    }
    check!("settings-nav-category-return", Interface, [], []);
    assert_eq!(view.update_in(cx, |v, _, _| v.settings_category_press).unwrap(), Some(Themes));
    target.send(WM_LBUTTONUP, 100., 152., false);
    eprintln!("Category gaps, drag across rows, reentry and middle release preserved page history");
    wait!(250);
    target.click(100., 197.);
    wait!(250);
    target.send(WM_MOUSEMOVE, 241., 26., false);
    check!("settings-nav-back", Terminal, [Interface, Themes], []);
    wait!(780);
    check!("settings-nav-tooltip", Terminal, [Interface, Themes], []);
    target.send(WM_LBUTTONDOWN, 241., 26., true);
    check!("settings-nav-pressed", Terminal, [Interface, Themes], []);
    target.send(WM_MOUSEMOVE, 420., 26., true);
    target.send(WM_LBUTTONUP, 420., 26., false);
    check!("settings-nav-cancel", Terminal, [Interface, Themes], []);
    target.click(241., 26.);
    wait!(200);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!("settings-nav-middle", Themes, [Interface], [Terminal]);
    // Keyboard navigation supersedes a held mouse press, even when the
    // selected route disables the previously pressed segment.
    target.send(WM_MOUSEMOVE, 241., 26., false);
    target.send(WM_LBUTTONDOWN, 241., 26., true);
    wait!(120);
    assert_eq!(
        view.update_in(cx, |v, _, _| v.settings_pressed).unwrap(),
        Some(false)
    );
    key!("alt-left");
    assert_eq!(
        view.update_in(cx, |v, _, _| v.settings_pressed).unwrap(),
        None
    );
    target.send(WM_LBUTTONUP, 241., 26., false);
    // Let Windows deliver the final move from releasing mouse capture before
    // hovering the newly enabled segment. Confirm the client received it.
    wait!(210);
    target.expect_hit(277., 26., false, cx).await;
    let pointer = settings.update(cx, |_, w, _| w.mouse_position()).unwrap();
    assert!((f32::from(pointer.x) - 277.).abs() < 1., "{pointer:?}");
    check!("settings-nav-forward", Interface, [], [Terminal, Themes]);
    target.send(WM_LBUTTONDOWN, 277., 26., true);
    check!("settings-nav-forward-pressed", Interface, [], [Terminal, Themes]);
    target.send(WM_MOUSEMOVE, 420., 26., true);
    check!("settings-nav-forward-out", Interface, [], [Terminal, Themes]);
    target.send(WM_MOUSEMOVE, 277., 26., true);
    check!("settings-nav-forward-return", Interface, [], [Terminal, Themes]);
    target.send(WM_LBUTTONUP, 277., 26., false);
    wait!(200);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    key!("ctrl-]");
    check!("settings-nav-end", Terminal, [Interface, Themes], []);
    key!("ctrl-[");
    target.click(100., 120.);
    wait!(200);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!("settings-nav-branch", Interface, [Interface, Themes], []);
    // A hover menu cannot take over the settings editor's IME navigation.
    target.right_click(72., 26.);
    wait!(120);
    settings.update(cx, |v, w, cx| {
        assert!(v.lights.tiles.showing());
        v.replace_and_mark_text_in_range(None, "字体", Some(1..1), w, cx);
        assert!(!v.lights.tiles.showing());
        assert_eq!(v.marked_text_range(w, cx), Some(0..2));
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 1..1);
    }).unwrap();
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!("settings-nav-ime", Interface, [Interface, Themes], []);
    settings.update(cx, |v, _, _| {
        assert!(!v.blink.armed(), "marked text should not schedule caret redraws");
    }).unwrap();
    settings.update(cx, ime_roundtrip::check_field).unwrap();
    ime_roundtrip::end(target);
    check!("settings-nav-ime-ended", Interface, [Interface, Themes], []);
    settings.update(cx, |v,w,cx| {
        assert_eq!(v.marked_text_range(w,cx),None);
        assert_eq!(v.selected_text_range(false,w,cx).unwrap().range,0..0);
        v.replace_and_mark_text_in_range(None,"字体",Some(1..1),w,cx);
        v.replace_text_in_range(None, " ", w, cx);
        println!("Settings IME native cancellation cleared idle text and accepted a new commit");
        assert_eq!(v.marked_text_range(w, cx), None);
        assert_eq!(v.text_for_range(0..1, &mut None, w, cx).as_deref(), Some(" "));
    }).unwrap();
    check!("settings-nav-whitespace", Interface, [Interface, Themes], []);
    settings.update(cx, |v, w, _| {
        let period = unsafe { windows_sys::Win32::UI::WindowsAndMessaging::GetCaretBlinkTime() };
        if workspace_active(w) && !matches!(period, 0 | u32::MAX) {
            assert!(v.blink.armed(), "caret did not resume after committing text");
        }
    }).unwrap();
    key!("ctrl-f");
    key!("f");
    key!("o");
    key!("n");
    key!("t");
    // Only the exact shortcuts should select all, change pages or close the window.
    for chord in ["ctrl-shift-f", "ctrl-alt-f", "alt-shift-left", "ctrl-shift-w"] {
        key!(chord);
        settings.update(cx, |v, w, cx| {
            assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 4..4, "{chord}");
        }).unwrap();
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.settings_page, SettingsTab::Search, "{chord}");
            assert_eq!(v.search.query, "font", "{chord}");
        }).unwrap();
    }
    key!("ctrl-f");
    check!(
        "settings-nav-selection",
        SettingsTab::Search,
        [Interface, Themes, Interface],
        []
    );
    settings.update(cx, |v, _, _| {
        assert!(!v.blink.armed(), "selecting the query should cancel the caret timer");
    }).unwrap();
    key!("enter");
    assert_eq!(view.update_in(cx, |v, _, _| v.settings_page).unwrap(), Terminal);
    // The first filtered sidebar row is All Settings. It must not push a
    // second search page or discard the result in the forward stack.
    target.click(102., 120.);
    wait!(150);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!(
        "settings-nav-all",
        SettingsTab::Search,
        [Interface, Themes, Interface],
        [Terminal]
    );
    target.click(102., 120.);
    wait!(150);
    target.click(277., 26.);
    wait!(180);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!(
        "settings-nav-result",
        Terminal,
        [Interface, Themes, Interface, SettingsTab::Search],
        []
    );
    key!("alt-left");
    settings.update(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..4);
        assert_eq!(v.text_for_range(0..4, &mut None, w, cx).as_deref(), Some("font"));
    }).unwrap();
    drop(pointer_guard);
    // Bring the workspace forward so this follows the same path as its Settings menu item.
    macro_rules! present {
        ($command:expr) => {{
            cx.update(|w, _| w.activate_window()).unwrap();
            wait!(230);
            view.update_in(cx, |v, w, cx| {
                v.execute_command($command, w, cx);
                cx.notify();
            })
            .unwrap();
            wait!(530);
            let win = view
                .update_in(cx, |v, _, _| v.settings_window.unwrap())
                .unwrap();
            let current = win.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
            (win, current)
        }};
    }
    // Losing activation during a press must not navigate on the late button-up.
    target.send(WM_MOUSEMOVE, 241., 26., false);
    target.send(WM_LBUTTONDOWN, 241., 26., true);
    wait!(180);
    assert_eq!(
        view.update_in(cx, |v, _, _| v.settings_pressed).unwrap(),
        Some(false)
    );
    let (_, same) = present!(AppCommand::OpenSettings);
    assert_eq!(same.hwnd, handle);
    assert_eq!(
        view.update_in(cx, |v, _, _| v.settings_pressed).unwrap(),
        None
    );
    target.send(WM_LBUTTONUP, 241., 26., false);
    target.send(WM_MOUSEMOVE, 420., 26., false);
    check!(
        "settings-nav-reactivated",
        SettingsTab::Search,
        [Interface, Themes, Interface],
        [Terminal]
    );
    assert_eq!(
        view.update_in(cx, |v, _, _| v.search.query.clone())
            .unwrap(),
        "font"
    );
    // The palette and shared preferences can change language while Settings
    // contains a live query with both history directions available.
    view.update_in(cx, |v, _, cx| {
        v.focus_search(true);
        v.insert_search("字体");
        cx.notify();
    }).unwrap();
    wait!(180);
    for (choice, name, has_terminal) in [
        (2, "settings-nav-localized", true),
        (1, "settings-nav-localized-empty", false),
    ] {
        view.update_in(cx, |v, _, cx| {
            v.set_choice(interface_ui::Picker::Language, choice, cx);
            cx.notify();
        }).unwrap();
        check!(name, SettingsTab::Search, [Interface, Themes, Interface], [Terminal]);
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.search.query, "字体");
            assert_eq!(v.search.sidebar().iter().any(|(page, _)| *page == Terminal), has_terminal);
        }).unwrap();
    }
    view.update_in(cx, |v, _, cx| {
        v.focus_search(true);
        v.insert_search("font");
        v.focus_search(true);
        cx.notify();
    }).unwrap();
    let (_, same) = present!(AppCommand::ManageRemoteHosts);
    assert!(view
        .update_in(cx, |v, _, _| v.search.query.is_empty())
        .unwrap());
    assert_eq!(same.hwnd, handle);
    check!(
        "settings-nav-hosts",
        SettingsTab::RemoteHosts,
        [Interface, Themes, Interface],
        []
    );
    key!("alt-left");
    key!("alt-left");
    check!(
        "settings-nav-return",
        Themes,
        [Interface],
        [SettingsTab::RemoteHosts, Interface]
    );
    key!("ctrl-w");
    for _ in 0..70 {
        if settings.update(cx, |_, _, _| ()).is_err() {
            break;
        }
        wait!(35);
    }
    assert!(settings.update(cx, |_, _, _| ()).is_err());
    let (fresh, reopened) = present!(AppCommand::OpenSettings);
    assert_ne!(settings.window_id(), fresh.window_id());
    let reopened_handle = reopened.hwnd;
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.settings_page, Themes);
        assert_eq!(v.settings_back, [Interface]);
        assert_eq!(v.settings_forward, [SettingsTab::RemoteHosts, Interface]);
    })
    .unwrap();
    cx.background_executor()
        .spawn(async move { capture(reopened_handle, "settings-nav-reopened") })
        .await;
    reopened.click(241., 26.);
    wait!(230);
    reopened.send(WM_MOUSEMOVE, 105., 26., false);
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, Interface);
        assert!(v.settings_back.is_empty());
        v.focus_search(false);
        v.insert_search("font");
        v.open_settings_page(Terminal);
        v.clear_search();
        assert_eq!(v.settings_back, [Interface, SettingsTab::Search]);
        v.navigate_settings(false);
        assert_eq!(v.settings_page, SettingsTab::Search);
        v.navigate_settings(false);
        assert_eq!(v.settings_page, Interface);
        assert!(v.settings_back.is_empty());
        assert_eq!(v.settings_forward, [Terminal]);
        v.settings_forward.clear();
        v.focus_search(false);
        cx.notify();
    })
    .unwrap();
    wait!(260);
    updates_roundtrip::verify(view, cx, reopened).await;
    eprintln!("Settings navigation passed history, pointer feedback, search focus, marked text and selection");
    reopened
}

pub(super) async fn settings_caption(
    target: LightTarget,
    sheet: bool,
    cx: &mut gpui::AsyncWindowContext,
) {
    let _pointer = tile_roundtrip::FixturePointer::new(target);
    for x in [109., 324., 550.] {
        target.expect_hit(x, 26., !sheet, cx).await;
    }
    for x in [26., 49., 72., 241., 278.] {
        target.expect_hit(x, 26., false, cx).await;
    }
    cursor_roundtrip::release_caption(target, 324., 26., !sheet, cx).await;
    if sheet {
        // The parent cannot be closed through the native system menu or
        // its red button while Add Host has an attached sheet.
        use windows_sys::Win32::UI::WindowsAndMessaging::{IsWindowVisible, WM_CLOSE};
        target.expect_hit(324., 1., false, cx).await;
        target.expect_locked_frame();
        target.click(26., 26.);
        target.send(WM_CLOSE, 0., 0., false);
        cx.background_executor().timer(Duration::from_millis(120)).await;
        assert_ne!(unsafe { IsWindowVisible(target.hwnd as _) }, 0);
        return;
    }
    for (x, y, caption) in [
        (12., 26., true), (208., 26., true), (135., 12., true),
        (215., 26., false), (108., 77., false), (105., 151., false),
    ] {
        target.expect_hit(x, y, caption, cx).await;
    }
    cursor_roundtrip::move_caption(target, 208., 26., cx).await;
}

async fn settings_split_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    target: LightTarget,
) {
    let handle = target.hwnd;
    settings_caption(target, false, cx).await;
    // The grab is 2 pt right of the divider. A coalesced move followed
    // by a more distant release must settle at 247, not 225.
    target.send(WM_MOUSEMOVE, 217., 260., false);
    target.send(WM_LBUTTONDOWN, 217., 260., true);
    target.send(WM_MOUSEMOVE, 227., 260., true);
    cx.background_executor().timer(Duration::from_millis(150)).await;
    target.send(WM_LBUTTONUP, 249., 260., false);
    target.send(WM_MOUSEMOVE, 410., 26., false);
    cx.background_executor().timer(Duration::from_millis(240)).await;
    assert_eq!(view.update_in(cx, |v, _, _| v.settings_split.sidebar()).unwrap(), 247.);
    cx.background_executor().spawn(async move { capture(handle, "settings-split-release") }).await;
    target.expect_hit(240., 26., true, cx).await;
    target.expect_hit(247., 26., false, cx).await;
    target.expect_hit(273., 26., false, cx).await;
    eprintln!("Settings sidebar caption and final divider release at 247 verified");
    let mut previous = 247.;
    // Start a little off center to detect jumps when grabbing the divider.
    for (name, x, page, width) in [
        ("settings-split-min", 134., SettingsTab::Interface, 200.),
        ("settings-split-max", 395., SettingsTab::Interface, 300.),
        ("settings-split-themes", 0., SettingsTab::Themes, 300.),
        ("settings-split-back", 0., SettingsTab::Interface, 300.),
        ("settings-split-forward", 0., SettingsTab::Themes, 300.),
        ("settings-split-restored", 217., SettingsTab::Themes, 215.),
    ] {
        match name {
            "settings-split-themes" => target.click(233., 151.),
            "settings-split-back" => target.click(326., 26.),
            "settings-split-forward" => target.click(362., 26.),
            _ => {
                target.send(WM_MOUSEMOVE, previous + 2., 281., false);
                target.send(WM_LBUTTONDOWN, previous + 2., 281., true);
                target.send(WM_MOUSEMOVE, x, 281., true);
                target.send(WM_LBUTTONUP, x, 281., false);
                target.send(WM_MOUSEMOVE, 410., 26., false);
                previous = width;
            }
        }
        cx.background_executor()
            .timer(Duration::from_millis(550))
            .await;
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.settings_page, page, "{name}");
            assert_eq!(v.settings_split.sidebar(), width, "{name}");
            if page == SettingsTab::Themes {
                assert_eq!(v.settings_split.content(), 740. - width - 40.);
            }
        })
        .unwrap();
        cx.background_executor()
            .spawn(async move { capture(handle, name) })
            .await;
    }
    target.click(241., 26.);
    cx.background_executor()
        .timer(Duration::from_millis(200))
        .await;
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, SettingsTab::Interface);
        v.focus_search(false);
        cx.notify();
    })
    .unwrap();
    eprintln!("Settings split: both limits, live reflow, back, forward and restore verified");
}

// Compare only the live terminal cells. Ignore clocks, title bars and other
// controls which can change independently between repaints.
async fn verify_cached_grid(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let (target, pane) = view
        .update_in(cx, |v, w, _| {
            (LightTarget::new(w), v.focused_pane().unwrap())
        })
        .unwrap();
    pane.fixture_editor();
    let mut frames = Vec::new();
    for (cached, update) in [
        (false, Some(false)),
        (true, None),
        (true, Some(true)),
        (false, None),
    ] {
        if let Some(changed) = update {
            pane.fixture_grid_update(changed);
        }
        view.update_in(cx, |v, _, cx| {
            v.prefs.developer_mode = cached;
            v.prefs.cached_grid = true;
            cx.notify();
        })
        .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(210))
            .await;
        let m = view
            .update_in(cx, |v, _, cx| {
                cx.notify();
                *v.pane_metrics[&pane.id].lock().unwrap()
            })
            .unwrap();
        cx.background_executor()
            .timer(Duration::from_millis(160))
            .await;
        let scale = target.scale;
        let shot = cx
            .background_executor()
            .spawn(async move { window_pixels(target.hwnd) })
            .await;
        let px = |v: f32| (v * scale).round() as u32;
        let frame = image::imageops::crop_imm(
            &shot,
            px(m.origin_x),
            px(m.origin_y),
            px(18. * m.cell_w),
            px(6. * m.line_h),
        )
        .to_image();
        if frames.len() == 2 {
            let slice = |img: &image::RgbaImage, col: f32| {
                image::imageops::crop_imm(
                    img, px(col * m.cell_w), px(5. * m.line_h),
                    px(5. * m.cell_w), px(m.line_h) - 1,
                ).to_image()
            };
            assert!(slice(&frames[0], 0.) == slice(&frame, 0.), "Unstyled prefix moved");
            assert!(slice(&frames[0], 6.) != slice(&frame, 6.), "Same-color bold ignored");
            assert!(slice(&frames[0], 12.) != slice(&frame, 12.), "Same-color italic ignored");
            eprintln!("Terminal faces passed same-color bold, italic and stable prefix");
        }
        frames.push(frame);
    }
    assert!(
        frames[0] == frames[1],
        "Cached glyphs shifted on activation"
    );
    assert!(
        frames[1] != frames[2],
        "Changing text and decoration did not repaint"
    );
    assert!(
        frames[2] == frames[3],
        "Stale glyph or decoration survived cache invalidation"
    );
    pane.reset_terminal();
    eprintln!("Renderer pixel equality verified before and after a CJK and ANSI style change");
}

async fn developer_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    let target = view
        .update_in(cx, |v, _, cx| {
            v.settings_window
                .unwrap()
                .update(cx, |_, w, _| LightTarget::new(w))
                .unwrap()
        })
        .unwrap();
    let handle = target.hwnd;
    for (name, x, y) in [
        ("settings-developer-enabled", 692., 112.),
        ("settings-developer-details", 660., 356.),
        ("settings-developer-folded", 660., 356.),
        ("settings-developer-cached", 692., 565.),
        ("settings-developer-zh", 0., 0.),
        ("settings-developer-dark", 0., 0.),
        ("settings-developer-off", 692., 112.),
    ] {
        if name.ends_with("-cached") || name.ends_with("-off") {
            let offset = if name.ends_with("-cached") { -40. } else { 0. };
            view.update_in(cx, |v, _, cx| {
                v.search.scroll.set_offset(gpui::point(px(0.), px(offset)));
                cx.notify();
            })
            .unwrap();
            cx.background_executor()
                .timer(Duration::from_millis(200))
                .await;
        }
        if x > 0. {
            let shift = view
                .update_in(cx, |v, _, _| f32::from(v.search.scroll.offset().y))
                .unwrap();
            target.click(x, y + shift);
        } else {
            view.update_in(cx, |v, _, cx| {
                v.prefs.language = if name.ends_with("-zh") {
                    Language::SimplifiedChinese
                } else {
                    Language::English
                };
                v.prefs.dark_mode = name.ends_with("-dark");
                cx.notify();
            })
            .unwrap();
        }
        cx.background_executor()
            .timer(Duration::from_millis(460))
            .await;
        cx.background_executor()
            .spawn(async move { capture(handle, name) })
            .await;
        view.update_in(cx, |v, _, _| {
            assert_eq!(v.settings_page, SettingsTab::Developer);
            assert_eq!(v.prefs.developer_mode, !name.ends_with("-off"), "{name}");
            assert_eq!(
                v.prefs.developer_mode,
                FuguePreferences::load().developer_mode
            );
            assert_eq!(v.prefs.cached_grid, FuguePreferences::load().cached_grid);
            assert_eq!(
                v.prefs.cached_grid,
                matches!(
                    name,
                    "settings-developer-cached"
                        | "settings-developer-zh"
                        | "settings-developer-dark"
                        | "settings-developer-off"
                ),
                "{name}"
            );
        })
        .unwrap();
    }
    verify_cached_grid(view, cx).await;
    let hits = crate::terminal::GRID_REUSE.load(std::sync::atomic::Ordering::Relaxed);
    assert!(hits > 0, "Cached renderer did not reuse any visible text");
    eprintln!("Developer Mode, details, cached renderer ({hits} reused segments), hidden preference and persistence verified");
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        v.prefs.developer_mode = false;
        v.prefs.cached_grid = false;
        v.prefs.save();
        cx.notify();
    })
    .unwrap();
}

async fn about_states(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    macro_rules! shot {
        ($target:expr,$name:expr) => {{
            wait!(230);
            let hwnd = $target.hwnd;
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    fn keys(cx: &mut gpui::AsyncWindowContext, s: &str) {
        for key in s.split_whitespace() {
            cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx))
                .unwrap();
        }
    }
    let main = cx.update(|w, _| LightTarget::new(w)).unwrap();
    let prefs = view
        .update_in(cx, |v, _, cx| {
            let prefs = v.prefs.clone();
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.prefs.notifications.position = 5;
            cx.notify();
            prefs
        })
        .unwrap();
    for x in [23., 46., 69.] {
        main.expect_hit(x, 23., false, cx).await;
    }
    main.send(WM_MOUSEMOVE, 260., 23., false);
    keys(cx, "f10 home enter");
    wait!(750);
    let handle = cx
        .update(|_, cx| about::handle(cx).expect("About opens from the Fugue menu"))
        .unwrap();
    let about = handle.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
    let send = |cx: &mut gpui::AsyncWindowContext, key: &str| {
        gpui::AnyWindowHandle::from(handle)
            .update(cx, |_, w, cx| {
                w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)
            })
            .unwrap();
    };
    for (x, y, drag) in [
        (150., 196., false),
        (150., 226., false),
        (150., 163., false),
        (20., 20., false),
        (239., 85., true),
    ] {
        about.expect_hit(x, y, drag, cx).await;
    }
    shot!(about, "about");
    cursor_roundtrip::fixed_caption(about, handle.into(), 239., 85., cx).await;
    about.click(43., 20.);
    about.click(66., 20.);
    wait!(260);
    handle
        .update(cx, |_, w, _| {
            assert!(!w.is_fullscreen() && !w.is_maximized());
            assert_eq!(unsafe { IsIconic(about.hwnd as _) }, 0);
            let style = unsafe { GetWindowLongW(about.hwnd as _, GWL_STYLE) } as u32;
            assert_eq!(style & (WS_THICKFRAME | WS_MAXIMIZEBOX | WS_MINIMIZEBOX), 0);
        })
        .unwrap();
    // Model a pointer that remains over the actual About window even if
    // Windows sends a leave for the real desktop cursor during the capture.
    {
        let _pointer = tile_roundtrip::FixturePointer::new(about);
        about.send(WM_MOUSEMOVE, 20., 20., false);
        shot!(about, "about-hover");
        about.send(WM_LBUTTONDOWN, 20., 20., true);
        shot!(about, "about-pressed");
        tile_roundtrip::interrupted_close(cx, main, about, "about-refocused").await;
        handle.update(cx, |_, w, _| assert!(w.is_window_hovered())).unwrap();
    }
    about.send(WM_MOUSEMOVE, 79., 164., false);
    about.send(WM_LBUTTONDOWN, 79., 164., true);
    about.send(WM_MOUSEMOVE, 145., 164., true);
    about.send(WM_LBUTTONUP, 145., 164., false);
    shot!(about, "about-selection");
    handle
        .update(cx, |v, _, _| {
            assert!(
                !v.selected().is_empty() && v.selected().len() < 20,
                "selection {:?}",
                v.selected()
            )
        })
        .unwrap();
    send(cx, "ctrl-a");
    send(cx, "ctrl-c");
    handle
        .update(cx, |v, _, _| {
            assert_eq!(v.copied_text.as_deref(), Some(v.selected()))
        })
        .unwrap();
    about.click(150., 165.);
    about.click(150., 196.);
    shot!(about, "about-copied");
    handle
        .update(cx, |v, _, _| {
            assert!(v.copied());
            assert!(v
                .copied_text
                .as_deref()
                .unwrap()
                .starts_with(&format!("{}\nWindows ", about::version())));
        })
        .unwrap();
    wait!(1500);
    handle.update(cx, |v, _, _| assert!(!v.copied())).unwrap();
    about.click(150., 225.);
    wait!(420);
    handle
        .update(cx, |_, _, cx| assert!(update_notice::visible(cx)))
        .unwrap();
    shot!(about, "about-update");
    shot!(main, "update-bottom");
    send(cx, "ctrl-shift-.");
    wait!(450);
    view.update_in(cx, |v, _, cx| {
        assert!(!update_notice::visible(cx));
        if v.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
            assert!(v.update_notice.intermediate, "missing update spring");
        }
        v.prefs.language = Language::SimplifiedChinese;
        v.prefs.dark_mode = true;
        v.prefs.notifications.position = 1;
        cx.notify();
    })
    .unwrap();
    about.send(WM_MOUSEMOVE, 66., 64., false);
    shot!(about, "about-dark-zh");
    view.update_in(cx, |v, w, cx| {
        v.execute_command(AppCommand::AboutFugue, w, cx)
    })
    .unwrap();
    wait!(400);
    cx.update(|_, cx| {
        assert_eq!(
            cx.windows()
                .iter()
                .filter(|h| h.downcast::<about::About>().is_some())
                .count(),
            1
        )
    })
    .unwrap();
    handle
        .update(cx, |_, w, _| assert_eq!(own_handle(w), about.hwnd))
        .unwrap();
    about.click(20., 20.);
    wait!(600);
    assert!(handle.update(cx, |_, _, _| ()).is_err());
    keys(cx, "f10 home down");
    shot!(main, "app-menu-update");
    keys(cx, "enter");
    wait!(430);
    shot!(main, "update-top-zh");
    view.update_in(cx, |_, _, cx| assert!(update_notice::visible(cx)))
        .unwrap();
    let before = cx.update(|_, cx| update_notice::started(cx)).unwrap();
    main.click(741., 88.);
    wait!(300);
    view.update_in(cx, |_, _, cx| {
        assert!(update_notice::visible(cx));
        assert_ne!(
            before,
            update_notice::started(cx),
            "Retry must start its own six-second timer"
        );
    })
    .unwrap();
    keys(cx, "ctrl-shift-.");
    wait!(480);
    view.update_in(cx, |v, w, cx| {
        assert!(!update_notice::visible(cx));
        v.prefs = prefs;
        v.execute_command(AppCommand::CheckForUpdates, w, cx);
    })
    .unwrap();
    wait!(500);
    main.click(1245., 760.);
    wait!(420);
    view.update_in(cx, |v, w, cx| {
        assert!(!update_notice::visible(cx), "Dismiss button");
        v.execute_command(AppCommand::CheckForUpdates, w, cx);
    })
    .unwrap();
    wait!(6400);
    view.update_in(cx, |v, _, cx| {
        assert!(!update_notice::visible(cx));
        assert!(matches!(v.overlay, ActiveOverlay::None));
    })
    .unwrap();
    eprintln!("About: menu, singleton, fixed controls, selection, version payload, copy feedback, update notice motion, dismissal and automatic expiry verified");
}

async fn diagnostic_states(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
) {
    use diagnostics::{Action, Page};
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    let (settings, initial) = view
        .update_in(cx, |v, w, cx| {
            v.prefs.language = Language::English;
            v.prefs.dark_mode = false;
            hotkey::show(w, cx);
            cx.notify();
            (v.settings_window.unwrap(), v.settings_page)
        })
        .unwrap();
    macro_rules! wait {
        ($ms:expr) => {
            cx.background_executor()
                .timer(Duration::from_millis($ms))
                .await
        };
    }
    wait!(300);
    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-,").unwrap(), cx))
        .unwrap();
    wait!(700);
    let handle = cx
        .update(|_, cx| diagnostics::handle(cx).expect("Ctrl+Shift+, opens Diagnostics"))
        .unwrap();
    let target = handle
        .update(cx, |v, w, _| {
            assert_eq!(v.page, Page::Server);
            LightTarget::new(w)
        })
        .unwrap();
    let hwnd = target.hwnd;
    macro_rules! shot {
        ($name:expr,$page:expr) => {{
            wait!(330);
            handle
                .update(cx, |v, w, _| {
                    assert_eq!(v.page, $page, "{}", $name);
                    assert_eq!(own_handle(w), hwnd);
                })
                .unwrap();
            cx.background_executor()
                .spawn(async move { capture(hwnd, $name) })
                .await;
        }};
    }
    for x in [26., 49., 72.] {
        target.expect_hit(x, 26., false, cx).await;
    }
    target.expect_hit(380., 26., true, cx).await;
    shot!("diagnostics-stopped", Page::Server);
    let installed = handle
        .update(cx, |v, _, _| v.fixture_installation())
        .unwrap();
    if installed {
        handle
            .update(cx, |v, _, cx| v.request(Action::Start, cx))
            .unwrap();
        for _ in 0..100 {
            wait!(100);
            if handle.update(cx, |v, _, _| v.fixture_pid() > 0).unwrap() {
                break;
            }
        }
        let pid = handle.update(cx, |v, _, _| v.fixture_pid()).unwrap();
        assert_ne!(pid, 0);
        shot!("diagnostics-running", Page::Server);
        handle.update(cx, |v, _, cx| {
            v.request(Action::Update, cx);
            assert!(v.pending.is_none() && v.busy.is_none());
            v.fixture_offer(true, cx);
        }).unwrap();
        shot!("diagnostics-update", Page::Server);
        handle.update(cx, |v, _, cx| v.fixture_offer(false, cx)).unwrap();
        // Real server.info must bypass the destructive sheet only when the
        // holder-backed server can keep every terminal.
        handle.update(cx, |v, _, cx| {
            v.request(Action::Restart, cx);
            assert!(v.pending.is_none() && v.busy == Some(Action::Restart));
        }).unwrap();
        for _ in 0..140 {
            wait!(100);
            if handle.update(cx, |v, _, _| v.fixture_pid() != 0 && v.fixture_pid()!=pid && v.busy.is_none()).unwrap() {
                break;
            }
        }
        let previous=pid;
        let pid=handle.update(cx, |v, _, _| v.fixture_pid()).unwrap();
        assert!(pid!=0 && pid!=previous, "diagnostics did not restart the holder server");
        // Cancel the read before its continuation can approve an empty
        // server. Navigating away must also discard an outstanding review.
        handle.update(cx, |v, w, cx| {
            v.request(Action::Stop, cx);
            v.select(Page::Binary, w, cx);
            v.select(Page::Server, w, cx);
        }).unwrap();
        wait!(380);
        handle.update(cx, |v, _, _| {
            assert!(v.pending.is_none() && v.busy.is_none());
            assert_eq!(v.fixture_pid(), pid);
        }).unwrap();
        for (action, label) in [
            (Action::Update, "diagnostics-update-confirm"),
            (Action::Restart, "diagnostics-restart"),
            (Action::Stop, "diagnostics-stop"),
        ] {
            handle.update(cx, |v, _, cx| {
                v.fixture_warning(action, cx);
            }).unwrap();
            shot!(label, Page::Server);
            gpui::AnyWindowHandle::from(handle)
                .update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)
                })
                .unwrap();
            wait!(130);
            handle
                .update(cx, |v, _, _| {
                    assert!(v.pending.is_none());
                    assert_eq!(v.fixture_pid(), pid);
                })
                .unwrap();
        }
        handle
            .update(cx, |v, _, cx| {
                // An empty server needs no confirmation. The real request
                // must complete its background check before shutting down.
                v.request(Action::Stop, cx);
                assert!(v.pending.is_none());
            })
            .unwrap();
        for _ in 0..100 {
            wait!(100);
            if handle
                .update(cx, |v, _, _| v.fixture_pid() == 0 && v.busy.is_none())
                .unwrap()
            {
                break;
            }
        }
        handle
            .update(cx, |v, _, _| assert_eq!(v.fixture_pid(), 0))
            .unwrap();
        shot!("diagnostics-logs", Page::Server);
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("reconnect") {
            reconnect_roundtrip::verify(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),"Reconnect passed").unwrap();
            view.update_in(cx,|_,_,cx|cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("diagnostics") {
            handle.update(cx,|v,_,cx|v.fixture_status(serde_json::json!({}),Some("Could not connect to the local server."),None,cx)).unwrap();
            shot!("diagnostics-unavailable",Page::Server);
            macro_rules! diagnostic_key {
                ($key:expr) => {{
                    gpui::AnyWindowHandle::from(handle).update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx);
                    }).unwrap();
                    wait!(110);
                }};
            }
            let log = "server started\n第二行 · 状态\n".repeat(24);
            let previous = handle.update(cx, |v, _, cx| v.fixture_log(log.clone(), cx)).unwrap();
            wait!(200);
            let (x, y) = handle.update(cx, |v, _, _| v.fixture_text_point("server-log-text")).unwrap();
            // No intermediate move. Windows can deliver the final endpoint
            // with the release, even when the pointer crosses a soft wrap.
            target.send(WM_MOUSEMOVE, x, y, false);
            target.send(WM_LBUTTONDOWN, x, y, true);
            target.send(WM_LBUTTONUP, x + 38., y + 15., false);
            wait!(160);
            let part = handle.update(cx, |v, _, _| v.fixture_selection()).unwrap().unwrap();
            assert!(part.contains("started\n") && part.contains("第二"));
            diagnostic_key!("ctrl-a");
            // The green menu opens on hover without deselecting the log.
            let pointer = tile_roundtrip::FixturePointer::new(target);
            tile_roundtrip::activate(target, cx).await;
            target.send(WM_MOUSEMOVE, 72., 26., false);
            wait!(720);
            assert!(handle.update(cx, |v, _, _| v.fixture_tile_menu().0).unwrap());
            diagnostic_key!("right");
            assert_eq!(handle.update(cx, |v, _, _| v.fixture_tile_menu()).unwrap(), (true, true));
            diagnostic_key!("escape");
            handle.update(cx, |v, _, _| {
                assert!(!v.fixture_tile_menu().0);
                assert_eq!(v.fixture_selection(), Some(log));
            }).unwrap();
            target.send(WM_MOUSEMOVE, x, y, false);
            drop(pointer);
            diagnostic_key!("escape");
            handle.update(cx, |v, _, cx| {
                assert!(v.fixture_selection().is_none());
                v.fixture_log(previous, cx);
                v.fixture_status(serde_json::json!({}), None, Some(Action::Start), cx);
            }).unwrap();
            shot!("diagnostics-starting",Page::Server);
            let info=serde_json::json!({
                "version":"1.0.0", "protocol":1, "server_pid":424242, "uptime_seconds":312,
                "session_count":2,"window_count":3,"block_count":4,
                "mobile_url":"http://127.0.0.1:17777/mobile?token=fixture",
                "mobile_pairing":{"reason":"loopback_only","relay_state":"connecting"},
                "feishu_enabled":true,"feishu_state":"connected","feishu_bot_name":"Desk","feishu_bindings":3
            });
            handle.update(cx,|v,_,cx|v.fixture_status(info.clone(),None,Some(Action::Restart),cx)).unwrap();
            shot!("diagnostics-restarting",Page::Server);
            handle.update(cx,|v,_,cx|v.fixture_status(info,None,None,cx)).unwrap();
            shot!("diagnostics-pairing",Page::Server);
            let (x, y) = handle.update(cx, |v, _, _| v.fixture_text_point("Mobile Web")).unwrap();
            target.click(x, y);
            wait!(110);
            diagnostic_key!("ctrl-a");
            let selected = handle.update(cx, |v, _, _| v.fixture_selection()).unwrap();
            assert_eq!(selected.as_deref(), Some("http://127.0.0.1:17777/mobile"));
            diagnostic_key!("escape");
            target.send(WM_MOUSEMOVE, 100., 255., false);
            view.update_in(cx, |v, _, cx| {
                v.prefs.language=Language::SimplifiedChinese;
                v.prefs.dark_mode=true;
                v.prefs.motion=Motion::Off;
                cx.notify();
            }).unwrap();
            shot!("diagnostics-pairing-cn",Page::Server);
            handle.update(cx, |v, _, cx| {
                // fixture_installation restricts this to the private dev directory.
                assert!(v.fixture_installation());
                v.fixture_status(serde_json::json!({}), None, None, cx);
                v.fixture_log("scratch log".into(), cx);
                v.request(Action::Clear, cx);
                assert!(v.pending.is_none() && v.busy == Some(Action::Clear));
            }).unwrap();
            for _ in 0..50 {
                wait!(100);
                if handle.update(cx, |v, _, _| v.fixture_log_cleared()).unwrap() {
                    break;
                }
            }
            handle.update(cx, |v, _, cx| {
                assert!(v.fixture_log_cleared());
                v.request(Action::Clear, cx);
                assert!(v.pending.is_none() && v.busy.is_none());
            }).unwrap();
            shot!("diagnostics-clear-cn", Page::Server);
            view.update_in(cx, |v, _, cx| {
                v.prefs.language=Language::English;
                v.prefs.dark_mode=false;
                v.prefs.motion=Motion::Snappy;
                cx.notify();
            }).unwrap();
            wait!(200);
        }
    }
    target.click(84., 107.);
    for _ in 0..65 {
        wait!(100);
        if handle.update(cx, |v, _, _| v.hash.is_some()).unwrap() {
            break;
        }
    }
    handle
        .update(cx, |v, _, _| assert_eq!(v.hash.as_ref().unwrap().len(), 64))
        .unwrap();
    shot!("diagnostics-binary", Page::Binary);
    target.send(WM_MOUSEMOVE, 149., 306., false);
    target.send(WM_LBUTTONDOWN, 149., 306., true);
    target.send(WM_MOUSEMOVE, 360., 306., true);
    target.send(WM_LBUTTONUP, 360., 306., false);
    target.send(WM_MOUSEMOVE, 410., 26., false);
    wait!(350);
    handle
        .update(cx, |v, _, _| assert_eq!(v.sidebar, 220.))
        .unwrap();
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = true;
        v.prefs.language = Language::SimplifiedChinese;
        cx.notify();
    })
    .unwrap();
    shot!("diagnostics-binary-zh", Page::Binary);
    gpui::AnyWindowHandle::from(handle)
        .update(cx, |_, w, cx| {
            w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx)
        })
        .unwrap();
    for _ in 0..70 {
        wait!(120);
        if handle
            .update(cx, |v, _, _| v.fixture_samples() >= 4)
            .unwrap()
        {
            break;
        }
    }
    handle
        .update(cx, |v, _, _| {
            assert!(v.sampled);
            eprintln!("GPU diagnostic samples: {}", v.fixture_samples());
        })
        .unwrap();
    shot!("diagnostics-gpu-dark", Page::Gpu);
    view.update_in(cx, |v, _, cx| {
        v.prefs.dark_mode = false;
        v.prefs.language = Language::English;
        cx.notify();
    })
    .unwrap();
    shot!("diagnostics-gpu", Page::Gpu);
    target.click(49., 26.);
    wait!(500);
    assert_ne!(unsafe { IsIconic(hwnd as _) }, 0);
    // The tray and the workspace must both resolve the same native utility.
    cx.update(|_, cx| cx.defer(|cx| desktop::dispatch(TrayAction::OpenDiagnostics, cx)))
        .unwrap();
    wait!(1200);
    assert_eq!(unsafe { IsIconic(hwnd as _) }, 0);
    cx.update(|_, cx| {
        assert_eq!(
            cx.windows()
                .into_iter()
                .filter(|h| h.downcast::<diagnostics::Diagnostics>().is_some())
                .count(),
            1
        )
    })
    .unwrap();
    handle
        .update(cx, |v, _, _| {
            assert_eq!(v.page, Page::Server);
            assert!(!v.sampled);
        })
        .unwrap();
    target.click(26., 26.);
    wait!(650);
    assert!(handle.update(cx, |_, _, _| ()).is_err());
    view.update_in(cx, |v, _, cx| {
        assert_eq!(v.settings_page, initial);
        settings.update(cx, |_, w, cx| hotkey::show(w, cx)).unwrap();
    })
    .unwrap();
    wait!(450);
    eprintln!("Diagnostics: shortcut, isolated service, binary hash, resizing, GPU sampling, singleton, close and settings retention passed");
}

pub(super) fn run(window: &Window, cx: &mut Context<FugueWorkspace>) {
    use AppCommand::*;
    use crate::palette_options::Setting as Opt;
    cx.spawn_in(window, async move |view, cx| {
        let capture_mode = std::env::var("FUGUE_GPUI_CAPTURE").unwrap_or_default();
        if matches!(capture_mode.as_str(), "agents-tabs" | "agents-sidebar" | "agents-footer" | "agents-host-groups" | "agents-draft-sessions" | "agents-activity-rows" | "agents-visible-panes" | "agents-selection" | "agents-navigation" | "agents-preferences" | "agents-motion" | "agents-reading") {
            deck_tabs::verify(&view, cx).await;
            let message = match capture_mode.as_str() {
                "agents-reading" => "Agents reading passed",
                "agents-motion" => "Agents motion passed",
                "agents-preferences" => "Agents preferences passed",
                "agents-navigation" => "Agents navigation passed",
                "agents-selection" => "Agents selection passed",
                "agents-visible-panes" => "Agents visible panes passed",
                "agents-activity-rows" => "Agents activity rows passed",
                "agents-draft-sessions" => "Agents draft sessions passed",
                "agents-host-groups" => "Agents host groups passed",
                "agents-footer" => "Agents footer passed",
                "agents-sidebar" => "Agents sidebar passed",
                _ => "Agents tabs passed",
            };
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), message).unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "command-notice" {
            command_notice_roundtrip::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal command notice passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-drop") {
            native_drop::verify_composer(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Composer drop passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("terminal-drop") {
            native_drop::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal drop passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("workspace") {
            // Tab and focus probes restore the initial session. Finish with
            // cursor and caption movement, which replace the workspace.
            let hwnd = cx.update(|w, _| own_handle(w)).unwrap();
            tab_input_roundtrip::verify(&view, cx).await;
            focus_roundtrip::verify(&view, cx).await;
            host_roundtrip::live_terminal(&view, cx, true).await;
            cursor_roundtrip::verify(&view, cx).await;
            assert_eq!(cx.update(|w, _| own_handle(w)).unwrap(), hwnd);
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),
                "Workspace interaction checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("reconnect") {
            reconnect_roundtrip::verify(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),"Reconnect passed").unwrap();
            view.update_in(cx,|_,_,cx|cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("diagnostics") {
            view.update_in(cx,|v,_,cx|{
                v.prefs.follow_system=false;
                v.prefs.dark_mode=false;
                v.overlay=ActiveOverlay::Settings(Some(SettingsTab::Interface));
                cx.notify();
            }).unwrap();
            cx.background_executor().timer(Duration::from_millis(800)).await;
            diagnostic_states(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),"Diagnostics checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("topic-routing") {
            FugueWorkspace::exercise_routes(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Topic routing checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("webcommands"|"1")) {
            web_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("webcommands") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Web Shell palette checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("schemes"|"1")) {
            schemes_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("schemes") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Theme checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("permissions"|"1")) {
            permissions_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("permissions") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Permissions checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("onboarding"|"1")) {
            onboarding_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("onboarding") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Onboarding checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("pickers"|"1")) {
            picker_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("pickers") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Palette pickers checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("values"|"1")) {
            value_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("values") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Palette values checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("outside"|"1")) {
            outside_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("outside") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Outside input checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("tab-input"|"1")) {
            tab_input_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("tab-input") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab input checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("scroll-tabs"|"1")) {
            strip_scroll::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("scroll-tabs") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab scroll checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("peer-tabs"|"1")) {
            peer_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("peer-tabs") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Peer tab checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("titles") {
            titles_roundtrip::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal title checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("caption-focus") {
            cursor_roundtrip::caption_focus(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Caption focus passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("cursor" | "cursor-history" | "glyphs")) {
            cursor_roundtrip::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Cursor checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("ime") {
            ime_roundtrip::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal IME passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("sliders") {
            slider_roundtrip::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Settings sliders passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("badges") {
            badge_roundtrip::verify(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Window and tray badges passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("status"|"1")) {
            status_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("status") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Local status checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("notices"|"1")) {
            notice_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("notices") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal notification checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("catalog"|"1")) {
            catalog_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("catalog") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Palette catalog checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("shared"|"1")) {
            shared_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("shared") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Shared preference checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("groups"|"1")) {
            groups_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("groups") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Session header checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("toolbar"|"1")) {
            toolbar_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("toolbar") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Toolbar checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("preview"|"1")) {
            preview_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("preview") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab preview checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("lift"|"1")) {
            lift_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("lift") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab lift checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("attention"|"1")) {
            attention_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("attention") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab attention checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("keymap"|"1")) {
            keymap_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("keymap") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Lua keymap checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("restore-agent") {
            restore_agent::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Agent restore passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("find-agent" | "find-history")) {
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("find-history") {
                find_history::verify(&view, cx).await;
            }
            find_agent::verify(&view,cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Saved agent history checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("activity-panel"|"1")) {
            panel_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("activity-panel") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Horizontal activity checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("server-labels") {
            server_labels::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Server label checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("shortcut-groups"|"1")) {
            shortcut_groups_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("shortcut-groups") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Shortcut group checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("tab-keys"|"1")) {
            tab_keys_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("tab-keys") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Tab key checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("pane-keys"|"1")) {
            pane_keys_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("pane-keys") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Pane key checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("float-drag"|"float-tip"|"1")) {
            float_drag_roundtrip::verify(&view,cx).await;
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("float-drag"|"float-tip")) {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Floating pointer checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("divider"|"1")) {
            divider_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("divider") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Divider checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("sidebar-resize"|"1")) {
            sidebar_resize_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("sidebar-resize") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Sidebar resize checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("session-targets") {
            session_targets::verify(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Session host checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("offline"|"1")) {
            offline_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("offline") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Offline host checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("footer"|"1")) {
            footer_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("footer") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Sidebar filter checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("activity-list"|"1")) {
            activity_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("activity-list") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Activity checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("pane-motion"|"1")) {
            pane_motion_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("pane-motion") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Pane motion checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("prompts"|"1")) {
            prompts_roundtrip::verify(&view,cx).await;
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("prompts") {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Prompt checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        let capture_mode = std::env::var("FUGUE_GPUI_CAPTURE").unwrap_or_default();
        if capture_mode == "directory-keys" {
            directory_keys(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Directory keys passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "pane-topics" {
            host_roundtrip::pane_topics(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Pane topics passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "menu-scroll" {
            preview_roundtrip::long_menu(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Menu scroll passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "zoom-focus" {
            host_roundtrip::zoom_focus(&view, cx).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Zoom focus passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "keys-live" {
            host_roundtrip::local_terminal(&view, cx).await;
        }
        if matches!(capture_mode.as_str(), "focus" | "keys-live" | "1") {
            focus_roundtrip::verify(&view,cx).await;
            if capture_mode != "1" {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Focus checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if capture_mode == "composer" || (capture_mode == "pty" && std::env::var_os("FUGUE_TEST_CODEX").is_some()) {
            composer_roundtrip::verify(&view, cx).await;
            if capture_mode == "composer" {
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Draft checks passed").unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
        }
        if capture_mode == "pty" {
            host_roundtrip::live_terminal(&view, cx, false).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Live TUI checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if capture_mode == "file-menu" {
            cx.background_executor().timer(Duration::from_millis(550)).await;
            let target = cx.update(|win, _| LightTarget::new(win)).unwrap();
            let _pointer = tile_roundtrip::FixturePointer::new(target);
            tile_roundtrip::activate(target, cx).await;
            tile_roundtrip::file_menu(&view, cx, target).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "File menu checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("window-list") {
            cx.background_executor().timer(Duration::from_millis(550)).await;
            let target = cx.update(|win,_|LightTarget::new(win)).unwrap();
            let _pointer=tile_roundtrip::FixturePointer::new(target);
            tile_roundtrip::window_list(&view,cx,target).await;
            std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Window menu checks passed").unwrap();
            view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
            return;
        }
        let mut original_width=0.;
        let mut moving_pane:Option<Arc<TerminalPane>>=None;
        let mut moving_target=None;
        let mut original_grid=None;
        let mut mirror:Option<gpui::WindowHandle<FugueWorkspace>>=None;
        let mut presentation=None;
        // Replay the shared macOS captures in their normal order, including
        // setup and teardown for the relay, pane menu and floating workspace.
        let comparing = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("baselines");
        let references = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../macos/Tests/Regression/baselines");
        for (name, actions) in [
            ("main-light", &[][..]),
            ("lights-hover", &[]),
            ("lights-pressed", &[]),
            ("lights-cancel", &[]),
            ("lights-option", &[]),
            ("lights-fullscreen", &[]),
            ("lights-exit", &[]),
            ("maximized", &[]),
            ("restored", &[]),
            ("gesture-left",&[NewTab,SplitColumns,TabStyleLeft,TogglePreserveWidth]),
            ("gesture-hidden",&[]),
            ("gesture-revealed",&[]),
            ("gesture-right",&[TogglePreserveWidth,TabStyleRight]),
            ("gesture-right-hidden",&[]),
            ("gesture-zoom",&[]),
            ("gesture-restore",&[]),
            ("gesture-disabled",&[ToggleTrackpadGestures]),
            ("gesture-editor",&[]),
            ("gesture-editor-off",&[ToggleMatchBackgrounds]),
            ("pane-border-single", &[TogglePaneBorder]),
            ("pane-border-right", &[NewTab,SplitColumns]),
            ("pane-border-left", &[FocusPane(Direction::Left)]),
            ("pane-border-move", &[]),
            ("pane-border-moved", &[FocusPane(Direction::Right)]),
            ("pane-border-instant", &[FocusPane(Direction::Left)]),
            ("pane-border-zoom", &[ZoomPane]),
            ("pane-border-float", &[ZoomPane,ToggleFloating]),
            ("pane-border-palette", &[OpenCommandPalette]),
            ("pane-action-left", &[NewTab]),
            ("pane-action-up", &[]),
            ("pane-action-focus", &[]),
            ("pane-action-move", &[]),
            ("pane-action-best-fit", &[]),
            ("pane-action-split-search", &[CloseTab,NewTab,SplitColumns,OpenCommandPalette]),
            ("pane-action-move-search", &[OpenCommandPalette]),
            ("pane-transfer-new", &[NewTab,SplitColumns,OpenCommandPalette]),
            ("pane-transfer-picker", &[OpenCommandPalette]),
            ("pane-transfer-filtered", &[]),
            ("pane-transfer-empty", &[]),
            ("pane-transfer-back", &[]),
            ("pane-transfer-joined", &[]),
            ("pane-transfer-zh", &[ToggleFloating,NewTab,MovePaneToTab]),
            ("pane-transfer-floating", &[]),
            ("close-target", &[NewTab,SplitColumns]),
            ("close-confirm-pane",&[]),
            ("close-confirm-tab",&[CloseTab]),
            ("close-confirm-session",&[CloseSession]),
            ("close-confirm-window",&[]),
            ("close-confirm-quit",&[QuitFugue]),
            ("close-confirm-others",&[CloseOtherPanes]),
            ("close-confirm-zh",&[]),
            ("close-confirm-tabs",&[]),
            ("close-kept",&[]),
            ("tab-mirror-window", &[]),
            ("tab-mirror-source", &[]),
            ("palette-shortcut-page",&[OpenCommandPalette]),
            ("shortcut-recording",&[]),
            ("shortcut-conflict",&[]),
            ("pane-menu-single", &[]),
            ("palette-agent-relay", &[]),
            ("pane-menu-partner",&[]),
            ("pane-menu-zoomed",&[ZoomPane]),
            ("palette-go-to-directory", &[]),
            ("palette-status-page",&[ChangeStatus(Status::Blocked)]),
            ("find-bar", &[Find]),
            ("palette-theme-page", &[ChangeTheme]),
            ("main-dark", &[ToggleColorScheme]),
            // The macOS theme-dark-merino scenario changes the tab position
            // before opening Change Theme, and keeps it on the left after Esc.
            ("theme-page-dark", &[TabStyleLeft, ChangeTheme]),
            ("theme-merino-dark", &[]),
            ("tabs-left-dark", &[TabStyleLeft]),
            ("tabs-left", &[ToggleColorScheme]),
            ("sidebar-hidden", &[ToggleSidebar]),
            ("tabs-right", &[TabStyleRight]),
            ("unseen-dot-left", &[TabStyleLeft, NewTab]),
            ("unseen-dot-left-dark", &[ToggleColorScheme]),
            ("tabs-above-three", &[ToggleColorScheme, TabStyleAbove, NewTab]),
            ("tabs-left-three", &[TabStyleLeft]),
            ("floating", &[TabStyleAbove, CloseTab, CloseTab, SplitColumns, ToggleFloating]),
            ("floating-moved", &[]),
            ("floating-resized", &[]),
            ("floating-split", &[SplitRows]),
            ("floating-zoomed", &[ZoomPane]),
            ("floating-minimized", &[ZoomPane,ClosePane]),
            ("floating-restored", &[]),
            ("floating-docked", &[]),
            ("floating-new", &[NewFloatingPane]),
            ("split-three", &[ClosePane,SplitRows]),
            ("zoomed", &[ZoomPane]),
            ("pane-compact", &[ZoomPane]),
            ("headers-hidden", &[]),
            ("activity-split-rollup", &[TabStyleLeft, NewTab]),
            ("activity", &[CloseTab,TabStyleAbove]),
            ("palette-root", &[OpenCommandPalette]),
            ("palette-host-session", &[OpenCommandPalette]),
            ("palette-host-remote", &[]),
            ("palette-host-add", &[OpenCommandPalette,AddRemoteHost]),
            ("palette-host-link", &[]),
            ("palette-host-connecting", &[]),
            ("palette-host-retry", &[]),
            ("palette-host-edit", &[OpenCommandPalette,EditRemoteHost]),
            ("palette-host-empty", &[EditRemoteHost]),
            ("palette-host-zh", &[NewSessionOnHost]),
            ("palette-host-move", &[NewTab,NewFloatingPane,MoveTabTo]),
            ("palette-host-return", &[MoveTabTo]),
            ("palette-search-change-t", &[OpenCommandPalette]),
            ("palette-option-font", &[Preference(Opt::Font)]),
            ("palette-option-face", &[Preference(Opt::Face)]),
            ("palette-option-count", &[Preference(Opt::Count)]),
            ("palette-option-color", &[Preference(Opt::IconColor)]),
            ("palette-option-shell", &[Preference(Opt::Shell)]),
            ("palette-option-line", &[Preference(Opt::Height)]),
            ("palette-option-invalid", &[]),
            ("palette-option-typed", &[Preference(Opt::Height)]),
            ("palette-option-spacing", &[Preference(Opt::Spacing)]),
            ("palette-option-padding", &[Preference(Opt::Horizontal)]),
            ("palette-option-extend", &[Preference(Opt::PaddingColor)]),
            ("palette-option-selection", &[Preference(Opt::Background)]),
            ("palette-option-copy", &[Preference(Opt::Copy)]),
            ("palette-option-effects", &[Preference(Opt::Shader)]),
            ("palette-option-links", &[Preference(Opt::Links)]),
            ("palette-option-motion", &[Preference(Opt::Animation)]),
            ("palette-option-position", &[Preference(Opt::Position)]),
            ("palette-option-sidebar", &[TabStyleLeft,Preference(Opt::SidebarSize)]),
            ("palette-option-language", &[TabStyleAbove,Preference(Opt::Language)]),
            ("palette-option-zh", &[Preference(Opt::IconColor)]),
            ("grid-inset-header", &[NewTab]),
            ("grid-inset-no-header", &[TogglePaneHeaders]),
            ("grid-inset-background", &[TogglePaneHeaders]),
            ("palette-option-notice", &[]),
            ("language-chinese-palette", &[OpenCommandPalette]),
            ("palette-no-results", &[OpenCommandPalette]),
            ("session-switcher", &[OpenSessionSwitcher]),
            ("palette-blink", &[CursorBlink]),
            ("palette-rename-session", &[RenameSession]),
            ("palette-rename-pane", &[RenamePane]),
            ("pane-renamed", &[]),
            ("palette-font-size-empty", &[SetFontSize]),
            ("palette-font-size-invalid", &[]),
            ("font-size-14", &[SetFontSize]),
            ("palette-app-icon",&[Preference(Opt::AppIcon)]),
            ("palette-icon-visibility",&[Preference(Opt::AppIconVisibility)]),
            ("palette-startup",&[OpenCommandPalette]),
            ("palette-keep-running",&[OpenCommandPalette]),
            ("settings-interface", &[FontReset, OpenSettings]),
            ("settings-search-font", &[]),
            ("settings-search-selected", &[]),
            ("settings-search-spacing", &[]),
            ("settings-search-terminal", &[]),
            ("settings-search-back", &[]),
            ("settings-search-origin", &[]),
            ("settings-search-forward", &[]),
            ("settings-search-cursor", &[]),
            ("settings-search-advanced", &[]),
            ("settings-search-pane", &[]),
            ("settings-border-active", &[]),
            ("settings-border-choices", &[]),
            ("settings-border-custom", &[]),
            ("settings-border-transition", &[]),
            ("settings-border-padding", &[]),
            ("settings-search-shortcut", &[]),
            ("settings-search-feishu", &[]),
            ("settings-search-empty", &[]),
            ("settings-search-range",&[]),
            ("settings-search-drag",&[]),
            ("settings-search-long",&[]),
            ("settings-search-preedit",&[]),
            ("settings-search-zh", &[]),
            ("settings-interface-colors", &[]),
            ("settings-interface-glass", &[]),
            ("settings-interface-sidebar", &[]),
            ("settings-interface-window",&[]),
            ("settings-interface-swipe",&[]),
            ("settings-interface-swipe-alt",&[]),
            ("settings-interface-disabled",&[]),
            ("settings-interface-panes",&[]),
            ("settings-interface-motion",&[]),
            ("settings-interface-icon",&[]),
            ("settings-interface-icon-bright",&[]),
            ("settings-interface-icon-twilight",&[]),
            ("settings-interface-icon-menu",&[]),
            ("settings-interface-icon-taskbar",&[]),
            ("settings-interface-icon-tray",&[]),
            ("settings-interface-icon-dark",&[ToggleColorScheme]),
            ("settings-interface-icon-zh",&[ToggleColorScheme]),
            ("settings-interface-language",&[]),
            ("settings-interface-zh",&[]),
            ("settings-interface-startup",&[]),
            ("settings-interface-startup-hidden",&[ToggleShowWindowOnLaunch]),
            ("settings-interface-startup-both",&[ToggleShowWindowOnLaunch,ToggleKeepRunning]),
            ("settings-interface-startup-keep",&[ToggleShowWindowOnLaunch]),
            ("settings-interface-startup-zh",&[]),
            ("settings-interface-startup-dark",&[ToggleColorScheme]),
            ("settings-interface-dark", &[ToggleColorScheme]),
            ("settings-themes", &[ToggleColorScheme]),
            ("settings-themes-dark", &[ToggleColorScheme]),
            ("settings-themes-menu", &[ToggleColorScheme]),
            ("settings-themes-chroma", &[]),
            ("settings-themes-editor", &[]),
            ("settings-themes-invalid", &[]),
            ("settings-themes-custom", &[]),
            ("settings-themes-conflict", &[]),
            ("settings-terminal", &[]),
            ("language-chinese-settings", &[]),
            ("settings-terminal-fonts", &[]),
            ("settings-terminal-filter", &[]),
            ("settings-terminal-empty", &[]),
            ("settings-terminal-style", &[]),
            ("settings-terminal-size", &[]),
            ("settings-terminal-14", &[]),
            ("settings-terminal-advanced", &[]),
            ("settings-terminal-leading", &[]),
            ("settings-terminal-fallback", &[]),
            ("settings-terminal-added", &[]),
            ("settings-terminal-cursor", &[]),
            ("settings-terminal-blink", &[]),
            ("settings-terminal-custom", &[]),
            ("settings-terminal-effects", &[]),

            ("settings-shortcuts", &[]),
            ("settings-shortcuts-selection",&[]),
            ("settings-shortcuts-ime",&[]),
            ("settings-integrations",&[]),
            ("settings-schedules",&[]),
            ("settings-integrations-manual",&[]),
            ("settings-integrations-manual-ime",&[]),
            ("settings-integrations-manual-selection",&[]),
            ("settings-integrations-qr",&[]),
            ("settings-integrations-dark",&[]),
            ("settings-integrations-scan-start",&[]),
            ("settings-integrations-scan-failed",&[]),
            ("settings-integrations-qr-zh",&[]),
            ("settings-integrations-feishu-change",&[]),
            ("settings-integrations-feishu-change-editor",&[]),
            ("settings-schedules-paused",&[]),
            ("settings-schedules-unsupported",&[]),
            ("settings-integrations-unsupported",&[]),
            ("settings-integrations-feishu-unsupported",&[]),
            ("settings-integrations-connected",&[]),
            ("settings-integrations-feishu-top",&[]),
            ("settings-integrations-feishu-oauth",&[]),
            ("settings-integrations-feishu-waiting",&[]),
            ("settings-integrations-feishu-paused",&[]),
            ("settings-integrations-feishu-missing",&[]),
            ("settings-integrations-feishu-grant",&[]),
            ("settings-integrations-feishu-checking",&[]),
            ("settings-integrations-feishu-unavailable",&[]),
            ("settings-integrations-feishu-unchecked",&[]),
            ("settings-integrations-feishu-grant-start",&[]),
            ("settings-integrations-feishu-grant-failed",&[]),
            ("settings-integrations-feishu-grant-verified",&[]),
            ("settings-integrations-feishu-collaborators",&[]),
            ("settings-integrations-feishu-advanced",&[]),
            ("settings-integrations-feishu-groups",&[]),
            ("settings-integrations-feishu-invalid",&[]),
            ("settings-integrations-feishu-draft",&[]),
            ("settings-integrations-feishu-preview",&[]),
            ("settings-integrations-feishu-failed",&[]),
            ("settings-integrations-feishu-zh",&[]),
            ("settings-integrations-feishu-dark",&[]),
            ("settings-schedules-connected",&[]),
            ("settings-schedules-defaults-clean",&[]),
            ("settings-schedules-defaults-mode",&[]),
            ("settings-schedules-defaults-group",&[]),
            ("settings-schedules-defaults-menu",&[]),
            ("settings-schedules-defaults-long",&[]),
            ("settings-schedules-defaults-unknown",&[]),
            ("settings-schedules-defaults-saved",&[]),
            ("settings-schedules-defaults-dirty",&[]),
            ("settings-schedules-defaults-reset",&[]),
            ("settings-schedules-defaults-invalid",&[]),
            ("settings-schedules-defaults-title",&[]),
            ("settings-schedules-defaults-checking",&[]),
            ("settings-schedules-defaults-failed-zh",&[]),
            ("settings-schedules-defaults-disabled-dark",&[]),
            ("settings-schedules-editor",&[]),
            ("settings-schedules-selection",&[]),
            ("settings-schedules-pickers",&[]),
            ("settings-schedules-group",&[]),
            ("settings-schedules-prompt",&[]),
            ("settings-schedules-prompt-ime",&[]),
            ("settings-schedules-prompt-long",&[]),
            ("settings-schedules-reminder",&[]),
            ("settings-schedules-script",&[]),
            ("settings-schedules-validation",&[]),
            ("settings-schedules-trigger-once",&[]),
            ("settings-schedules-trigger-once-zh",&[]),
            ("settings-schedules-trigger-macro",&[]),
            ("settings-schedules-trigger-interval-dark",&[]),
            ("settings-schedules-trigger-fallback",&[]),
            ("settings-schedules-trigger-title-error",&[]),
            ("settings-schedules-trigger-zone-error",&[]),
            ("settings-schedules-trigger-range",&[]),
            ("settings-schedules-trigger-once-error",&[]),
            ("settings-schedules-trigger-interval-error",&[]),
            ("settings-schedules-trigger-corrected",&[]),
            ("settings-schedules-trigger-agent",&[]),
            ("settings-schedules-new-zh",&[]),
            ("settings-schedules-delete",&[]),
            ("settings-schedules-ledger",&[]),
            ("settings-schedules-ledger-zh",&[]),
            ("settings-schedules-empty",&[]),
            ("settings-schedules-runs",&[]),
            ("settings-schedules-runs-zh",&[]),
            ("settings-schedules-runs-dark",&[]),
            ("settings-schedules-runs-empty",&[]),
            ("settings-schedules-runs-live",&[]),
            ("settings-schedules-runs-range",&[]),
            ("settings-schedules-delete-dismiss",&[]),
            ("settings-schedules-error",&[]),
            ("settings-schedules-chinese",&[]),
            ("settings-remoteHosts", &[]),
            ("settings-remoteHosts-reading",&[]),
            ("settings-remoteHosts-dark",&[]),
            ("settings-remoteHosts-chinese",&[]),
            ("settings-remoteHosts-range",&[]),
            ("settings-remoteHosts-token",&[]),
            ("settings-remoteHosts-name",&[]),
            ("settings-remoteHosts-invalid",&[]),
            ("settings-remoteHosts-draft",&[]),
            ("settings-remoteHosts-deploy",&[]),
            ("settings-remoteHosts-lan",&[]),
            ("settings-remoteHosts-loopback",&[]),
            ("settings-remoteHosts-loopback-fixed",&[]),
            ("settings-remoteHosts-lan-saving",&[]),
            ("settings-remoteHosts-lan-rejected",&[]),
            ("settings-remoteHosts-directory",&[]),
            ("settings-remoteHosts-directory-dark",&[]),
            ("settings-remoteHosts-directory-chinese",&[]),
            ("settings-remoteHosts-directory-empty",&[]),
            ("settings-remoteHosts-directory-loading",&[]),
            ("settings-remoteHosts-directory-refreshing",&[]),
            ("settings-remoteHosts-directory-unavailable",&[]),
            ("settings-remoteHosts-connected",&[]),
            ("settings-remoteHosts-failed",&[]),
            ("settings-remoteHosts-locked",&[]),
            ("settings-remoteHosts-remove",&[]),
            ("settings-remoteHosts-add",&[]),
            ("settings-remoteHosts-qr-menu",&[]),
            ("settings-remoteHosts-imported",&[]),
            ("settings-remoteHosts-bare-address",&[]),
            ("settings-remoteHosts-edit",&[]),
            ("settings-remoteHosts-offline",&[]),
            ("settings-notifications",&[]),
            ("settings-developer", &[]),
        ] {
            if comparing && !references.join(format!("{name}.png")).is_file()
                && !matches!(name, "maximized" | "restored" | "pane-menu-single"
                    | "pane-menu-partner" | "pane-menu-zoomed" | "floating-moved"
                    | "floating-resized" | "floating-split" | "floating-zoomed"
                    | "floating-minimized" | "floating-restored" | "floating-docked"
                    | "floating-new")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("typography")
                && !name.starts_with("settings-terminal")
                && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-themes"|"language-chinese-settings"|"settings-shortcuts"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("navigation")
                && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-interface-dark"|"settings-themes"|"settings-terminal"|"language-chinese-settings"|"settings-shortcuts"|"settings-integrations"|"settings-schedules"|"settings-remoteHosts"|"settings-notifications"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("selection")
                && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-terminal"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("history")
                && !matches!(name,"main-light"|"find-bar"|"settings-interface"|"settings-terminal"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("find")
                && !matches!(name,"main-light"|"find-bar"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("switcher")
                && !matches!(name,"main-light"|"session-switcher"|"settings-interface"|"settings-developer"){continue}
            // Exercise every shared palette shell in one window. The pane
            // menu steps create and clean up the local echo handoff fixture.
            let palette_style = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("palette-style");
            if palette_style && !name.starts_with("palette-host-") && !matches!(name,
                "main-light" | "palette-shortcut-page" | "pane-menu-single" | "palette-agent-relay"
                | "pane-menu-partner" | "pane-menu-zoomed" | "palette-go-to-directory"
                | "palette-status-page" | "palette-theme-page" | "main-dark" | "theme-page-dark"
                | "palette-root" | "palette-search-change-t" | "language-chinese-palette"
                | "palette-no-results" | "palette-blink" | "palette-rename-session"
                | "palette-rename-pane" | "pane-renamed" | "palette-font-size-empty"
                | "palette-font-size-invalid" | "settings-interface" | "settings-developer"
            ) { continue; }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("palette")
                && !matches!(name,"main-light"|"palette-root"|"palette-search-change-t"|"palette-no-results"|"language-chinese-palette"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("about")
                && !matches!(name,"main-light"|"settings-interface"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("split")
                && !matches!(name,"main-light"|"settings-interface"|"settings-interface-dark"|"settings-themes"|"settings-integrations"|"settings-remoteHosts"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("tab-strip")
                && !matches!(name,"main-light"|"maximized"|"restored"|"palette-theme-page"|"main-dark"|"theme-page-dark"|"theme-merino-dark"|"tabs-left-dark"|"tabs-left"|"sidebar-hidden"|"tabs-right"|"unseen-dot-left"|"unseen-dot-left-dark"|"tabs-above-three"|"tabs-left-three"|"floating"|"floating-moved"|"floating-resized"|"floating-split"|"floating-zoomed"|"floating-minimized"|"floating-restored"|"floating-docked"|"floating-new"|"split-three"|"zoomed"|"pane-compact"|"headers-hidden"|"activity-split-rollup"|"activity"|"palette-root"|"palette-blink"|"palette-rename-session"|"palette-rename-pane"|"pane-renamed"|"palette-font-size-empty"|"palette-font-size-invalid"|"font-size-14"|"settings-interface"|"settings-developer"){continue}
            if matches!(capture_mode.as_str(), "tiles" | "window-menus") && !matches!(name,"main-light"|"settings-interface"){continue}
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("traffic"|"utilities"))
                && !name.starts_with("lights-") && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-interface-dark"|"settings-themes"|"settings-shortcuts"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("line") &&
                !name.starts_with("settings-search-") && !name.starts_with("settings-remoteHosts") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-shortcuts"|"settings-shortcuts-selection"|"settings-shortcuts-ime"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("icon") &&
                !name.starts_with("settings-interface") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"palette-app-icon"|"palette-icon-visibility"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("startup") &&
                !name.starts_with("settings-interface-startup") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"palette-startup"|"palette-keep-running"|"settings-interface"|"settings-interface-dark"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("settings") &&
                !name.starts_with("settings-") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"language-chinese-settings"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("interface") &&
                !name.starts_with("settings-interface") && !name.starts_with("gesture-") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"settings-integrations"|"settings-remoteHosts"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("feishu") &&
                !name.starts_with("settings-integrations") && name != "settings-schedules-unsupported" &&
                !matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-schedules"|"settings-remoteHosts"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("border") &&
                !name.starts_with("pane-border-") && !name.starts_with("settings-border-") && !name.starts_with("settings-search-") &&
                !matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("search")
                && !name.starts_with("settings-search-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("confirmation")
                && !name.starts_with("close-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("transfer")
                && !name.starts_with("pane-transfer-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("panes")
                && !name.starts_with("pane-action-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("options")
                && !name.starts_with("grid-inset-")&&!name.starts_with("palette-option-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"palette-search-change-t"|"language-chinese-palette"|"palette-no-results"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("host-palette")
                && !name.starts_with("palette-host-")&&!matches!(name,"main-light"|"maximized"|"restored"|"palette-root"|"palette-search-change-t"|"language-chinese-palette"|"palette-no-results"|"settings-interface"|"settings-developer"){continue}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("host-live")
                && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-remoteHosts"|"settings-developer"){continue;}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agent-hooks")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface" | "settings-developer") { continue; }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agent-settings")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-integrations" | "settings-developer") { continue; }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("hosts")
                && !name.starts_with("settings-remoteHosts")
                && !name.starts_with("settings-integrations-manual")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-integrations" | "settings-integrations-dark" | "settings-integrations-qr"
                    | "settings-integrations-qr-zh" | "settings-schedules" | "settings-notifications"
                    | "settings-developer")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("fonts")
                && !name.starts_with("settings-terminal")&&!matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-interface-dark"|"settings-themes"|"language-chinese-settings"|"settings-shortcuts"|"settings-developer"){
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("themes")
                && !name.starts_with("settings-themes")&&!name.starts_with("settings-interface")&&!matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-interface-dark"|"settings-developer"){
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("web")
                && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-integrations"|"settings-developer"){continue;}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("picker-focus")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-schedules-defaults-mode" | "settings-schedules-pickers"
                    | "settings-developer")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("service-pickers")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-integrations" | "settings-schedules"
                    | "settings-integrations-manual" | "settings-integrations-manual-ime"
                    | "settings-integrations-manual-selection" | "settings-integrations-qr"
                    | "settings-integrations-qr-zh" | "settings-schedules-pickers"
                    | "settings-schedules-trigger-agent" | "settings-developer")
                && !name.starts_with("settings-schedules-defaults-")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("schedule-editor")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-integrations-manual-selection" | "settings-integrations-manual-ime"
                    | "settings-schedules-editor" | "settings-schedules-selection" | "settings-schedules-pickers"
                    | "settings-schedules-group" | "settings-schedules-reminder" | "settings-schedules-script"
                    | "settings-schedules-validation" | "settings-schedules-new-zh" | "settings-developer")
                && !name.starts_with("settings-schedules-trigger-")
                && !name.starts_with("settings-schedules-prompt")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("schedule-history")
                && !matches!(name, "main-light" | "maximized" | "restored" | "settings-interface"
                    | "settings-schedules-runs-range" | "settings-schedules-delete-dismiss"
                    | "settings-developer")
            {
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("task-sheet")
                && !name.starts_with("settings-schedules") && !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-developer"){continue;}
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("services")
                && !name.starts_with("settings-integrations")&&!name.starts_with("settings-schedules")&&!matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-terminal"|"settings-remoteHosts"|"settings-notifications"|"settings-developer"){
                continue;
            }
            if let Ok(mode @ ("keyboard"|"shell"|"paths"|"restore"|"header"|"numeric")) = std::env::var("FUGUE_GPUI_CAPTURE").as_deref() {
                if !matches!(name,"main-light"|"maximized"|"restored"|"settings-interface"|"settings-terminal"|"settings-developer")
                    && !(mode == "paths" && name == "palette-go-to-directory") { continue; }
            }
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("relay"|"context"))
                && !matches!(name,"main-light"|"maximized"|"restored"|"pane-menu-single"|"pane-menu-partner"|"pane-menu-zoomed"|"palette-agent-relay"|"settings-interface"|"settings-developer"){
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("keys")
                && !matches!(name,"main-light"|"maximized"|"restored"|"palette-shortcut-page"|"shortcut-recording"|"shortcut-conflict"|"settings-interface"|"settings-shortcuts"|"settings-shortcuts-selection"|"settings-shortcuts-ime"|"settings-developer"){
                continue;
            }
            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("windows") &&
                !matches!(name, "main-light" | "maximized" | "restored" | "tab-mirror-window" | "tab-mirror-source" | "palette-go-to-directory" | "palette-status-page" | "settings-notifications" | "settings-interface" | "settings-interface-dark" | "settings-themes" | "settings-developer") {
                continue;
            }
            if matches!(name,"session-switcher"|"find-bar") {
                if !cx.update(|w,_|w.is_window_active()).unwrap() {
                    cx.update(|w,_|w.activate_window()).unwrap();
                    cx.background_executor().timer(Duration::from_millis(580)).await;
                }
            }
            // The macOS search-ranking scenario reaches its empty result
            // after checking move commands in a vertical two-pane split.
            let mut added_for_search = None;
            view.update_in(cx, |this, window, cx| {
                if name == "palette-no-results" {
                    let session = this.active_session_mut().unwrap();
                    if session.active_tab().unwrap().pane_ids().len() == 1 {
                        session.split_focused(SplitAxis::Columns).unwrap();
                        added_for_search = Some(session.focused_pane().unwrap().id);
                    }
                }
                if name == "main-light" {
                    this.prefs = FuguePreferences::default();
                    // Preserve the capture-only cursor policy set at startup.
                    // The Mac blink preset fixture starts on Off, then wraps to Slow.
                    this.prefs.blink_ms = 0;
                    this.prefs.follow_system = false;
                    this.prefs.language = Language::English;
                    this.prefs.dark_mode = false;
                    this.active_session_mut().unwrap().name = "regression".into();
                }
                if name=="pane-menu-single" {
                    let base=FuguePreferences::config_path().with_file_name("handoff-fixture");
                    std::fs::create_dir_all(&base).unwrap();
                    this.active_session_mut().unwrap().new_tab_at(Some(base.to_string_lossy().into_owned())).unwrap();
                    assert_eq!(*this.focused_pane().unwrap().cwd.lock().unwrap(),base.to_string_lossy());
                }
                if name=="palette-go-to-directory" {
                    let base=FuguePreferences::config_path().with_file_name("fixture");
                    for child in ["alpha","beta","gamma"]{std::fs::create_dir_all(base.join(child)).unwrap();}
                    this.active_session_mut().unwrap().new_tab_at(Some(base.to_string_lossy().into_owned())).unwrap();
                }
                if name == "palette-theme-page" {
                    let pane = this.focused_pane().unwrap();
                    // Use literal visible prompt text from the isolated shell.
                    let cells = pane.snapshot_lines(&this.selected_theme(), this.prefs.terminal_colors).0;
                    let needle = cells.iter().flat_map(|row| row.cells.iter()).find(|cell| cell.ch.is_alphanumeric()).unwrap().ch.to_string();
                    let mut search=pane.search(&needle);
                    assert!(search.total()>0);
                    search.step(-1);
                    search.step(1);
                    assert_eq!(search.selected,0);
                }
                if name == "main-dark" { this.overlay = ActiveOverlay::None; }
                if name=="close-confirm-pane"{
                    let s=this.active_session().unwrap();
                    assert_eq!(s.tabs.len(),2);
                    for (id,phase) in s.tabs[1].pane_ids().into_iter().zip([Phase::Working,Phase::Blocked]){
                        let mut a=BlockActivity::idle(0);
                        a.phase=phase;a.seen=false;
                        *s.panes[&id].activity.lock().unwrap()=Some(a);
                    }
                }
                if name=="close-confirm-zh"{
                    this.prefs.language=Language::SimplifiedChinese;
                    this.prefs.dark_mode=true;
                    this.execute_command(CloseOtherPanes,window,cx);
                }
                if name=="close-confirm-tabs"{
                    this.prefs.language=Language::English;
                    this.prefs.dark_mode=false;
                    let s=this.active_session_mut().unwrap();
                    assert_eq!(s.tabs[1].pane_ids().len(),1);
                    let mut a=BlockActivity::idle(0);a.phase=Phase::Done;a.seen=false;
                    *s.focused_pane().unwrap().activity.lock().unwrap()=Some(a);
                    s.selected_tab=s.tabs[0].id;
                    this.execute_command(CloseOtherTabs,window,cx);
                }
                if name=="close-kept"{
                    assert_eq!(this.active_session().unwrap().tabs.len(),1);
                    assert!(this.close_prompt.is_none());
                }
                if name.starts_with("pane-border-"){
                    use crate::palette_options::{BorderTransition,BorderColor};
                    this.pane_border.take_samples();
                    match name{
                        "pane-border-single"=>window.activate_window(),
                        "pane-border-move"=>{
                            this.prefs.behavior.border_transition=BorderTransition::Move;
                            this.prefs.behavior.border_color=BorderColor::Custom;
                            this.prefs.behavior.custom_rgb=0xe3304d;
                        }
                        "pane-border-instant"=>this.prefs.behavior.border_transition=BorderTransition::Off,
                        _=>{}
                    }
                }
                if name=="gesture-editor"{this.focused_pane().unwrap().fixture_editor();}
                if name=="gesture-left"{original_width=f32::from(window.bounds().size.width);}
                if name == "floating" {
                    // The unseen-dot fixture selected its source tab programmatically.
                    // A background test window may never receive a focus event.
                    this.mark_visible_activity();
                }
                for &cmd in actions { this.execute_command(cmd, window, cx); }
                // macOS runs sidebar-hidden and tabs-right in separate fixtures.
                // Switching sides intentionally preserves a hidden sidebar.
                if name == "tabs-right" && !this.prefs.sidebar_visible {
                    this.execute_command(ToggleSidebar, window, cx);
                }
                if name == "floating" {
                    assert!(this.close_prompt.is_none());
                    assert_eq!(this.active_session().unwrap().tabs.len(), 1);
                }
                if name=="pane-border-palette"{this.insert_committed_text("border on active");}
                if name.starts_with("pane-menu-") {
                    let pane=this.focused_pane().unwrap();
                    let origin=if name=="pane-menu-partner"{980.}else{490.};
                    this.open_pane_menu(pane.id,gpui::point(px(origin),px(68.)),window,cx);
                }
                if matches!(name,"floating-moved"|"floating-resized") {
                    // Exercise the actual header/resize handlers, without OS-level input.
                    let (x,y,dx,dy,edges)=if name=="floating-moved" {(850.,210.,-200.,60.,(0,0))} else {(1072.,703.,-84.,-59.,(1,1))};
                    let pane=this.focused_pane().unwrap().id;
                    let origin=gpui::point(px(x),px(y));
                    this.start_drag(pane,origin,edges,window,cx);
                    let movement=MouseMoveEvent{position:origin+gpui::point(px(dx),px(dy)),pressed_button:Some(MouseButton::Left),modifiers:Default::default()};
                    this.update_resize(&movement,window,cx);
                    this.resizing=None;
                }
                if name=="floating-restored" {
                    let id = this.active_session().unwrap().active_tab().unwrap().floating[0].id.clone();
                    this.restore_floating(&id, window, cx);
                }
                if name == "unseen-dot-left" {
                    let session = this.active_session().unwrap();
                    let mut activity = BlockActivity::idle(0);
                    activity.phase = Phase::Done;
                    activity.seen = false;
                    *session.panes[&session.tabs[0].focused_pane].activity.lock().unwrap() = Some(activity);
                }
                if name == "tabs-above-three" {
                    let session = this.active_session_mut().unwrap();
                    assert_eq!(session.tabs.len(), 3);
                    session.selected_tab = session.tabs[0].id;
                }
                match name{
                    "palette-host-session"=>{
                        assert!(this.remote_hosts.is_empty());
                        for (label,addr,online) in [("Build","ssh://dev@build.example.org",true),("Studio","https://studio.example.org",false)]{
                            this.remote_hosts.push(RemoteHostRuntime{
                                record:RemoteHostRecord{id:Uuid::new_v4(),label:label.into(),address:addr.into(),
                                    kind:ParsedRemoteAddress::parse(addr).unwrap().kind,token:None},
                                status:if online{RemoteHostStatus::Connected(Default::default())}else{RemoteHostStatus::Disconnected("Offline".into())},client:None,
                            });
                        }
                    }
                    "palette-host-remote"=>this.insert_committed_text("remote"),
                    "palette-host-link"=>this.insert_committed_text("https://studio.example.org/mobile?token=fixture-only"),
                    "palette-host-connecting"=>{
                        let ActiveOverlay::Hosts(p)=&mut this.overlay else{panic!()};
                        assert_eq!(p.query,"https://studio.example.org");
                        p.pending=Some(Uuid::nil());
                    }
                    "palette-host-retry"=>{
                        let ActiveOverlay::Hosts(p)=&mut this.overlay else{panic!()};
                        p.failed(Uuid::nil(),"Connection timed out.".into());
                    }
                    "palette-host-empty"=>this.insert_committed_text("unknown"),
                    "palette-host-zh"=>this.prefs.language=Language::SimplifiedChinese,
                    "palette-host-move"=>{
                        this.prefs.language=Language::English;
                        this.remote_hosts.clear();
                    }
                    _=>{}
                }
                if name=="grid-inset-header"{
                    assert!(matches!(this.overlay, ActiveOverlay::None), "New Tab must dismiss the preference page");
                    this.prefs.language=Language::English;
                    this.prefs.behavior.vertical=14.;
                    assert!(this.prefs.show_pane_headers);
                    this.focused_pane().unwrap().write_input(b"Write-Output \"$([char]27)[41m    Fugue margin    $([char]27)[0m\"\r");
                }
                if name=="grid-inset-background"{this.prefs.behavior.edge=crate::palette_options::Edge::Background}
                if let Some(page)=name.strip_prefix("palette-option-"){
                    match page{
                        "font"=>original_grid=Some(*this.pane_metrics[&this.focused_pane().unwrap().id].lock().unwrap()),
                        "count"=>assert!(!this.prefs.tab_style.is_sidebar()),
                        "color"=>{assert_eq!(FuguePreferences::load().max_tab_icons,5);this.insert_committed_text("active tabs")},
                        "shell"=>assert_eq!(this.prefs.tab_icon_color,crate::config::TabIconColor::ActiveTabs),
                        "invalid"=>this.insert_committed_text("101%"),
                        "typed"=>{assert_eq!(this.prefs.typography.line_adjustment,0.);this.insert_committed_text("25%")},
                        "spacing"=>{assert_eq!(FuguePreferences::load().typography.line_adjustment,25.);this.insert_committed_text("2 px")},
                        "padding"=>{assert_eq!(this.prefs.typography.spacing,2.);this.insert_committed_text("24pt")},
                        "extend"=>assert_eq!(this.prefs.behavior.horizontal,24.),
                        "sidebar"=>assert_eq!(Opt::Count.items(&this.prefs,"").len(),4),
                        "zh"=>this.prefs.language=Language::SimplifiedChinese,
                        "notice"=>{
                            this.prefs.language=Language::English;
                            this.prefs.behavior.vertical=6.;
                            this.prefs.behavior.edge=crate::palette_options::Edge::Extend;
                            this.focused_pane().unwrap().write_input(b"Write-Output 'fuguefixture://project/check'\r");
                        }
                        _=>{}
                    }
                }
                match name {
                    "pane-transfer-new"=>{
                        moving_pane=this.focused_pane();
                        this.insert_committed_text("Move Pane to New Tab");
                    }
                    "pane-transfer-picker"=>{
                        let s=this.active_session_mut().unwrap();
                        for t in &mut s.tabs{t.label=Some("Desktop #1".into());}
                        moving_target=Some(s.tabs[2].id);
                        moving_pane=s.focused_pane();
                        this.insert_committed_text("Move Pane to Tab…");
                    }
                    "pane-transfer-filtered"=>this.insert_committed_text("TOP #1"),
                    "pane-transfer-empty"=>this.insert_committed_text("zzqx"),
                    "pane-transfer-zh"=>{
                        moving_pane=this.focused_pane();
                        this.prefs.language=Language::SimplifiedChinese;
                    }
                    "pane-transfer-floating"=>this.prefs.language=Language::English,
                    _=>{}
                }
                if matches!(name,"palette-startup"|"palette-keep-running"){
                    let (text,action)=if name=="palette-startup"{("show window on launch",ToggleShowWindowOnLaunch)}else{("keep running after",ToggleKeepRunning)};
                    this.insert_committed_text(text);
                    let results=FugueWorkspace::filtered_palette_items(text,&this.prefs,&this.pane_actions(window));
                    assert_eq!(results.first().unwrap().command,action);
                }
                if name=="pane-action-split-search"{this.insert_committed_text("split pane");}
                if name=="pane-action-move-search"{this.insert_committed_text("move pane");}
                if name=="palette-shortcut-page"{this.insert_committed_text("Change Shortcut");}
                if name=="shortcut-recording"{this.insert_committed_text("New Tab");}
                if name == "palette-search-change-t" { this.insert_committed_text("Change T"); }
                if name == "language-chinese-palette" {
                    this.prefs.language = Language::SimplifiedChinese;
                    this.insert_committed_text("split right");
                }
                if name == "palette-no-results" { this.prefs.language = Language::English; }
                if name == "language-chinese-settings" {
                    this.prefs.language = Language::SimplifiedChinese;
                    this.navigate_settings(false);
                    assert_eq!(this.settings_page, SettingsTab::Themes);
                    this.navigate_settings(true);
                    assert_eq!(this.settings_page, SettingsTab::Terminal);
                }
                if name=="settings-terminal-fonts"||name=="settings-shortcuts" { this.prefs.language = Language::English; }
                let page = match name {
                    n if n.starts_with("settings-themes") => SettingsTab::Themes,
                    "settings-terminal-advanced"|"settings-terminal-leading"|"settings-terminal-fallback"|"settings-terminal-added"=>SettingsTab::AdvancedFont,
                    n if n.starts_with("settings-terminal")||n=="language-chinese-settings"=>SettingsTab::Terminal,
                    "settings-shortcuts"|"settings-shortcuts-selection"|"settings-shortcuts-ime" => SettingsTab::Shortcuts,
                    "settings-notifications"=>SettingsTab::Notifications,
                    "settings-remoteHosts" => SettingsTab::RemoteHosts,
                    "settings-developer" => SettingsTab::Developer,
                    _ => SettingsTab::Interface,
                };
                if name.starts_with("settings-border-"){
                    assert_eq!(this.settings_page,SettingsTab::PaneBehavior);
                    this.prefs.highlight_active_pane=true;
                    if name!="settings-border-padding"{this.fixture_fonts(name);}
                }else if name.starts_with("settings-search-"){
                    if name=="settings-search-range"{
                        this.focus_search(true);
                        this.insert_search("font spacing");
                    }
                    if name=="settings-search-long" {
                        this.focus_search(true);
                        this.insert_search("0123456789 abcdefghijklmnopqrstuvwxyz 字体");
                    }
                    if name=="settings-search-zh"{
                        this.prefs.language=Language::SimplifiedChinese;
                        this.focus_search(true);
                        this.insert_search("工具调用");
                    }
                }else if name.starts_with("settings-remoteHosts"){
                    this.fixture_hosts(name,cx);
                }else if name.starts_with("settings-integrations")||name.starts_with("settings-schedules"){
                    this.fixture_service_page(name,cx);
                }else{
                    if name=="settings-notifications"{this.prefs.language=Language::English;}
                    if name=="settings-interface-colors"||name=="settings-developer"{
                        this.prefs.language=Language::English;
                        this.search=Default::default();
                    }
                    // Filtered runs can jump straight from Chinese search to the
                    // shortcut filter. Leave the sidebar search before that case.
                    if name.starts_with("settings-shortcuts") && this.search.active() {
                        this.clear_search();
                    }
                    this.open_settings_page(page);
                    this.fixture_theme(name);
                    this.fixture_fonts(name);
                    match name{
                        "settings-shortcuts-selection"|"settings-shortcuts-ime"=>{
                            assert!(!this.settings_editor.busy());
                            this.settings_editor.focused=true;
                            this.settings_editor.insert("New Tab");
                        }
                        "settings-interface-colors"=>this.interface.menu=Some((super::interface_ui::Picker::IconColor,0,453.)),
                        "settings-interface-glass"=>{
                            assert!(this.interface.menu.is_none());
                            assert_eq!(FuguePreferences::load().tab_icon_color,crate::config::TabIconColor::ActiveTabs);
                            this.prefs.glass=true;
                            this.prefs.pane_glass=true;
                            this.prefs.tint_with_theme=false;
                        }
                        "settings-interface-sidebar"=>{
                            this.prefs.glass=false;
                            this.prefs.pane_glass=false;
                            this.prefs.tint_with_theme=true;
                            this.prefs.tab_style=crate::config::TabStyle::Left;
                            this.prefs.max_tab_icons=2;
                            this.prefs.shell_icon=crate::config::ShellIcon::Accent;
                        }
                        "settings-interface-window"|"settings-interface-swipe"|"settings-interface-swipe-alt"|"settings-interface-disabled"=>{
                            this.search.target.set(Some("window"));
                            if name=="settings-interface-swipe" {this.interface.menu=Some((interface_ui::Picker::Swipe,0,176.));}
                            if name=="settings-interface-swipe-alt"{assert_eq!(FuguePreferences::load().sidebar_swipe,crate::config::SidebarSwipe::OptionSwipe);}
                            if name=="settings-interface-disabled" {this.execute_command(ToggleTrackpadGestures,window,cx);}
                        }
                        "settings-interface-panes"|"settings-interface-motion"|"settings-interface-language"|"settings-interface-zh"=>{
                            if name=="settings-interface-panes"{this.execute_command(ToggleTrackpadGestures,window,cx);this.execute_command(CompactPanes,window,cx);}
                            if name=="settings-interface-motion"{this.prefs.motion=Motion::Off;}
                            if name=="settings-interface-language"{
                                this.prefs.language=Language::English;
                                this.prefs.app_icon_visibility=Default::default();
                                this.interface.menu=Some((interface_ui::Picker::Language,1,225.));
                            }
                            if name=="settings-interface-zh"{assert_eq!(this.prefs.language,Language::SimplifiedChinese);}
                            this.search.target.set(Some(if name=="settings-interface-language"{"language"}else{"panes"}));
                        }
                        n if n.starts_with("settings-interface-icon")=>{
                            use crate::app_icon::{Choice,Visibility};
                            this.search.target.set(Some("app-icon"));
                            match n{
                               "settings-interface-icon-bright"=>this.choose_icon(Choice::Bright,cx),
                               "settings-interface-icon-twilight"=>this.choose_icon(Choice::Twilight,cx),
                               "settings-interface-icon-menu"=>this.interface.menu=Some((interface_ui::Picker::IconVisibility,0,209.)),
                               "settings-interface-icon-taskbar"=>{
                                   assert_eq!(this.prefs.app_icon_visibility,Visibility::Taskbar);
                               }
                               "settings-interface-icon-tray"=>{
                                   this.interface.menu=Some((interface_ui::Picker::IconVisibility,1,209.));
                                   for key in ["down","enter"]{assert!(this.interface_key(&gpui::Keystroke::parse(key).unwrap(),cx));}
                                   assert_eq!(this.prefs.app_icon_visibility,Visibility::Tray);
                               }
                               "settings-interface-icon-dark"=>this.choose_icon(Choice::Dynamic,cx),
                               "settings-interface-icon-zh"=>this.prefs.language=Language::SimplifiedChinese,
                               _=>assert_eq!(this.prefs.app_icon,Choice::Dynamic),
                            }
                            let disk=FuguePreferences::load();
                            assert_eq!(disk.app_icon,this.prefs.app_icon);
                            assert_eq!(disk.app_icon_visibility,this.prefs.app_icon_visibility);
                        }
                        n if n.starts_with("settings-interface-startup")=>{
                            this.prefs.language=if n.ends_with("-zh"){Language::SimplifiedChinese}else{Language::English};
                            this.prefs.motion=Default::default();
                            this.prefs.pane_style=PaneStyle::Comfortable;
                            this.prefs.tab_style=TabStyle::Above;
                            this.search.target.set(Some("startup"));
                            let expected=match n{
                                "settings-interface-startup"=>(true,false),
                                "settings-interface-startup-hidden"=>(false,false),
                                "settings-interface-startup-both"=>(true,true),
                                _=>(false,true),
                            };
                            assert_eq!((this.prefs.show_window_on_launch,this.prefs.keep_running_after_last_window_closed),expected);
                            let persisted=FuguePreferences::load();
                            assert_eq!((persisted.show_window_on_launch,persisted.keep_running_after_last_window_closed),expected);
                        }
                        "settings-interface-dark"=>{
                            this.prefs.language=Language::English;
                            this.prefs.sidebar_swipe=Default::default();
                            this.prefs.motion=Default::default();
                            this.prefs.pane_style=PaneStyle::Comfortable;
                            this.prefs.tab_style=crate::config::TabStyle::Above;
                            this.prefs.max_tab_icons=3;
                            this.prefs.tab_icon_color=Default::default();
                            this.prefs.shell_icon=Default::default();
                        }
                        _=>{}
                    }
                }
                if name == "pane-renamed" {
                    this.insert_committed_text("build logs");
                    this.submit_value();
                    assert_eq!(this.focused_pane().unwrap().display_title(), "build logs");
                }
                if name == "palette-font-size-invalid" {
                    this.insert_committed_text("1499");
                    this.submit_value();
                    assert!(matches!(this.overlay, ActiveOverlay::Value { .. }));
                }
                if name == "font-size-14" {
                    this.insert_committed_text("14");
                    this.submit_value();
                    assert_eq!(this.prefs.font_size, 14.);
                }
                if name == "palette-no-results" {
                    let rows = this.palette_rows("move pane", window, cx);
                    assert_eq!(rows.iter().filter(|r| matches!(r.target,
                        palette_results::Target::Command(MovePane(_)))).count(), 2);
                    this.insert_committed_text("zzqx");
                }
                if name == "pane-compact" {
                    this.execute_command(ClosePane, window, cx);
                    this.prefs.pane_style = PaneStyle::Compact;
                }
                if name == "headers-hidden" {
                    this.prefs.pane_style = PaneStyle::Comfortable;
                    this.prefs.show_pane_headers = false;
                }
                if name == "activity-split-rollup" {
                    this.prefs.show_pane_headers = true;
                    let session = this.active_session().unwrap();
                    let tab = &session.tabs[0];
                    let ids = tab.layout.pane_ids();
                    assert_eq!(ids.len(),2);
                    for id in ids {
                        let mut activity = BlockActivity::idle(0);
                        activity.phase = if id == tab.focused_pane {Phase::Done} else {Phase::Working};
                        activity.seen = false;
                        *session.panes[&id].activity.lock().unwrap() = Some(activity);
                    }
                }
                if name == "activity" {
                    this.prefs.show_pane_headers = true;
                    // Clear the synthetic reports once the activity roll-up has been recorded.
                    for pane in this.active_session().unwrap().panes.values(){*pane.activity.lock().unwrap()=None;}
                    this.execute_command(ClosePane, window, cx);
                    // Match the empty macOS activity.png. The process fixture covers populated panels.
                    this.execute_command(ToggleActivity,window,cx);
                }
                if name == "palette-root" {
                    window.activate_window();
                    this.dismiss_activity_panel();
                    *this.focused_pane().unwrap().activity.lock().unwrap() = None;
                }
                cx.notify();
            }).unwrap();
            if name.starts_with("pane-transfer-"){
                let terminal=moving_pane.as_ref().unwrap();
                if name=="pane-transfer-new"{
                    terminal.write_input(b"$fugueTransfer=139; echo ('before-' + (3*7))\r");
                    for _ in 0..50{
                        if terminal.search("before-21").total()>0{break}
                        cx.background_executor().timer(Duration::from_millis(100)).await;
                    }
                    assert!(terminal.search("before-21").total()>0);
                }
                let keys=match name{
                    "pane-transfer-new"|"pane-transfer-picker"=>"enter",
                    "pane-transfer-filtered"=>"down",
                    "pane-transfer-back"=>"escape escape",
                    "pane-transfer-joined"=>"enter down enter",
                    "pane-transfer-floating"=>"down enter",
                    _=>""
                };
                for key in keys.split_whitespace(){
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                if name=="pane-transfer-new"{
                    view.update_in(cx,|this,_,_|{
                        let s=this.active_session().unwrap();
                        assert_eq!(s.tabs.len(),3);
                        assert_eq!(s.selected_tab,s.tabs[1].id);
                        assert_eq!(s.tabs[2].pane_ids(),[terminal.id]);
                        assert!(Arc::ptr_eq(&s.panes[&terminal.id],terminal));
                    }).unwrap();
                    terminal.write_input(b"echo ('after-' + ($fugueTransfer+2))\r");
                    for _ in 0..50{
                        if terminal.search("after-141").total()>0{break}
                        cx.background_executor().timer(Duration::from_millis(100)).await;
                    }
                    assert!(terminal.search("after-141").total()>0&&terminal.search("before-21").total()>0);
                    *terminal.selection.lock().unwrap()=None;
                }
            }
            if name.starts_with("pane-action-") && !name.ends_with("-search"){
                let before=view.update_in(cx,|this,_,_|this.focused_pane().unwrap()).unwrap();
                let key=match name{
                    "pane-action-left"=>"ctrl-shift-left",
                    "pane-action-up"=>"ctrl-shift-up",
                    "pane-action-focus"=>"ctrl-alt-down",
                    "pane-action-move"=>"ctrl-alt-shift-up",
                    "pane-action-best-fit"=>"ctrl-enter",
                    _=>unreachable!(),
                };
                cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                view.update_in(cx,|this,_,_|{
                    let session=this.active_session().unwrap();
                    let tab=session.active_tab().unwrap();
                    let ids=tab.layout.pane_ids();
                    let focus=tab.focused_pane;
                    match name{
                        "pane-action-left"=>assert_eq!(ids,[focus,before.id]),
                        "pane-action-up"=>assert_eq!(&ids[..2],&[focus,before.id]),
                        "pane-action-focus"=>assert_eq!(&ids[..2],&[before.id,focus]),
                        "pane-action-move"=>{
                            assert_eq!(ids[0],focus);
                            assert!(Arc::ptr_eq(&before,&this.focused_pane().unwrap()));
                        }
                        "pane-action-best-fit"=>{
                            assert_eq!(ids.len(),4);
                            assert_eq!(&ids[..2],&[before.id,focus]);
                            let PaneLayout::Split{first,..}=&tab.layout else{panic!()};
                            let PaneLayout::Split{first,..}=first.as_ref() else{panic!()};
                            assert!(matches!(first.as_ref(),PaneLayout::Split{axis:SplitAxis::Columns,..}));
                        }
                        _=>unreachable!()
                    }
                }).unwrap();
            }
            cx.update(|window,cx|match name {
                "close-confirm-pane"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(),cx);},
                "close-confirm-window"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-w").unwrap(),cx);},

                "palette-host-session"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-shift-n").unwrap(),cx);},
                "palette-host-remote"|"palette-host-edit"=>{window.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(),cx);},
                "palette-shortcut-page"|"shortcut-recording"=>{window.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(),cx);},
                "shortcut-conflict"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-n").unwrap(),cx);},
                "palette-agent-relay"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-r").unwrap(),cx);},
                "palette-go-to-directory"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-g").unwrap(),cx);},
                "floating-minimized"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-m").unwrap(),cx);},

                "floating-docked"=>{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-enter").unwrap(),cx);},
                _=>{}
            }).unwrap();
            if name.starts_with("gesture-") && !matches!(name,"gesture-left"|"gesture-right"|"gesture-editor"|"gesture-editor-off"){
                view.update_in(cx,|this,win,cx|{
                    let id=this.focused_pane().unwrap().id;
                    let m=*this.pane_metrics[&id].lock().unwrap();
                    let position=gpui::point(px(m.origin_x+24.),px(m.origin_y+50.));
                    let (x,y)=match name{"gesture-hidden"=>(-3.,0.),"gesture-zoom"=>(0.,3.),"gesture-restore"=>(0.,-3.),_=>(3.,0.)};
                    let mods = gpui::Modifiers { control: y != 0., ..Default::default() };
                    // Detents at the same travel distance belong to the terminal.
                    assert!(!this.trackpad(id, &ScrollWheelEvent {
                        position, delta: ScrollDelta::Lines(gpui::point(x,y)), modifiers: mods,
                        ..Default::default()
                    }, win, cx));
                    let used = this.trackpad(id, &ScrollWheelEvent {
                        position, delta: ScrollDelta::Pixels(gpui::point(px(x * 20.), px(y * 20.))),
                        touch_phase: gpui::TouchPhase::Started, modifiers: mods, ..Default::default()
                    }, win, cx);
                    assert_eq!(used,name!="gesture-disabled","{name}");
                }).unwrap();
            }
            let dropdown = match name {
                "settings-terminal-cursor" => Some(font_ui::Menu::Cursor),
                "settings-terminal-blink" => Some(font_ui::Menu::Blink),
                "settings-terminal-effects" => Some(font_ui::Menu::Shader),
                _ => None,
            };
            if let Some(menu) = dropdown {
                cx.background_executor().timer(Duration::from_millis(250)).await;
                let (settings, at) = view.update_in(cx, |v, _, _| {
                    (v.settings_window.unwrap(), v.fixture_dropdown(menu))
                }).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                if menu == font_ui::Menu::Blink {
                    updates_roundtrip::blink(&view,cx,target,at).await;
                }
                target.click(at.x.into(), at.y.into());
                cx.background_executor().timer(Duration::from_millis(160)).await;
                target.send(WM_MOUSEMOVE, 420., 28., false);
            }
            if name.starts_with("settings-search-")||name.starts_with("settings-border-"){
                if name=="settings-border-padding"{
                    let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                    for key in ["down","enter"]{
                        gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    }
                    view.update_in(cx,|this,_,cx|{this.fixture_fonts(name);cx.notify();}).unwrap();
                }
                let keys=match name{
                "settings-border-custom"=>"up enter",
                "settings-border-padding"=>"1 5 tab 8 enter",
                "settings-search-font"=>"ctrl-f f o n t",
                "settings-search-range"=>"ctrl-shift-left",
                "settings-search-preedit"=>"ctrl-a",
                "settings-search-selected"=>"down down",
                "settings-search-spacing"=>"space s p a c i n g",
                "settings-search-terminal"=>"enter",
                "settings-search-back"|"settings-search-origin"=>"alt-left",
                "settings-search-forward"=>"alt-right",
                "settings-search-cursor"=>"ctrl-f c u r s o r enter",
                "settings-search-advanced"=>"ctrl-f f o n t space s m o o t h i n g enter",
                "settings-search-pane"=>"ctrl-f p a d d i n g enter",
                "settings-search-shortcut"=>"ctrl-f n e w space t a b",
                "settings-search-feishu"=>"ctrl-a t a r g e t space c h a t space i d",
                "settings-search-empty"=>"ctrl-a z z q x",
                    _=>"",
                };
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                for key in keys.split_whitespace(){
                    gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
            }
            if name.starts_with("settings-schedules-runs") || name.starts_with("settings-schedules-delete") {
                let handle=view.update_in(cx,|v,_,_|v.settings_window.unwrap()).unwrap();
                let key=|k:&str,cx:&mut gpui::AsyncWindowContext|{
                    gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{
                        win.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(),cx);
                    }).unwrap();
                };
                if name.ends_with("-live") {
                    cx.background_executor().timer(Duration::from_millis(3300)).await;
                } else {
                    cx.background_executor().timer(Duration::from_millis(280)).await;
                }
                if name.ends_with("-range") {
                    let target=handle.update(cx,|_,win,_|LightTarget::new(win)).unwrap();
                    // Only the release reaches the end of "Review". A
                    // coalesced final mouse move must not truncate the copy.
                    target.send(WM_LBUTTONDOWN,138.,189.,true);
                    target.send(WM_MOUSEMOVE,145.,189.,true);
                    target.send(WM_LBUTTONUP,217.,189.,false);
                    cx.background_executor().timer(Duration::from_millis(150)).await;
                }
                if name.ends_with("-dismiss") {
                    key("tab",cx);
                    key("escape",cx);
                    cx.background_executor().timer(Duration::from_millis(300)).await;
                    view.update_in(cx,|v,_,_|assert!(v.schedule_dialog_closed())).unwrap();
                } else {
                    view.update_in(cx,|v,_,_|v.check_schedule_dialog(name)).unwrap();
                }
                eprintln!("Schedule dialog {name} passed");
            }
            // Otherwise a real WM_MOUSEMOVE can hover another row between
            // the synthetic click and capture, or wake an underlying tooltip.
            let picker_pointer = if matches!(name, "settings-schedules-defaults-mode"
                | "settings-schedules-defaults-menu" | "settings-schedules-pickers"
                | "settings-schedules-trigger-agent")
            {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                Some(tile_roundtrip::FixturePointer::new(target))
            } else {
                None
            };
            if matches!(name,"settings-schedules-defaults-mode"|"settings-schedules-defaults-menu") {
                cx.background_executor().timer(Duration::from_millis(400)).await;
                let (target,p)=view.update_in(cx,|v,_,cx|{
                    let target=v.settings_window.unwrap().update(cx,|_,win,_| LightTarget::new(win)).unwrap();
                    (target,v.defaults_point(name.ends_with("-menu")))
                }).unwrap();
                target.click(p.x.into(),p.y.into());
                cx.background_executor().timer(Duration::from_millis(200)).await;
                view.update_in(cx,|v,_,_|assert!(v.task_menu_visible(),"Defaults menu at {p:?}")).unwrap();
                if name.ends_with("-menu") {
                    let handle = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                    for key in ["pagedown", "pageup"] {
                        gpui::AnyWindowHandle::from(handle).update(cx, |_, win, cx| {
                            win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
                        }).unwrap();
                        cx.background_executor().timer(Duration::from_millis(80)).await;
                        view.update_in(cx, |v, _, _| {
                            assert!(v.task_menu_visible(), "group picker closed on {key}");
                        }).unwrap();
                    }
                }
                eprintln!("Defaults HWND menu {name} opened at {p:?}");
            }
            if let Some(case)=name.strip_prefix("settings-schedules-trigger-") {
                cx.background_executor().timer(Duration::from_millis(380)).await;
                let target=view.update_in(cx,|v,_,cx|v.settings_window.unwrap().update(cx,|_,win,_|LightTarget::new(win)).unwrap()).unwrap();
                if case=="range" {
                    target.send(WM_LBUTTONDOWN,92.,535.,true);
                    target.send(WM_MOUSEMOVE,193.,535.,true);
                    target.send(WM_LBUTTONUP,193.,535.,false);
                    cx.background_executor().timer(Duration::from_millis(180)).await;
                }
                if case=="agent" {
                    let p=view.update_in(cx,|v,_,_|v.task_picker_point()).unwrap();
                    target.click(p.x.into(),p.y.into());
                    cx.background_executor().timer(Duration::from_millis(180)).await;
                }
                view.update_in(cx,|v,_,_|v.check_trigger(case)).unwrap();
                eprintln!("Trigger editor {case} passed");
            }
            if name=="settings-schedules-pickers" {
                cx.background_executor().timer(Duration::from_millis(340)).await;
                let (target,p)=view.update_in(cx,|v,_,cx|{
                    let target=v.settings_window.unwrap().update(cx,|_,win,_| LightTarget::new(win)).unwrap();
                    (target,v.task_picker_point())
                }).unwrap();
                target.click(p.x.into(),p.y.into());
                cx.background_executor().timer(Duration::from_millis(180)).await;
                view.update_in(cx,|v,_,_|assert!(v.task_menu_visible(),"Agent menu at {p:?}")).unwrap();
                eprintln!("Schedule menu: HWND opened agent choices");
            }
            if matches!(name,"settings-schedules-prompt"|"settings-schedules-prompt-ime"|"settings-schedules-prompt-long"|"settings-schedules-script") {
                let handle = view.update_in(cx, |this, _, _| this.settings_window.unwrap()).unwrap();
                let key = |k: &str, cx: &mut gpui::AsyncWindowContext| {
                    gpui::AnyWindowHandle::from(handle).update(cx, |_, win, cx| {
                        win.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx);
                    }).unwrap();
                };
                cx.background_executor().timer(Duration::from_millis(340)).await;
                if name.ends_with("-long") || name.ends_with("-script") {
                    key("ctrl-end",cx);
                    key("home",cx);
                    key("shift-end",cx);
                    handle.update(cx, |v, win, cx| {
                        let r = v.selected_text_range(false,win,cx).unwrap().range;
                        let value = v.text_for_range(r.clone(), &mut None, win, cx).unwrap();
                        assert!(value.starts_with(if name.ends_with("-script") {"echo 1"} else {"Line 30"}), "{value:?}");
                        let rect = v.bounds_for_range(r,Default::default(),win,cx).unwrap();
                        assert!(rect.top() > px(70.) && rect.bottom() < px(520.), "{rect:?}");
                    }).unwrap();
                } else {
                    key("ctrl-home",cx);
                    key("down",cx);
                    key("end",cx);
                    key("enter",cx);
                    handle.update(cx, |v, win, cx| {
                        assert_eq!(v.text_for_range(0..24,&mut None,win,cx).as_deref(),Some("First line\nSecond line\n\n"));
                    }).unwrap();
                    key("ctrl-z",cx);
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    let (from,to) = handle.update(cx,|v,win,cx|{
                        let mut at = |i| v.bounds_for_range(i..i,Default::default(),win,cx).unwrap().center();
                        let a=at(6);
                        let b=at(17);
                        assert!(a.y>px(70.) && b.y<px(520.) && b.y-a.y>=px(16.),"{a:?} {b:?}");
                        (a,b)
                    }).unwrap();
                    gpui::AnyWindowHandle::from(handle).update(cx, |_, win, _| {
                        use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_LBUTTONDOWN, WM_MOUSEMOVE, WM_LBUTTONUP};
                        let hwnd = own_handle(win);
                        let scale = win.scale_factor();
                        for (msg, p, flags) in [(WM_LBUTTONDOWN,from,1),(WM_MOUSEMOVE,from,1),(WM_LBUTTONUP,to,0)] {
                            let pos = (((f32::from(p.y)*scale).round() as isize)<<16) | (f32::from(p.x)*scale).round() as isize;
                            unsafe { assert_ne!(PostMessageW(hwnd as _, msg, flags, pos), 0); }
                        }
                    }).unwrap();
                    cx.background_executor().timer(Duration::from_millis(160)).await;
                    handle.update(cx,|v,win,cx|{
                        assert_eq!(v.selected_text_range(false,win,cx).unwrap().range,6..17);
                        if name.ends_with("-ime") {
                            v.replace_and_mark_text_in_range(None,"段落",Some(1..1),win,cx);
                            assert_eq!(v.marked_text_range(win,cx),Some(6..8));
                            assert_eq!(v.text_for_range(0..13,&mut None,win,cx).as_deref(),Some("First 段落 line"));
                        }
                    }).unwrap();
                }
                eprintln!("Schedule editor {name}: wrapped text geometry and keyboard selection passed");
            }
            if matches!(name, "settings-integrations-manual-selection" | "settings-integrations-manual-ime" | "settings-schedules-selection") {
                let handle = view.update_in(cx, |this, _, _| this.settings_window.unwrap()).unwrap();
                let schedule = name == "settings-schedules-selection";
                let (text, start, end) = if schedule { ("Morning review", 8, 14) } else { ("cli_preview", 4, 11) };
                let key = |k: &str, cx: &mut gpui::AsyncWindowContext| {
                    gpui::AnyWindowHandle::from(handle).update(cx, |_, win, cx| {
                        win.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx);
                    }).unwrap();
                };
                if !schedule {
                    handle.update(cx, |v, win, cx| {
                        assert!(v.text_for_range(0..5, &mut None, win, cx).is_none());
                    }).unwrap();
                    key("shift-tab", cx);
                }
                cx.background_executor().timer(Duration::from_millis(300)).await;
                // The IME API returns the caller's empty bounds until the field has
                // painted. Never post the drag at (0, 0) during a slow first frame.
                let mut points = None;
                for _ in 0..40 {
                    let (a, b) = handle.update(cx, |v, win, cx| {
                        assert_eq!(v.text_for_range(0..end, &mut None, win, cx).as_deref(), Some(text));
                        let mut at = |i| v.bounds_for_range(i..i, Default::default(), win, cx).unwrap().center();
                        (at(start), at(end))
                    }).unwrap();
                    if b.x > a.x && a.y > px(0.) {
                        points = Some((a, b));
                        break;
                    }
                    cx.background_executor().timer(Duration::from_millis(25)).await;
                }
                let (from, to) = points.expect("text field must paint before native drag");
                gpui::AnyWindowHandle::from(handle).update(cx, |_, win, _| {
                    use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_LBUTTONDOWN, WM_MOUSEMOVE, WM_LBUTTONUP};
                    let hwnd = own_handle(win);
                    let scale = win.scale_factor();
                    for (msg, p, flags) in [(WM_LBUTTONDOWN,from,1),(WM_MOUSEMOVE,if schedule {from} else {to},1),(WM_LBUTTONUP,to,0)] {
                        let pos = (((f32::from(p.y)*scale).round() as isize)<<16) | (f32::from(p.x)*scale).round() as isize;
                        unsafe { assert_ne!(PostMessageW(hwnd as _, msg, flags, pos), 0); }
                    }
                }).unwrap();
                for _ in 0..40 {
                    cx.background_executor().timer(Duration::from_millis(25)).await;
                    if handle.update(cx, |v, win, cx| {
                        v.selected_text_range(false, win, cx).is_some_and(|s| s.range == (start..end))
                    }).unwrap() {
                        break;
                    }
                }
                if schedule {
                    view.update_in(cx, |v, _, cx| {
                        v.services.deactivate();
                        cx.notify();
                    }).unwrap();
                    eprintln!("Task name: simulated window deactivation after native drag");
                }
                handle.update(cx, |v, win, cx| {
                    assert_eq!(v.selected_text_range(false, win, cx).unwrap().range, start..end,
                               "{name} drag {from:?} to {to:?}");
                    v.replace_text_in_range(None, "临时", win, cx);
                }).unwrap();
                key("ctrl-z", cx);
                handle.update(cx, |v, win, cx| {
                    assert_eq!(v.text_for_range(0..end, &mut None, win, cx).as_deref(), Some(text));
                    assert_eq!(v.selected_text_range(false, win, cx).unwrap().range, start..end);
                    if name.ends_with("-ime") {
                        v.replace_and_mark_text_in_range(None, "预览", Some(1..1), win, cx);
                        assert_eq!(v.marked_text_range(win, cx), Some(4..6));
                        assert_eq!(v.text_for_range(0..6, &mut None, win, cx).as_deref(), Some("cli_预览"));
                    }
                }).unwrap();
                eprintln!("Form field {name}: HWND drag, UTF-16 replacement and undo passed");
            }
            if matches!(name,"settings-shortcuts-selection"|"settings-shortcuts-ime"){
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                for key in ["ctrl-shift-left","delete","ctrl-z"]{
                    gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                handle.update(cx,|v,win,cx|{
                    assert_eq!(v.selected_text_range(false,win,cx).unwrap().range,4..7);
                    assert_eq!(v.text_for_range(0..7,&mut None,win,cx).as_deref(),Some("New Tab"));
                    if name.ends_with("-ime"){
                        v.replace_and_mark_text_in_range(None,"窗口",Some(1..1),win,cx);
                        assert_eq!(v.marked_text_range(win,cx),Some(4..6));
                    }
                }).unwrap();
            }
            if name=="settings-search-drag"{
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                let (start,end)=handle.update(cx,|v,win,cx|{
                    let mut x=|i|v.bounds_for_range(i..i,Default::default(),win,cx).unwrap().left();
                    (x(0)+px(0.5),x(4))
                }).unwrap();
                gpui::AnyWindowHandle::from(handle).update(cx,|_,win,_|{
                    use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW,WM_LBUTTONDOWN,WM_MOUSEMOVE,WM_LBUTTONUP};
                    let hwnd=own_handle(win);
                    let scale=win.scale_factor();
                    for (msg,x,flags) in [(WM_LBUTTONDOWN,start,1),(WM_MOUSEMOVE,end,1),(WM_LBUTTONUP,end,0)]{
                        let pos=(((78.*scale).round() as isize)<<16) | (f32::from(x)*scale).round() as isize;
                        unsafe{assert_ne!(PostMessageW(hwnd as _,msg,flags,pos),0);}
                    }
                }).unwrap();
            }
            if name=="settings-search-preedit"{
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                handle.update(cx,|v,win,cx|{
                    v.replace_and_mark_text_in_range(None,"工具",Some(1..1),win,cx);
                    assert_eq!(v.marked_text_range(win,cx),Some(0..2));
                    assert_eq!(v.selected_text_range(false,win,cx).unwrap().range,1..1);
                    assert_eq!(v.text_for_range(0..2,&mut None,win,cx).as_deref(),Some("工具"));
                }).unwrap();
            }
            let _pointer = (name.starts_with("lights-") || matches!(name,"maximized"|"restored")).then(||cx.update(|w,_|tile_roundtrip::FixturePointer::new(LightTarget::new(w))).unwrap());
            if name.starts_with("lights-") || matches!(name, "maximized" | "restored") {
                let target = cx.update(|win, _| LightTarget::new(win)).unwrap();
                match name {
                    "lights-hover" => target.send(WM_MOUSEMOVE, 23., 23., false),
                    "lights-pressed" => target.send(WM_LBUTTONDOWN, 23., 23., true),
                    "lights-cancel" => {
                        target.send(WM_MOUSEMOVE, 88., 23., true);
                        target.send(WM_LBUTTONUP, 88., 23., false);
                    }
                    "lights-option" => target.option_hover(),
                    "lights-fullscreen" => {
                        target.click(69., 23.);
                        tile_roundtrip::fullscreen(&view,cx,target).await;
                    },
                    "lights-exit" => {
                        target.click(34., 14.);
                        cx.background_executor().timer(Duration::from_millis(200)).await;
                        assert_eq!(unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsIconic(target.hwnd as _) }, 0);
                        target.click(54., 14.);
                    }
                    "maximized" | "restored" => target.option_click(cx).await,
                    _ => unreachable!(),
                }
                cx.background_executor().timer(Duration::from_millis(350)).await;
                if name == "lights-fullscreen" {
                    target.send(WM_MOUSEMOVE, 54., 14., false);
                } else if matches!(name, "lights-exit" | "restored") {
                    // x=88 still hovers the session button after restoring.
                    // Leave the toolbar before capturing idle tab states.
                    target.send(WM_MOUSEMOVE, 640., 320., false);
                }
            }
            if matches!(name, "split-three" | "pane-compact" | "headers-hidden") {
                // The window restore probe leaves the pointer on the center
                // divider. Capture the resting state, like the AppKit fixture.
                let target = cx.update(|w, _| LightTarget::new(w)).unwrap();
                target.send(WM_MOUSEMOVE, 370., 320., false);
            }
            cx.background_executor().timer(Duration::from_millis(850)).await;
            // Windows can post a late WM_MOUSELEAVE after activation. Refresh
            // synthetic hover and Alt just before reading the button state.
            if matches!(name,"lights-hover"|"lights-pressed"|"lights-option"|"lights-fullscreen") {
                let t=cx.update(|w,_|LightTarget::new(w)).unwrap();
                for _ in 0..6 {
                    if name=="lights-option" {t.option_hover();}
                    else {t.send(WM_MOUSEMOVE, if name=="lights-fullscreen"{54.}else{23.},if name=="lights-fullscreen"{14.}else{23.},name=="lights-pressed");}
                    cx.background_executor().timer(Duration::from_millis(75)).await;
                    if view.update_in(cx,|v,w,_|v.lights.hovered() && (name!="lights-option" || w.modifiers().alt)).unwrap(){break}
                }
            }
            if name=="grid-inset-header"{
                let mut shown=false;
                for _ in 0..60{
                    shown=view.update_in(cx,|this,_,_|{
                        let rows=this.focused_pane().unwrap().snapshot_lines(&this.selected_theme(),this.prefs.terminal_colors).0;
                        rows.iter().any(|row|row.cells[0].bg.is_some()&&row.cells.iter().map(|c|c.ch).collect::<String>().contains("Fugue margin"))
                    }).unwrap();
                    if shown{break}
                    cx.background_executor().timer(Duration::from_millis(60)).await;
                }
                assert!(shown,"Expected a colored row from isolated PowerShell");
                cx.background_executor().timer(Duration::from_millis(150)).await;
            }
            if name=="palette-option-notice"{
                let mut ready=false;
                for _ in 0..60{
                    if view.update_in(cx,|this,_,cx|this.verify_link_press(cx)).unwrap(){ready=true;break}
                    cx.background_executor().timer(Duration::from_millis(75)).await;
                }
                assert!(ready,"No link in isolated terminal output");
                cx.background_executor().timer(Duration::from_millis(400)).await;
            }
            if name=="tab-mirror-window" {
                presentation=Some(presentation_roundtrip::prepare(&view,cx).await);
                presentation_roundtrip::drag_out(&view,cx).await;
                let main=cx.window_handle();
                let other=cx.update(|_,cx|cx.windows().into_iter().filter(|w| w.window_id()!=main.window_id()).find_map(|w|w.downcast::<FugueWorkspace>())).unwrap().expect("Tear-off opens a second workspace");
                mirror=Some(other);
                let mirrored=other.update(cx,|other,_,_|other.focused_pane().unwrap()).unwrap();
                let source=view.update_in(cx,|source,_,_|source.focused_pane().unwrap()).unwrap();
                assert!(!Arc::ptr_eq(&source,&mirrored) && source.shares_terminal(&mirrored));
                assert!(source.block_id.is_some(),"Mirror fixture must use the isolated server");
                mirrored.write_input(b"echo \"mirror-$((6*7))\"\r");
                let mut visible=false;
                for _ in 0..40 {
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    if source.search("mirror-42").total()>0 {
                        visible=true;
                        assert!(mirrored.selection.lock().unwrap().is_none());
                        *source.selection.lock().unwrap()=None;
                        break;
                    }
                }
                assert!(visible,"Source must see the command result from the mirror");
                viewport_roundtrip::verify(&view,&source,&mirrored,other,cx).await;
                source.write_input(b"cls\r");
                other.update(cx,|other,window,cx|{
                    let s=other.active_session_mut().unwrap();
                    s.selected_tab=s.tabs[0].id;
                    other.execute_command(NewTab,window,cx);
                }).unwrap();
                // NewTab returns before the server reply. Wait for the new
                // selection, then exercise independent selection in the mirror.
                let deadline = std::time::Instant::now() + Duration::from_secs(6);
                while !other.update(cx, |other, _, _| {
                    other.active_session().unwrap().tabs.len() == 3
                }).unwrap() {
                    assert!(std::time::Instant::now() < deadline, "mirror tab was not created");
                    cx.background_executor().timer(Duration::from_millis(30)).await;
                }
                other.update(cx, |other, _, cx| {
                    let s = other.active_session_mut().unwrap();
                    assert_ne!(s.selected_tab, s.tabs[0].id);
                    s.selected_tab = s.tabs[0].id;
                    cx.notify();
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(900)).await;
                let ids=other.update(cx,|other,_,_|{
                    let s=other.active_session().unwrap();
                    assert_eq!(s.selected_tab,s.tabs[0].id);
                    s.tabs.iter().map(|t|t.id).collect::<Vec<_>>()
                }).unwrap();
                view.update_in(cx,|source,_,_|{
                    let s=source.active_session().unwrap();
                    assert_eq!(ids.len(),3);
                    assert_eq!(ids,s.tabs.iter().map(|t|t.id).collect::<Vec<_>>());
                    assert_eq!(s.selected_tab,ids[1]);
                }).unwrap();
                eprintln!("Mirror shares live PTY output and tab creation with independent selection");
            }
            // PrintWindow sends WM_PRINT synchronously. Let the GPUI event
            // loop process it outside the view's mutable update.
            if name == "settings-remoteHosts-qr-menu" {
                host_roundtrip::qr_menu(&view, cx).await;
            }
            let handle = view.update_in(cx, |this, window, cx| {
                let session = this.active_session().unwrap();
                let tab = session.active_tab().unwrap();
                match name{
                    "pane-transfer-picker"|"pane-transfer-zh"|"pane-transfer-empty"|"pane-transfer-filtered"=>{
                        let ActiveOverlay::Hosts(p)=&this.overlay else{panic!("Expected tab chooser at {name}")};
                        let host_palette::Kind::Transfer(source)=p.kind else{panic!("Transfer context missing")};
                        let rows=this.pane_destinations(source,window,&p.query);
                        if name=="pane-transfer-empty"{assert!(rows.is_empty());}
                        else{
                            assert_eq!(rows.len(),2);
                            assert_eq!(rows[0].1,rows[1].1);
                            assert_ne!(rows[0].0,rows[1].0);
                            assert_eq!(Some(rows[1].0),moving_target);
                        }
                        if name=="pane-transfer-filtered"{assert_eq!(p.selected,1);assert_eq!(p.query,"TOP #1");}
                    }
                    "pane-transfer-back"=>assert!(matches!(&this.overlay,ActiveOverlay::CommandPalette{query,selected:0} if query=="Move Pane to Tab…")),
                    "pane-transfer-joined"|"pane-transfer-floating"=>{
                        assert_eq!(session.tabs.len(),2);
                        assert_eq!(Some(tab.id),moving_target);
                        assert!(Arc::ptr_eq(moving_pane.as_ref().unwrap(),&session.focused_pane().unwrap()));
                        if name=="pane-transfer-joined"{assert_eq!(tab.layout.pane_ids()[1],tab.focused_pane);}
                        else{assert_eq!(tab.floating[0].layout.pane_ids()[1],tab.focused_pane);}
                    }
                    _=>{}
                }
                if name.starts_with("grid-inset-"){
                    let m=*this.pane_metrics[&tab.focused_pane].lock().unwrap();
                    let expected=if name=="grid-inset-no-header"{61.}else{84.};
                    assert!((m.origin_y-expected).abs()<0.1,"{name} {m:?}");
                    assert!((m.origin_x-33.).abs()<0.1);
                }
                if matches!(name,"settings-terminal-14"|"settings-terminal-leading"|"settings-terminal-added"){
                    let m=*this.pane_metrics[&tab.focused_pane].lock().unwrap();
                    eprintln!("{name} cell {} x {}, grid {} x {}",m.cell_w,m.line_h,m.cols,m.rows);
                    let scale = window.scale_factor();
                    // Consolas uses 2398 units of line height and a 1126-unit M at 2048 units/em.
                    let height = 14. * 2398. / 2048. * if name=="settings-terminal-added" { 1.25 } else { 1. };
                    let advance = 14. * 1126. / 2048. * scale;
                    let spacing = if name=="settings-terminal-14" { 0. } else { 2. };
                    assert_eq!(m.line_h, (height * scale).ceil() / scale);
                    assert_eq!(m.cell_w, (advance + spacing).round() / scale);
                }
                match name {
                    "tabs-left-three" | "tabs-above-three" => {
                        assert_eq!(session.tabs.len(), 3);
                        assert_eq!(session.tabs[0].id, session.selected_tab);
                    }
                    "unseen-dot-left" | "unseen-dot-left-dark" => assert!(this.unseen_activity()),
                    "zoomed" => assert_eq!(tab.zoomed_pane, Some(tab.focused_pane)),
                    "floating" | "floating-moved" | "floating-resized" | "floating-split" | "floating-minimized" | "floating-restored" => {
                        assert_eq!(tab.floating.len(),1);
                        let layer=&tab.floating[0];
                        assert_eq!(layer.minimized,name=="floating-minimized");
                        assert_eq!(tab.layer_index(tab.focused_pane).is_some(),!layer.minimized);
                        assert_eq!(layer.layout.pane_ids().len(), if name=="floating-split"{2}else{1});
                        let r=layer.unit.project(Rect::new(0.,0.,1264.,746.),layer.layout.minimum(this.prefs.terminal_cell(1.).pane_minimum(true)),1.);
                        eprintln!("{name} {r:?}");
                        let expected=match name {
                            "floating"=>Rect::new(636.,149.,628.,448.),
                            "floating-moved"=>Rect::new(436.,209.,628.,448.),
                            _=>Rect::new(436.,209.,544.,389.)
                        };
                        assert_eq!(r,expected);
                    }
                    "floating-zoomed"=>{assert_eq!(tab.zoomed_pane,Some(tab.focused_pane));assert_eq!(tab.pane_ids().len(),3);}
                    "floating-new"=>{assert_eq!(tab.floating.len(),1);assert_eq!(tab.layout.pane_ids().len(),2);assert_eq!(tab.pane_ids().len(),3);}
                    "floating-docked"=>{assert!(tab.floating.is_empty());assert_eq!(tab.layout.pane_ids().len(),2);}
                    "split-three" => assert_eq!(tab.layout.pane_ids().len(), 3),
                    "pane-compact" | "headers-hidden" => assert_eq!(tab.layout.pane_ids().len(), 2),
                    "sidebar-hidden" => assert_eq!(this.sidebar_fraction, 0.),
                    "tabs-right" => {
                        assert_eq!(this.prefs.tab_style, crate::config::TabStyle::Right);
                        assert!(this.prefs.sidebar_visible);
                        assert_eq!(this.sidebar_fraction, 1.);
                    }
                    "activity-split-rollup" => {
                        let hidden = &session.tabs[0];
                        assert_ne!(session.selected_tab, hidden.id);
                        assert!(this.tab_status(session,hidden).working());
                        assert!(session.panes[&hidden.focused_pane].unseen());
                    }
                    "activity" => assert!(this.panel_open() && this.activity_panel.anchors.is_empty()),
                    "pane-action-split-search"|"pane-action-move-search"=>{
                        let ActiveOverlay::CommandPalette{query,..}=&this.overlay else{panic!("No palette at {name}")};
                        let items=FugueWorkspace::filtered_palette_items(query,&this.prefs,&this.pane_actions(window));
                        if name=="pane-action-split-search"{
                            assert_eq!((items[0].command,items[1].command),(SplitUp,SplitLeft));
                        }else{
                            assert_eq!(items.iter().filter(|i|matches!(i.command,MovePane(_))).count(),2);
                        }
                    }
                    "palette-no-results" => assert!(matches!(&this.overlay, ActiveOverlay::CommandPalette { query, .. } if FugueWorkspace::filtered_palette_items(query, &this.prefs, &this.pane_actions(window)).is_empty())),
                    "palette-blink" => {
                        assert_eq!(this.prefs.blink_ms, 0);
                        assert!(matches!(this.overlay, ActiveOverlay::Value { selected: 0, .. }));
                    }
                    "palette-shortcut-page"=>assert!(matches!(this.overlay,ActiveOverlay::Shortcuts)),
                    "shortcut-recording"|"shortcut-conflict"=>{
                        assert!(this.palette_editor.busy());
                        assert_eq!(this.palette_editor.filter,"New Tab");
                        assert_eq!(this.prefs.shortcuts.display(NewWindow,""),"Ctrl+N");
                    },
                    "lights-hover" | "lights-pressed" => assert!(this.lights.hovered()),
                    "lights-option" => assert!(this.lights.hovered() && window.modifiers().alt),
                    "lights-cancel" => assert!(!this.lights.hovered() && this.close_prompt.is_none()),
                    "lights-fullscreen" => assert!(window.is_fullscreen() && this.lights.hovered()),
                    "lights-exit" => assert!(!window.is_fullscreen() && !window.is_maximized()),
                    "maximized" => assert!(window.is_maximized(), "Alt + green, fullscreen={}, active={}, size={:?}", window.is_fullscreen(), window.is_window_active(),window.viewport_size()),
                    _ => {}
                }
                if name == "restored" { assert!(!window.is_maximized()); }
                if matches!(name, "main-light" | "main-dark" | "lights-fullscreen" | "lights-exit" | "maximized" | "restored" | "settings-interface" | "settings-interface-dark" | "settings-themes") {
                    verify_frame(window, this.theme().dark, name, false);
                }
                if name=="close-confirm-quit" {
                    quit_alert::handle(cx).expect("Missing app-modal alert").update(cx,|_,w,_|own_handle(w)).unwrap()
                }else if name=="tab-mirror-window" {
                    mirror.unwrap().update(cx,|_,win,_|own_handle(win)).unwrap()
                }else if name.starts_with("settings-") || name == "language-chinese-settings" {
                    if name.starts_with("settings-interface-icon"){
                        assert!(crate::app_icon::native::matches(window,this.prefs.app_icon),"workspace icon {name}");
                    }
                    this.settings_window.unwrap().update(cx, |view, settings, _| {
                        if name.starts_with("settings-interface-icon"){
                            assert!(crate::app_icon::native::matches(settings,this.prefs.app_icon),"settings icon {name}");
                        }
                        if matches!(name, "settings-interface" | "settings-interface-dark" | "settings-themes") {
                            verify_frame(settings, this.theme().dark, name, true);
                        }
                        assert_eq!(view.glass,this.prefs.glass);
                        assert_eq!(this.interface.glass,view.glass);
                        own_handle(settings)
                    }).unwrap()
                } else { own_handle(window) }
            }).unwrap();
            cx.background_executor().spawn(async move { capture(handle, name) }).await;
            drop(picker_pointer);
            if name == "settings-themes-conflict" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("ctrl-w").unwrap(), cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(240)).await;
                view.update_in(cx, |v, _, _| {
                    assert!(!v.settings_sheet_visible() && v.settings_window.is_some());
                    assert_eq!(v.prefs.custom_themes[0].name, "Mint revised");
                }).unwrap();
            }
            if name == "settings-themes-chroma" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                settings.update(cx, |s, w, cx| {
                    s.replace_and_mark_text_in_range(None, "拼", Some(1..1), w, cx);
                    assert_eq!(s.marked_text_range(w, cx), Some(0..1));
                    s.unmark_text(w, cx);
                    s.replace_text_in_range(Some(0..7), "#123456", w, cx);
                }).unwrap();
                for (chord, expected) in [
                    ("ctrl-a", "#123456"), ("delete", ""), ("ctrl-z", "#123456"),
                    ("ctrl-shift-z", ""), ("ctrl-z", "#123456")
                ] {
                    gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse(chord).unwrap(), cx);
                    }).unwrap();
                    view.update_in(cx, |v, _, _| v.check_picker_hex(expected, 0x123456)).unwrap();
                }
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(240)).await;
                view.update_in(cx, |v, _, _| assert!(!v.settings_sheet_visible())).unwrap();
            }
            if name == "palette-no-results" {
                let key = |cx: &mut gpui::AsyncWindowContext, key: &str| {
                    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
                };
                for value in ["down", "up", "enter", "ctrl-enter"] {
                    key(cx, value);
                }
                view.update_in(cx, |v, w, cx| {
                    assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette { query, selected: 0 }
                        if query == "zzqx" && v.palette_rows(query, w, cx).is_empty()));
                }).unwrap();
                key(cx, "escape");
                cx.background_executor().timer(Duration::from_millis(265)).await;
                view.update_in(cx, |v, _, _| {
                    assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette { query, selected: 0 }
                        if query.is_empty()));
                    assert_eq!(v.menu_scroll.offset().y, px(0.));
                }).unwrap();
                cx.background_executor().spawn(async move { capture(handle, "palette-empty-cleared") }).await;
                // A wrap and an edit may arrive before GPUI lays out the
                // last selected command. The pending bottom jump must expire.
                key(cx, "up");
                view.update_in(cx, |v, _, cx| {
                    v.insert_committed_text("Change T");
                    cx.notify();
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(235)).await;
                view.update_in(cx, |v, _, _| {
                    assert_eq!(v.menu_scroll.offset().y, px(0.));
                    assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette { query, selected: 0 }
                        if query == "Change T"));
                }).unwrap();
                cx.background_executor().spawn(async move { capture(handle, "palette-filter-after-wrap") }).await;
                key(cx, "escape");
                key(cx, "escape");
                view.update_in(cx, |v, _, cx| {
                    assert!(matches!(v.overlay, ActiveOverlay::None));
                    if let Some(id) = added_for_search {
                        v.active_session_mut().unwrap().close_pane(id);
                    }
                    cx.notify();
                }).unwrap();
                eprintln!("Empty palette ignored navigation and submit, Escape cleared before closing");
            }
            drop(_pointer);
            if matches!(name, "settings-interface" | "settings-interface-icon" | "settings-themes")
                && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "themes"))
            {
                appearance_card_states(name, &view, cx).await;
            }
            if name == "settings-notifications"
                && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "navigation" | "baselines"))
            {
                notification_settings_states(&view, cx).await;
            }
            if (name=="main-light" && std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("tiles")) || (name=="restored" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("traffic"|"1"))) {
                tile_roundtrip::verify(&view,cx).await;
            }
            if name=="settings-remoteHosts-token" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("hosts"|"1"|"settings")){
                host_roundtrip::controls(&view,cx).await;
            }
            if matches!(name,"settings-remoteHosts-deploy"|"settings-remoteHosts-directory") && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("hosts"|"1"|"settings")) {
                host_roundtrip::relay(&view,cx,name.ends_with("-deploy")).await;
            }
            if name=="settings-remoteHosts" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("host-live"|"1")) {
                host_roundtrip::verify(&view,cx).await;
            }
            if name == "settings-integrations-manual" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                for (key, open, domain) in [
                    ("open", true, "feishu"),
                    ("down", true, "feishu"),
                    ("escape", false, "feishu"),
                    ("open", true, "feishu"),
                    ("end", true, "feishu"),
                    ("enter", false, "lark"),
                    ("open", true, "lark"),
                    ("outside", false, "lark"),
                    ("open", true, "lark"),
                    ("first", false, "feishu"),
                ] {
                    match key {
                        "open" => target.click(684., 366.),
                        "outside" => target.click(396., 366.),
                        "first" => target.click(595., 340.),
                        _ => {
                            gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                                w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
                            }).unwrap();
                        }
                    }
                    cx.background_executor().timer(Duration::from_millis(190)).await;
                    view.update_in(cx, |v, _, _| v.check_platform(open, domain)).unwrap();
                    if key == "down" || (key == "open" && domain == "lark") {
                        let name = if key == "down" { "settings-platform-highlight" }
                                   else { "settings-platform-selected" };
                        let hwnd = target.hwnd;
                        cx.background_executor().spawn(async move { capture(hwnd, name) }).await;
                    }
                }
                let executor = cx.background_executor().clone();
                let wait = |ms| executor.timer(Duration::from_millis(ms));
                let hwnd = target.hwnd;
                let shot = |state| {
                    let name = format!("settings-platform-{state}");
                    executor.spawn(async move { capture(hwnd, &name) })
                };
                let check = |cx: &mut gpui::AsyncWindowContext, row| {
                    view.update_in(cx, |v, _, _| {
                        v.check_platform(true, "feishu");
                        v.check_task_picker("BotPlatform", 0, row);
                    }).unwrap();
                };
                target.left_down(684., 366.);
                wait(180).await;
                check(cx, 0);
                shot("held").await;
                target.send(WM_MOUSEMOVE, 593., 393., true);
                wait(150).await;
                check(cx, 1);
                shot("drag").await;
                target.send(WM_MOUSEMOVE, 396., 393., true);
                wait(145).await;
                check(cx, 1);
                shot("outside").await;
                target.left_up(396., 393.);
                wait(160).await;
                view.update_in(cx, |v, _, _| v.check_platform(false, "feishu")).unwrap();
                shot("cancel").await;
                target.click(684., 366.);
                wait(150).await;
                target.left_down(593., 393.);
                wait(150).await;
                check(cx, 1);
                shot("row-held").await;
                target.left_up(593., 367.);
                wait(150).await;
                view.update_in(cx, |v, _, _| v.check_platform(false, "feishu")).unwrap();
                target.left_down(684., 366.);
                wait(160).await;
                target.left_up(593., 393.);
                wait(165).await;
                view.update_in(cx, |v, _, _| v.check_platform(false, "lark")).unwrap();
                eprintln!("Platform picker: hover, held drag, outside cancellation and final release verified");
            }
            if name == "settings-schedules-defaults-menu" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("end").unwrap(), cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(185)).await;
                let p = view.update_in(cx, |v, _, _| v.group_menu_point(21)).unwrap();
                target.click(p.x.into(), p.y.into());
                cx.background_executor().timer(Duration::from_millis(180)).await;
                view.update_in(cx, |v, _, _| v.check_picked_group("oc_weekly_19")).unwrap();
                eprintln!("Scrolled picker chose the right group among duplicate labels");
            }
            if name == "settings-schedules-pickers" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                let p = view.update_in(cx, |v, _, _| {
                    v.check_task_picker("Agent", 0, 0);
                    v.task_picker_point()
                }).unwrap();
                target.send(WM_MOUSEMOVE, p.x.into(), f32::from(p.y) + 26., false);
                cx.background_executor().timer(Duration::from_millis(135)).await;
                view.update_in(cx, |v, _, _| v.check_task_picker("Agent", 0, 1)).unwrap();
                let hwnd = target.hwnd;
                cx.background_executor().spawn(async move { capture(hwnd, "settings-schedules-picker-hover") }).await;
                target.left_down(p.x.into(), p.y.into());
                cx.background_executor().timer(Duration::from_millis(150)).await;
                for key in ["c", "u"] {
                    gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
                    }).unwrap();
                }
                target.left_up(p.x.into(), f32::from(p.y) + 26.);
                cx.background_executor().timer(Duration::from_millis(165)).await;
                view.update_in(cx, |v, _, _| v.check_task_picker("Agent", 0, 4)).unwrap();
                let hwnd = target.hwnd;
                cx.background_executor().spawn(async move { capture(hwnd, "settings-schedules-picker-prefix") }).await;
                eprintln!("Agent picker: typing cu took over from a held mouse without committing");
            }
            if name == "settings-schedules-selection" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                let executor = cx.background_executor().clone();
                let wait = |ms| executor.timer(Duration::from_millis(ms));
                let hwnd = target.hwnd;
                let shot = |state| {
                    let name = format!("settings-schedules-editor-{state}");
                    executor.spawn(async move { capture(hwnd, &name) })
                };
                let (x, y, offset) = view.update_in(cx, |v, _, _| v.task_scroll_probe(false)).unwrap();
                assert_eq!(offset, 0.);
                target.left_down(x, y);
                wait(155).await;
                view.update_in(cx, |v, _, _| assert_eq!(v.task_scroll_probe(true).2, 0.)).unwrap();
                shot("held").await;
                target.left_up(x - 70., y + 390.);
                wait(155).await;
                view.update_in(cx, |v, _, _| assert_eq!(v.task_scroll_probe(false).2, 1.)).unwrap();
                shot("bottom").await;
                settings.update(cx, |v, w, cx| {
                    assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 8..14);
                }).unwrap();
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("tab").unwrap(), cx);
                }).unwrap();
                wait(290).await;
                view.update_in(cx, |v, _, _| assert!(v.task_scroll_probe(false).2 < 0.05)).unwrap();
                shot("returned").await;
                eprintln!("Task editor thumb preserved selection, Tab revealed the execution card");
            }
            if name == "settings-schedules-runs-range" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                let executor = cx.background_executor().clone();
                let wait = |ms| executor.timer(Duration::from_millis(ms));
                let hwnd = target.hwnd;
                let shot = |state| {
                    let name = format!("settings-schedules-history-scroll-{state}");
                    executor.spawn(async move { capture(hwnd, &name) })
                };
                let (x, y, offset) = view.update_in(cx, |v, _, _| v.history_scroll_probe(false)).unwrap();
                assert_eq!(offset, 0.);
                target.left_down(x, y);
                wait(160).await;
                view.update_in(cx, |v, _, _| assert_eq!(v.history_scroll_probe(true).2, 0.)).unwrap();
                shot("held").await;
                // Release over the cards, without sending the last motion first.
                target.left_up(x - 80., y + 300.);
                wait(160).await;
                view.update_in(cx, |v, _, _| assert_eq!(v.history_scroll_probe(false).2, 1.)).unwrap();
                shot("bottom").await;
                wait(850).await;
                shot("idle").await;
                // Dispatch outside the SettingsWindow entity borrow. The key
                // handler itself updates that entity when it scrolls the sheet.
                gpui::AnyWindowHandle::from(settings).update(cx, |_, w, cx| {
                    w.dispatch_keystroke(gpui::Keystroke::parse("home").unwrap(), cx);
                }).unwrap();
                wait(150).await;
                view.update_in(cx, |v, _, _| assert_eq!(v.history_scroll_probe(false).2, 0.)).unwrap();
                shot("home").await;
                eprintln!("Run history thumb tracked off-center press, release, fade and Home with selection");
            }
            if name == "settings-schedules-runs-empty" {
                history_close_tracking(&view, cx).await;
            }
            if name == "settings-schedules-connected" {
                // The state changes under the mouse, without moving the task.
                // A release must never send the opposite command.
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                let hwnd = target.hwnd;
                target.left_down(356., 206.);
                cx.background_executor().timer(Duration::from_millis(160)).await;
                cx.background_executor().spawn(async move {
                    capture(hwnd, "settings-schedules-toggle-held")
                }).await;
                view.update_in(cx, |v, _, cx| v.fixture_schedule_refresh(true, cx)).unwrap();
                cx.background_executor().timer(Duration::from_millis(180)).await;
                view.update_in(cx, |v, _, _| assert!(!v.switches.pressed.has_active_press())).unwrap();
                target.left_up(356., 206.);
                cx.background_executor().timer(Duration::from_millis(140)).await;
                cx.background_executor().spawn(async move {
                    capture(hwnd, "settings-schedules-toggle-refreshed")
                }).await;
                view.update_in(cx, |v, _, cx| v.fixture_schedule_refresh(false, cx)).unwrap();
                eprintln!("A refresh from Pause to Resume cancelled the held task button");
            }
            if name == "settings-integrations-feishu-collaborators" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                view.update_in(cx, |v, _, cx| v.check_grants(3, cx)).unwrap();
                target.click(678., 418.);
                cx.background_executor().timer(Duration::from_millis(230)).await;
                view.update_in(cx, |v, _, cx| v.check_grants(2, cx)).unwrap();
                cx.background_executor().timer(Duration::from_millis(280)).await;
                let hwnd = target.hwnd;
                cx.background_executor().spawn(async move { capture(hwnd, "settings-integrations-feishu-collaborators-zh") }).await;
                target.click(686., 426.);
                cx.background_executor().timer(Duration::from_millis(230)).await;
                view.update_in(cx, |v, _, cx| v.check_grants(0, cx)).unwrap();
                cx.background_executor().spawn(async move { capture(hwnd, "settings-integrations-feishu-collaborators-empty") }).await;
                eprintln!("Feishu collaborators: individual revoke and revoke all used isolated grants");
            }
            if name == "settings-integrations-feishu-oauth" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                for (action, state, label) in [
                    ("copy","copied","settings-integrations-feishu-oauth-copy"),
                    ("login","login","settings-integrations-feishu-oauth-consent"),
                    ("","active","settings-integrations-feishu-oauth-active"),
                    ("refresh","refreshing","settings-integrations-feishu-oauth-refreshing"),
                    ("","error","settings-integrations-feishu-oauth-error"),
                    ("refresh","success","settings-integrations-feishu-oauth-success"),
                    ("","zh","settings-integrations-feishu-oauth-zh"),
                    ("revoke","revoked","settings-integrations-feishu-oauth-revoked"),
                ] {
                    if !action.is_empty() {
                        let (x,y) = view.update_in(cx, |v, _, _| v.services.oauth_center(action)).unwrap();
                        target.click(x,y);
                        cx.background_executor().timer(Duration::from_millis(180)).await;
                    }
                    view.update_in(cx, |v, _, cx| v.finish_fixture_oauth(state,cx)).unwrap();
                    cx.background_executor().timer(Duration::from_millis(260)).await;
                    let hwnd=target.hwnd;
                    cx.background_executor().spawn(async move {capture(hwnd,label)}).await;
                }
                eprintln!("Feishu OAuth: isolated consent, callback copy, refresh, retry and revoke passed");
            }
            if name == "settings-integrations-feishu-change-editor" {
                let settings = view.update_in(cx, |v, _, _| v.settings_window.unwrap()).unwrap();
                let target = settings.update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                let _pointer = tile_roundtrip::FixturePointer::new(target);
                target.click(555., 437.);
                cx.background_executor().timer(Duration::from_millis(170)).await;
                settings.update(cx, |v, w, cx| {
                    v.replace_text_in_range(None, "dummy-fixture", w, cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(160)).await;
                target.click(656., 527.);
                for (pending, label) in [(true, "settings-integrations-feishu-saving"),
                                         (false, "settings-integrations-feishu-rejected")] {
                    cx.background_executor().timer(Duration::from_millis(260)).await;
                    let hwnd = target.hwnd;
                    cx.background_executor().spawn(async move { capture(hwnd, label) }).await;
                    view.update_in(cx, |v, _, cx| v.fixture_bot_connect(pending, cx)).unwrap();
                }
                eprintln!("Feishu connection: pending, masked failure and retry without losing the bot draft");
            }
            if matches!(name,"settings-integrations-scan-start"|"settings-integrations-qr"|"settings-integrations-feishu-grant-start"|"settings-integrations-feishu-grant") {
                view.update_in(cx, |v,_,cx| v.fixture_scan_cancel(cx)).unwrap();
            }
            if name=="settings-integrations" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("agent-settings"|"1")) {
                agent_settings(&view,cx).await;
            }
            if name=="settings-integrations" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("web"|"1")) {
                web_settings(&view,cx).await;
            }
            if matches!(name,"settings-remoteHosts"|"settings-integrations")
                && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1" | "settings" | "split")) {
                let target = view.update_in(cx,|v,_,cx| v.settings_window.unwrap()
                    .update(cx,|_,w,_| LightTarget::new(w)).unwrap()).unwrap();
                for (from,to) in [(215.,300.),(300.,215.)] {
                    target.send(WM_MOUSEMOVE, from, 225., false);
                    target.send(WM_LBUTTONDOWN, from, 225., true);
                    target.send(WM_MOUSEMOVE, to, 225., true);
                    target.send(WM_LBUTTONUP, to, 225., false);
                    target.send(WM_MOUSEMOVE, 510., 26., false);
                    cx.background_executor().timer(Duration::from_millis(270)).await;
                    view.update_in(cx, |v,_,_|assert_eq!(v.settings_split.sidebar(),to)).unwrap();
                    if to == 300. {
                        let label=if name=="settings-remoteHosts"{"settings-split-hosts"}else{"settings-split-integrations"};
                        cx.background_executor().spawn(async move { capture(handle, label) }).await;
                    }
                }
            }
            if name == "main-light" && std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("about") {
                about_states(&view,cx).await;
            }
            if name == "settings-developer" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "settings" | "split")) {
                developer_states(&view, cx).await;
            }
            if name == "main-light" && matches!(capture_mode.as_str(),"agents-switch" | "agents-opening" | "agents-context" | "agents-web" | "agents-links" | "agents-pictures" | "agents-folders") {
                switch_roundtrip::verify(&view,cx).await;
                let result=match capture_mode.as_str() {
                    "agents-opening" => "Opening states passed",
                    "agents-context" => "Context checks passed",
                    "agents-web" => "Web checks passed",
                    "agents-links" => "Path checks passed",
                    "agents-pictures" => "Picture checks passed",
                    "agents-folders" => "Folder sheets passed",
                    _ => "Live server handoff passed",
                };
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"),result).unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
            if name == "main-light" && matches!(capture_mode.as_str(), "view-menus" | "agents-window" | "agents-only" | "agents-editors" | "agents-model-submit") {
                if !matches!(capture_mode.as_str(), "agents-only" | "agents-editors" | "agents-model-submit") {
                    app_menu_states(&view, cx).await;
                }
                let result = if capture_mode != "view-menus" {
                    deck_roundtrip::verify(&view, cx).await;
                    "Agents window checks passed"
                } else { "View menu checks passed" };
                std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), result).unwrap();
                view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                return;
            }
            if (name == "main-light" && capture_mode == "window-menus")
                || (name == "restored" && matches!(capture_mode.as_str(), "1" | "traffic" | "utilities" | "selection")) {
                app_menu_states(&view, cx).await;
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1"|"utilities")){
                    about_states(&view,cx).await;
                }
            }
            if name == "settings-interface" {
                let (main, settings) = view.update_in(cx, |this, win, cx| {
                    let target = this.settings_window.unwrap().update(cx, |_, w, _| LightTarget::new(w)).unwrap();
                    (own_handle(win), target)
                }).unwrap();
                let _pointer=tile_roundtrip::FixturePointer::new(settings);
                cx.background_executor().spawn(async move { capture(main, "lights-inactive") }).await;
                for x in [26.,49.,72.,241.,277.]{
                    settings.expect_hit(x,26.,false,cx).await;
                }
                settings.expect_hit(440.,26.,true,cx).await;
                settings.click(49., 26.);
                cx.background_executor().timer(Duration::from_millis(250)).await;
                // GPUI can receive a late native mouse move after activation.
                // Wait for our synthetic hover to reach the button before capture.
                for _ in 0..10 {
                    settings.send(WM_MOUSEMOVE, 105., 26., false);
                    settings.send(WM_MOUSEMOVE, 26., 26., false);
                    cx.background_executor().timer(Duration::from_millis(90)).await;
                    let over = view.update_in(cx, |this, _, cx| {
                        this.settings_window.unwrap().update(cx, |v, _, _| v.lights.hovered()).unwrap()
                    }).unwrap();
                    if over { break; }
                }
                view.update_in(cx, |this, _, cx| {
                    this.settings_window.unwrap().update(cx, |v, win, _| {
                        assert!(v.lights.hovered(), "Settings hover, pointer at {:?}", win.mouse_position());
                    }).unwrap();
                }).unwrap();
                assert_eq!(unsafe {windows_sys::Win32::UI::WindowsAndMessaging::IsIconic(settings.hwnd as _)}, 0);
                cx.background_executor().spawn(async move { capture(handle, "lights-settings") }).await;
                settings.send(WM_MOUSEMOVE, 105., 26., false);
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("tiles"|"traffic"|"window-menus"|"1")) {
                    tile_roundtrip::settings(&view,cx,settings).await;
                }
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "startup" | "settings" | "themes" | "navigation" | "baselines")) {
                    settings_switch_states(&view, cx, settings).await;
                }
                drop(_pointer);
                let settings = if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "navigation" | "baselines")) {
                    settings_navigation_states(&view, cx, settings).await
                } else { settings };
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1" | "settings" | "split")) {
                    settings_split_states(&view, cx, settings).await;
                }
            }
            if matches!(name,"palette-app-icon"|"palette-icon-visibility"){
                use crate::app_icon::{Choice,Visibility};
                let icons=name=="palette-app-icon";
                for key in ["down","enter"] {
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                view.update_in(cx,|this,window,cx|{
                    let p=FuguePreferences::load();
                    if icons {assert_eq!(p.app_icon,Choice::Bright);}
                    else {assert_eq!(p.app_icon_visibility,Visibility::Taskbar);}
                    this.execute_command(Preference(if icons{Opt::AppIcon}else{Opt::AppIconVisibility}),window,cx);
                    assert!(matches!(this.overlay,ActiveOverlay::Value{selected:1,..}),"Reopen on the checked value");
                    cx.notify();
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(420)).await;
                let saved=if icons {"palette-app-icon-saved"} else {"palette-icon-visibility-saved"};
                cx.background_executor().spawn(async move{capture(handle,saved)}).await;
                // CommandPaletteView opens on the checked value. Return to the first
                // row explicitly before applying the default.
                for key in ["up","enter"] {
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                let p=FuguePreferences::load();
                assert_eq!(p.app_icon,Choice::Dynamic);
                assert_eq!(p.app_icon_visibility,Visibility::Both);
            }
            if name=="settings-interface-startup-dark" {
                view.update_in(cx,|this,win,cx|{
                    for cmd in [ToggleKeepRunning,ToggleShowWindowOnLaunch,ToggleColorScheme]{this.execute_command(cmd,win,cx);}
                }).unwrap();
            }
            if name.starts_with("gesture-"){
                view.update_in(cx,|this,win,cx|{
                    let width=f32::from(win.bounds().size.width);
                    eprintln!("{name} visible={} width={width} original={original_width}", this.prefs.sidebar_visible);
                    let tab=this.active_session().unwrap().active_tab().unwrap();
                    assert_eq!(tab.zoomed_pane.is_some(),name=="gesture-zoom","{name}");
                    assert_eq!(this.prefs.sidebar_visible,matches!(name,"gesture-left"|"gesture-revealed"|"gesture-right"),"{name}");
                    let expected=if name=="gesture-hidden" {(original_width-this.prefs.sidebar_width).max(window_size::BASE.0)}else{original_width};
                    assert!((width-expected).abs()<2.,"{name}: width {width} vs {expected}");
                    if name.starts_with("gesture-editor"){
                        let m=*this.pane_metrics[&tab.focused_pane].lock().unwrap();
                        assert_eq!(m.program_background.is_some(),name=="gesture-editor","{name} {m:?}");
                    }
                    if name=="gesture-editor-off"{
                        this.execute_command(ToggleMatchBackgrounds,win,cx);
                        this.execute_command(ToggleTrackpadGestures,win,cx);
                        this.execute_command(TabStyleAbove,win,cx);
                        this.execute_command(CloseTab,win,cx);
                    }
                }).unwrap();
            }
            if name.starts_with("pane-border-"){
                view.update_in(cx,|this,win,cx|{
                    let samples=this.pane_border.take_samples();
                    assert!(!samples.is_empty(),"{name} stroke was not painted");
                    if !crate::config::reduce_motion()&&this.prefs.motion!=Motion::Off{
                        if name=="pane-border-left"{
                            assert!(samples.iter().any(|(_,alpha)|*alpha>0.01&&*alpha<0.99),"missing fade {samples:?}");
                        }
                        if name=="pane-border-moved"{
                            assert!(samples.iter().any(|(x,_)|*x>60.&&*x<590.),"missing spring {samples:?}");
                        }
                    }
                    if name=="pane-border-instant"{assert!(samples.iter().all(|(x,a)|*x<50.&&*a==1.));}
                    if name=="pane-border-palette"{
                        let entries=FugueWorkspace::filtered_palette_items("border on active",&this.prefs,&this.pane_actions(win));
                        assert_eq!(entries[0].title,"Hide Border on Active Pane");
                        this.overlay=ActiveOverlay::None;
                        this.execute_command(TogglePaneBorder,win,cx);
                        this.execute_command(CloseTab,win,cx);
                        this.prefs.behavior=Default::default();
                        this.prefs.save();
                        cx.notify();
                    }
                    eprintln!("{name} painted {} samples",samples.len());
                }).unwrap();
            }
            if name=="settings-border-padding"{
                view.update_in(cx,|this,_,cx|{
                    let p=FuguePreferences::load();
                    assert_eq!((p.behavior.horizontal,p.behavior.vertical),(15.,8.));
                    assert_eq!(p.behavior.border_color,crate::palette_options::BorderColor::Custom);
                    assert_eq!(p.behavior.border_transition,crate::palette_options::BorderTransition::Move);
                    this.prefs.highlight_active_pane=false;
                    this.prefs.behavior=Default::default();
                    this.prefs.save();
                    cx.notify();
                }).unwrap();
            }
            if name == "settings-search-font" {
                settings_search_actions(&view, cx).await;
            }
            if name.starts_with("settings-search-"){
                view.update_in(cx,|this,_,_|{
                    let expected=match name{
                        "settings-search-terminal"|"settings-search-forward"|"settings-search-cursor"=>SettingsTab::Terminal,
                        "settings-search-origin"=>SettingsTab::Interface,
                        "settings-search-pane"=>SettingsTab::PaneBehavior,
                        "settings-search-advanced"=>SettingsTab::AdvancedFont,
                        _=>SettingsTab::Search,
                    };
                    assert_eq!(this.settings_page,expected,"{name}");
                    assert_eq!(this.search.active(),matches!(name,"settings-search-origin"|"settings-search-forward")==false,"{name}");
                    let s=&this.search;
                    if name=="settings-search-range" {assert_eq!(&s.query[s.line.selected(&s.query)],"spacing");}
                    if name=="settings-search-drag" {assert_eq!(&s.query[s.line.selected(&s.query)],"font");}
                    if name=="settings-search-cursor"{assert!(this.font_ui.scroll.offset().y<px(0.));}
                }).unwrap();
            }
            if matches!(name,"settings-search-long"|"settings-search-preedit"|"settings-remoteHosts-token"){
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                handle.update(cx,|v,win,cx|{
                    let range=v.selected_text_range(false,win,cx).unwrap().range;
                    let caret=v.bounds_for_range(range,Default::default(),win,cx).unwrap();
                    if name=="settings-remoteHosts-token"{
                        assert!(v.text_for_range(0..4,&mut None,win,cx).is_none());
                        assert!(caret.left()>px(450.));
                    }else{
                        assert!(caret.left()>=px(49.) && caret.left()<px(180.) && caret.top()>px(60.),"{caret:?}");
                        if name=="settings-search-long"{assert!(caret.left()>px(160.));}
                        if name=="settings-search-preedit"{
                            v.replace_text_in_range(None,"工具调用",win,cx);
                            assert_eq!(v.marked_text_range(win,cx),None);
                            assert_eq!(v.text_for_range(0..4,&mut None,win,cx).as_deref(),Some("工具调用"));
                        }
                    }
                }).unwrap();
            }
            if name=="close-kept"{close_roundtrip::verify(&view,cx).await;}
            if name=="close-confirm-window"{
                // Exercise Windows' Alt+F4 path on this isolated test window as well.
                cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(),cx);}).unwrap();
                let hwnd=cx.update(|win,_|own_handle(win)).unwrap();
                use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW,WM_CLOSE};
                assert_ne!(unsafe{PostMessageW(hwnd as *mut _,WM_CLOSE,0,0)},0);
                cx.background_executor().timer(Duration::from_millis(300)).await;
            }
            if name.starts_with("close-confirm-"){
                view.update_in(cx,|this,win,cx|{
                    let scope=this.close_prompt.as_ref().expect("busy terminals must be protected").scope;
                    match name{
                        "close-confirm-pane"=>assert!(matches!(scope,CloseScope::Pane(_))),
                        "close-confirm-tab"=>assert!(matches!(scope,CloseScope::Tab(_))),
                        "close-confirm-session"=>assert!(matches!(scope,CloseScope::Session(_))),
                        "close-confirm-window"=>assert_eq!(scope,CloseScope::WindowClose),
                        "close-confirm-quit"=>assert_eq!(scope,CloseScope::Quit),
                        "close-confirm-others"=>{
                            assert!(matches!(scope,CloseScope::OtherPanes(_)));
                            let before=this.focused_pane().unwrap().id;
                            this.go_to_busy(0,win,cx);
                            assert_ne!(this.focused_pane().unwrap().id,before);
                            assert_eq!(this.active_session().unwrap().panes.len(),3);
                        }
                        "close-confirm-zh"=>{
                            let kept=this.focused_pane().unwrap();
                            this.confirm_close(win,cx);
                            assert!(Arc::ptr_eq(&kept,&this.focused_pane().unwrap()));
                            assert_eq!(this.active_session().unwrap().panes.len(),2);
                        }
                        "close-confirm-tabs"=>{
                            assert!(matches!(scope,CloseScope::OtherTabs(_)));
                            let kept=this.focused_pane().unwrap();
                            // A new tab arriving mid-confirmation must not be closed.
                            this.active_session_mut().unwrap().new_tab().unwrap();
                            this.confirm_close(win,cx);
                            let s=this.active_session_mut().unwrap();
                            assert_eq!(s.tabs.len(),3);
                            s.selected_tab=s.tabs[0].id;
                            this.execute_command(CloseOtherTabs,win,cx);
                            this.confirm_close(win,cx);
                            assert!(Arc::ptr_eq(&kept,&this.focused_pane().unwrap()));
                            assert_eq!(this.active_session().unwrap().panes.len(),1);
                            eprintln!("Confirmed pane and tab scopes, stale confirmation rejection, escape cancellation, busy navigation and retained terminal");
                        }
                        _=>unreachable!(),
                    }
                }).unwrap();
                if name=="close-confirm-quit" {
                    quit_roundtrip::verify(&view,cx).await;
                }else if !matches!(name,"close-confirm-others"|"close-confirm-zh"|"close-confirm-tabs"){
                    for key in ["enter","escape"]{
                        cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                        view.update_in(cx,|this,_,_|{
                            assert_eq!(this.close_prompt.is_some(),key=="enter");
                            assert_eq!(this.active_session().unwrap().panes.len(),3);
                        }).unwrap();
                    }
                }
            }

            if name=="settings-remoteHosts-qr-menu"{
                view.update_in(cx,|this,_,cx|this.fixture_import_pairing(cx)).unwrap();
                for _ in 0..100{
                    cx.background_executor().timer(Duration::from_millis(50)).await;
                    if view.update_in(cx,|this,_,_|this.fixture_pairing_done()).unwrap(){break}
                }
            }
            if name=="main-light" && !crate::config::reduce_motion(){
                use crate::cursor_effect::{Effect, PAINTED};
                use std::sync::atomic::Ordering::Relaxed;
                let pane=view.update_in(cx,|this,window,cx|{
                    this.prefs.cursor_shaders=true;
                    this.prefs.cursor_effect=Effect::Rainbow;
                    window.activate_window();
                    cx.notify();
                    this.focused_pane().unwrap().clone()
                }).unwrap();
                // Wait for a visible, settled ConPTY prompt instead of assuming that
                // starting the shell and loading PSReadLine takes a fixed time.
                let mut ready=None;
                for _ in 0..60 {
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    let current=view.update_in(cx,|this,win,_|{
                        let (rows,cell,style,_,_)=pane.snapshot_lines(&this.selected_theme(),this.prefs.terminal_colors);
                        (win.is_window_active()&&style.is_some()&&rows.iter().any(|r|r.cells.iter().any(|c|c.ch.is_alphanumeric()))).then_some(cell)
                    }).unwrap();
                    if current.is_some()&&ready==current{break}
                    ready=current;
                }
                PAINTED.store(0,Relaxed);
                // Exercise several updates; PowerShell can temporarily hide the
                // cursor while it repaints a single line.
                for _ in 0..4{
                    pane.write_input(b"        ");
                    cx.background_executor().timer(Duration::from_millis(170)).await;
                }
                cx.background_executor().timer(Duration::from_millis(800)).await;
                let frames=PAINTED.load(Relaxed);
                let active=view.update_in(cx,|_,win,_|win.is_window_active()).unwrap();
                eprintln!("Local PTY cursor motion: {frames} frames, active={active}");
                if active{assert!(frames>=2,"expected a trail after PTY movement")}
                cx.background_executor().timer(Duration::from_millis(160)).await;
                assert_eq!(PAINTED.load(Relaxed),frames,"trail did not expire");
                view.update_in(cx,|this,_,cx|{
                    this.prefs.cursor_shaders=false;
                    this.prefs.cursor_effect=Effect::default();
                    cx.notify();
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(150)).await;
                pane.write_input(b"\x1b");
                cx.background_executor().timer(Duration::from_millis(350)).await;
                assert_eq!(PAINTED.load(Relaxed),frames,"disabled trail still paints");
            }
            if name == "settings-terminal-added" {
                advanced_font_controls(&view, cx).await;
            }
            let font_keys=match name{
                "settings-remoteHosts-invalid"=>"r e l a y tab d e m o tab p c",
                "settings-remoteHosts-imported"|"settings-remoteHosts-bare-address"=>"escape",
                "settings-remoteHosts-edit"=>"escape",
                "settings-terminal-fonts"=>"c o n s o",
                "settings-terminal-filter"=>"x x x",
                "settings-terminal-empty"=>"backspace backspace backspace enter",
                "settings-terminal-style"=>"down enter",
                "settings-terminal-size"=>"1 4 enter",
                "settings-terminal-advanced"=>"2 enter",
                "settings-terminal-leading"=>"2 5 enter",
                "settings-terminal-fallback"=>"tab s e g o e space u i enter",
                "settings-terminal-cursor"=>"down enter",
                "settings-terminal-blink"=>"down down enter",
                "settings-terminal-custom"=>"3 4 0 enter",
                "settings-terminal-effects"=>"down enter",
                _=>""
            };
            if !font_keys.is_empty(){
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                for key in font_keys.split_whitespace(){
                    gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
            }
            if name.starts_with("settings-remoteHosts-") && font_keys == "escape" {
                // Escape detaches the form immediately. The outgoing sheet
                // still owns the input surface until its last animation frame.
                for _ in 0..60 {
                    if !view.update_in(cx, |v, _, _| v.services.has_sheet()).unwrap() {
                        break;
                    }
                    cx.background_executor().timer(Duration::from_millis(25)).await;
                }
                assert!(!view.update_in(cx, |v, _, _| v.services.has_sheet()).unwrap(),
                    "Host editor did not dismiss after {name}");
            }
            if matches!(name,"settings-interface-icon-menu"|"settings-interface-colors"|"settings-interface-swipe"|"settings-interface-language"|"settings-themes-editor"|"settings-themes-invalid"){
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                let keys=if matches!(name,"settings-interface-icon-menu"|"settings-interface-swipe"|"settings-interface-language"){"down enter"}else if name=="settings-interface-colors"{"down down enter"}else if name=="settings-themes-editor"{
                    "ctrl-a m e r i n o space l i g h t"
                }else{
                    "ctrl-a shift-m i n t tab e 0 f f e c enter"
                };
                for key in keys.split_whitespace(){
                    gpui::AnyWindowHandle::from(handle).update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
            }
            if name == "settings-themes-invalid" {
                // The Enter above committed the valid replacement. Wait for the
                // outgoing editor to release its input barrier before checking
                // the saved theme and opening the next draft.
                for _ in 0..60 {
                    if !view.update_in(cx, |v, _, _| v.themes.sheet_visible()).unwrap() {
                        break;
                    }
                    cx.background_executor().timer(Duration::from_millis(25)).await;
                }
            }
            if let Some(page)=name.strip_prefix("palette-option-"){
                let keys=match page{
                    "count"=>{
                        assert_eq!(view.update_in(cx,|v,_,_|match &v.overlay{
                            ActiveOverlay::Value{selected,..}=>*selected,_=>panic!()
                        }).unwrap(),3);
                        "down down enter"
                    },
                    "color"|"invalid"|"typed"|"spacing"|"padding"=>"enter",
                    "notice"=>"escape",
                    _=>""
                };
                for key in keys.split_whitespace(){
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                view.update_in(cx,|this,win,cx|{
                    if page=="invalid"{assert!(matches!(&this.overlay,ActiveOverlay::Value{page:ValuePage::Preference(Opt::Height),text,..} if text=="101%"))}
                    if page=="notice"{
                        assert!(!this.cancel_link());
                        assert!(this.prefs.link_approvals.is_empty());
                        assert_eq!(this.prefs.behavior.horizontal,24.);
                        let pane=this.focused_pane().unwrap();
                        let m=*this.pane_metrics[&pane.id].lock().unwrap();
                        let original=original_grid.unwrap();
                        assert_eq!(m.line_h, this.prefs.terminal_cell(win.scale_factor()).height);
                        assert!(m.line_h > original.line_h);
                        assert!((m.cell_w-original.cell_w-2./win.scale_factor()).abs()<0.01);
                        assert!((m.origin_x-original.origin_x-14.).abs()<0.01);
                        assert!(m.cols<original.cols&&m.rows<original.rows);
                        eprintln!("Original grid {original:?}, adjusted {m:?}");
                        this.execute_command(CloseTab,win,cx);
                        this.prefs.max_tab_icons=3;
                        this.prefs.tab_icon_color=Default::default();
                        this.prefs.behavior=Default::default();
                        this.prefs.typography=Default::default();
                        this.prefs.save();
                        eprintln!("Palette choices, filtered indices, invalid values, persistence, live spacing, Ctrl-click and approval cancellation verified");
                    }
                }).unwrap();
            }
            if name=="pane-transfer-floating"{
                view.update_in(cx,|this,window,cx|{
                    this.execute_command(MovePaneToTab,window,cx);
                    let t=this.active_session_mut().unwrap().active_tab_mut().unwrap();
                    t.focus(t.layout.pane_ids()[0]);
                    cx.notify();
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(220)).await;
                view.update_in(cx,|this,window,cx|{
                    assert!(matches!(this.overlay,ActiveOverlay::None));
                    this.execute_command(CloseTab,window,cx);
                    let s=this.active_session_mut().unwrap();
                    assert_eq!(s.tabs.len(),1);
                    s.tabs[0].label=None;
                    moving_pane=None;
                    eprintln!("Pane transfer retained shell variables, scrollback, duplicate IDs, source selection, destination focus and floating layers");
                }).unwrap();
            }
            if name=="pane-action-move-search"{
                cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(),cx);}).unwrap();
                view.update_in(cx,|this,win,cx|{
                    let tab=this.active_session().unwrap().active_tab().unwrap();
                    assert_eq!(tab.focused_pane,tab.layout.pane_ids()[0]);
                    this.execute_command(CloseTab,win,cx);
                }).unwrap();
            }
            if name=="main-light" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("agent-hooks"|"1")) {
                session_start_roundtrip::verify(&view, cx).await;
            }
            if name=="main-light" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("header"|"1")){
                pane_drag_states(&view,cx).await;
                if std::env::var("FUGUE_GPUI_CAPTURE").as_deref()==Ok("header") {
                    std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Pane header checks passed").unwrap();
                    view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                    return;
                }
            }
            if name=="settings-terminal" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("numeric"|"1")) {
                numeric_settings(&view,cx).await;
            }
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("restore"|"1")){
                if name=="main-light"{restore_palette(&view,cx).await;}
                if name=="settings-terminal"{restore_preferences(&view,cx).await;}
            }
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("paths"|"1")){
                if name=="main-light"{path_states(&view,cx).await;}
                if name=="settings-terminal"{path_preferences(&view,cx).await;}
            }
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("shell"|"restore"|"1")){
                if name=="main-light"{shell_states(&view,cx).await;}
                if name=="settings-terminal"{shell_preferences(&view,cx).await;}
            }
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("keyboard"|"1")){
                if name=="settings-terminal"{keyboard_preferences(&view,cx).await;}
                if name=="main-light"{sequence_states(&view,cx).await;resize_states(&view,cx).await;}
            }
            if name=="settings-terminal" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("history"|"selection"|"keyboard"|"1")){scrolling_settings(&view,cx).await;}
            if name=="main-light"&&matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1"|"context")){context_states(&view,cx).await;}
            if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1"|"selection"|"context")){
                if name=="main-light"{selection_states(&view,cx).await;}
                }
            if name=="settings-terminal" && matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("selection"|"keyboard"|"1")){
                selection_preferences(&view,cx).await;
            }
            if name == "find-bar" {
                find_states(&view, cx).await;
                // The focused Find run needs no settings or window-state checks.
                if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("find") {
                    std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Terminal find checks passed").unwrap();
                    view.update_in(cx, |_, _, cx| cx.quit()).unwrap();
                    return;
                }
            }
            if name=="session-switcher" {
                session_switcher_states(&view,cx).await;
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1"|"switcher")) {
                    directory_roundtrip::verify(&view,cx).await;
                }
            }
            if name == "theme-page-dark" {
                view.update_in(cx, |v, _, _| {
                    assert_eq!(v.prefs.tab_style, TabStyle::Left);
                    assert!(matches!(v.overlay, ActiveOverlay::Value { page: ValuePage::Theme(true), .. }));
                }).unwrap();
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("down").unwrap(), cx)).unwrap();
                view.update_in(cx, |v, _, _| {
                    assert!(matches!(v.overlay, ActiveOverlay::Value { selected: 1, .. }));
                }).unwrap();
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)).unwrap();
                view.update_in(cx, |v, _, _| {
                    assert_eq!(v.prefs.tab_style, TabStyle::Left);
                    assert!(matches!(v.overlay, ActiveOverlay::None));
                    assert_eq!(v.selected_theme().id, "merino-dark");
                }).unwrap();
            }
            if comparing && name == "palette-shortcut-page" {
                // The baseline pass skips shortcut-conflict, which normally
                // backs out of the shortcut list, search and root palette.
                for _ in 0..3 {
                    cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx)).unwrap();
                }
                view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::None))).unwrap();
            }
            if palette_style && matches!(name, "palette-shortcut-page" | "theme-page-dark") {
                view.update_in(cx, |this, _, cx| {
                    this.overlay = ActiveOverlay::None;
                    if name == "theme-page-dark" { this.prefs.set_tab_style(TabStyle::Above); }
                    this.prefs.dark_mode = false;
                    cx.notify();
                }).unwrap();
            }
            if name=="palette-root"{
                if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(), Ok("1"|"palette"|"palette-style")) {
                    palette_states(&view,cx).await;
                }
                cx.update(|window,cx|{window.dispatch_keystroke(gpui::Keystroke::parse("ctrl-enter").unwrap(),cx);}).unwrap();
                view.update_in(cx,|this,_,_|assert!(matches!(this.overlay,ActiveOverlay::Shortcuts)&&this.palette_editor.busy())).unwrap();
                cx.update(|window,cx|{window.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(),cx);}).unwrap();
                view.update_in(cx,|this,_,_|assert!(!this.palette_editor.busy())).unwrap();
            }
            if name.starts_with("palette-host-"){
                view.update_in(cx,|this,_,_|{
                    let ActiveOverlay::Hosts(p)=&this.overlay else{panic!("Expected host picker at {name}")};
                    if name=="palette-host-remote"||name=="palette-host-edit"{assert_eq!(p.selected,1);}
                    if name=="palette-host-retry"{assert!(p.pending.is_none()&&p.error.is_some());}
                }).unwrap();
                let keys=match name{
                    "palette-host-remote"=>"escape down down down enter",
                    "palette-host-add"=>"backspace enter",
                    "palette-host-retry"=>"backspace escape escape",
                    "palette-host-move"|"palette-host-return"=>"enter",
                    _=>""
                };
                let before=view.update_in(cx,|this,_,_|{
                    let s=this.active_session().unwrap();
                    let tab=s.active_tab().unwrap();
                    (s.id,tab.id,tab.pane_ids().into_iter().map(|p|s.panes[&p].clone()).collect::<Vec<_>>())
                }).unwrap();
                for key in keys.split_whitespace(){
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                }
                view.update_in(cx,|this,win,cx|{
                    match name{
                        "palette-host-remote"=>assert!(matches!(&this.overlay,ActiveOverlay::Hosts(p) if p.kind==host_palette::Kind::Add)),
                        "palette-host-add"=>{
                            assert!(matches!(this.overlay,ActiveOverlay::SessionSwitcher{..}));
                            this.execute_command(OpenCommandPalette,win,cx);
                            this.execute_command(AddRemoteHost,win,cx);
                        }
                        "palette-host-retry"=>assert!(matches!(this.overlay,ActiveOverlay::CommandPalette{..})),
                        "palette-host-move"|"palette-host-return"=>{
                            let s=this.active_session().unwrap();
                            assert_ne!(before.0,s.id);
                            assert_eq!(before.1,s.selected_tab);
                            assert_eq!(before.2.len(),2);
                            assert!(before.2.iter().all(|p|Arc::ptr_eq(&s.panes[&p.id],p)));
                            if name=="palette-host-return"{
                                assert_eq!(s.name,"regression");
                                this.execute_command(CloseTab,win,cx);
                            }
                        }
                        _=>{}
                    }
                }).unwrap();
            }
            if name == "palette-host-edit" {
                let route = |v: &FugueWorkspace| (
                    v.settings_window.map(|handle| handle.window_id()),
                    v.settings_page, v.search.query.clone(), v.active_session,
                    v.active_session().map(|s| s.selected_tab),
                );
                let before = view.update_in(cx, |v, _, _| route(v)).unwrap();
                cx.update(|win, cx| {
                    win.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(), cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(300)).await;
                view.update_in(cx, |v, w, cx| {
                    v.verify_selected_host(v.remote_hosts[1].record.id);
                    assert!(v.workspace_host_sheet(cx).is_some());
                    assert_eq!(route(v), before);
                    assert!(!v.terminal_is_target(w));
                    assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 0..6);
                    v.replace_and_mark_text_in_range(None, "工作室", Some(3..3), w, cx);
                    assert_eq!(v.marked_text_range(w, cx), Some(0..3));
                    v.replace_text_in_range(None, "工作室", w, cx);
                    assert_eq!(v.text_query(), Some("工作室"));
                }).unwrap();
                cx.update(|win, cx| {
                    for key in ["tab", "tab"] {
                        win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx);
                    }
                }).unwrap();
                view.update_in(cx, |v, w, cx| {
                    assert!(v.workspace_host_line().unwrap().2);
                    assert!(v.text_for_range(0..1, &mut None, w, cx).is_none());
                }).unwrap();
                cx.update(|win, cx| {
                    win.dispatch_keystroke(gpui::Keystroke::parse("escape").unwrap(), cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(300)).await;
                view.update_in(cx, |v, w, _| {
                    assert!(v.workspace_host.is_none());
                    assert_eq!(route(v), before);
                    assert_eq!(v.remote_hosts[1].record.display_name(), "Studio");
                    assert!(v.focus_handle.is_focused(w));
                    assert!(v.terminal_is_target(w));
                }).unwrap();
                eprintln!("Workspace host editor kept the Settings route and discarded the draft");
            }
            if name.starts_with("pane-menu-"){
                let target=view.update_in(cx,|this,_,_|{
                    assert!(matches!(this.overlay,ActiveOverlay::PaneMenu(_)));
                    let source=this.focused_pane().unwrap();
                    this.relay_partner(source.id).map(|p|p.id)
                }).unwrap();
                let keys:&[&str]=match name{
                    "pane-menu-single"=>&["down","down","enter","escape"],
                    "pane-menu-partner"=>&["down","down","down","down","enter"],
                    // Split actions are disabled while zoomed, so one step after Reset lands on Float.
                    _=>&["down","down","down","down","down","down","down","enter"],
                };
                for (i,key) in keys.iter().enumerate(){
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(70)).await;
                    if name=="pane-menu-single" && i==2 {
                        view.update_in(cx,|this,_,_|assert!(matches!(this.overlay,ActiveOverlay::Relay(_)))).unwrap();
                    }
                }
                view.update_in(cx,|this,win,cx|{
                    assert!(matches!(this.overlay,ActiveOverlay::None));
                    if name=="pane-menu-partner" {assert_eq!(this.focused_pane().unwrap().id,target.unwrap());}
                    if name=="pane-menu-zoomed" {
                        let tab=this.active_session().unwrap().active_tab().unwrap();
                        assert!(tab.zoomed_pane.is_none());
                        assert!(tab.floating.is_empty());
                        assert_eq!(tab.pane_ids().len(),2);
                        // Focus Partner switched back to the source. Reset the receiving PTY.
                        this.execute_command(FocusNextPane,win,cx);
                        let pane=this.focused_pane().unwrap();
                        assert_eq!(Some(pane.id),target);
                        assert!(pane.search("fixture-42 traex").total()>0);
                        this.execute_command(ResetTerminal,win,cx);
                        assert!(pane.search("fixture-42 traex").total()==0);
                        this.execute_command(CloseTab,win,cx);
                        eprintln!("Header menu relay, focus partner, skip disabled splits and restore zoom verified");
                    }
                }).unwrap();
            }
            if name=="palette-agent-relay"{
                let nested=FuguePreferences::config_path().with_file_name("handoff-fixture").join("workspace #2");
                std::fs::create_dir_all(&nested).unwrap();
                let shell=view.update_in(cx,|this,_,_|this.focused_pane().unwrap()).unwrap();
                shell.write_input(b"Set-Location -LiteralPath 'workspace #2'\r");
                for _ in 0..40{
                    if *shell.cwd.lock().unwrap()==nested.to_string_lossy(){break;}
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                }
                assert_eq!(*shell.cwd.lock().unwrap(),nested.to_string_lossy(),"OSC 7 should report the current PowerShell directory");
                relay_interactions(&view, cx, handle).await;
                // Filter leaves split, tab, compare and the four roles. Switch to Implement Plan.
                for key in ["down","down","down","down","enter"]{
                    cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(75)).await;
                }
                view.update_in(cx,|this,_,cx|{
                    assert_eq!(FuguePreferences::load().relay_role,crate::relay::Role::ImplementPlan);
                    assert!(matches!(&this.overlay,ActiveOverlay::Relay(page) if page.selected == 4));
                    this.insert_committed_text(" test-note");
                    cx.notify();
                }).unwrap();
                cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(),cx);}).unwrap();
                let mut live=false;
                for _ in 0..65{
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    let pane=view.update_in(cx,|this,_,_|this.focused_pane().unwrap()).unwrap();
                    if pane.search("fixture-42 traex").total()>0{live=true;break;}
                }
                assert!(live,"Handoff should reach the new PTY");
                view.update_in(cx,|this,_,_|{
                    let archive=nested.join(".fugue/relay/latest.md");
                    let body=std::fs::read_to_string(archive).unwrap();
                    assert!(body.contains("test-note")&&body.contains("Implement Plan")&&body.contains("TRAE"));
                    assert_eq!(this.active_session().unwrap().active_tab().unwrap().pane_ids().len(),2);
                    let pane=this.focused_pane().unwrap();
                    assert_eq!(*pane.cwd.lock().unwrap(),nested.to_string_lossy());
                    this.prefs.relay_role=Default::default();
                    this.prefs.save();
                }).unwrap();
                eprintln!("Relay filter, role persistence, archive and new PTY delivery verified with echo");
            }
            if name=="shortcut-conflict" {
                // Escape must cancel the conflict without changing either binding.
                for (i,key) in ["escape","enter","x","ctrl-n","enter","escape","escape","escape","escape","ctrl-n"].iter().enumerate(){
                    cx.update(|window,cx|{window.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(120)).await;
                    view.update_in(cx,|this,win,cx|{
                        if i<4{
                            assert_eq!(this.prefs.shortcuts.display(NewWindow,""),"Ctrl+N");
                            assert_eq!(this.prefs.shortcuts.display(NewTab,""),"Ctrl+T");
                            assert_eq!(this.palette_editor.busy(),i>0);
                        }else{
                            assert_eq!(this.prefs.shortcuts.display(NewWindow,""),"");
                            assert_eq!(this.prefs.shortcuts.display(NewTab,""),"Ctrl+N");
                            assert_eq!(FuguePreferences::load().shortcuts,this.prefs.shortcuts);
                        }
                        if i==5{assert!(this.palette_editor.filter.is_empty());}
                        if i==6{assert!(matches!(&this.overlay,ActiveOverlay::CommandPalette{query,..} if query=="Change Shortcut"));}
                        if i==7{assert!(matches!(&this.overlay,ActiveOverlay::CommandPalette{query,..} if query.is_empty()));}
                        if i==8{assert!(matches!(this.overlay,ActiveOverlay::None));}
                        if i==9{
                            assert_eq!(this.active_session().unwrap().tabs.len(),2);
                            this.execute_command(CloseTab,win,cx);
                            this.prefs.shortcuts=Default::default();
                            this.prefs.save();
                        }
                    }).unwrap();
                }
                // Default New Window opens its own session. Activate its full-screen
                // mode, restore the original bounds, and check activation cancels a capture.
                let source=view.update_in(cx,|this,_,_|this.active_session).unwrap();
                cx.update(|win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("ctrl-n").unwrap(),cx);}).unwrap();
                cx.background_executor().timer(Duration::from_millis(700)).await;
                let main=cx.window_handle();
                let other=cx.update(|_,cx|cx.windows().into_iter().filter(|w|w.window_id()!=main.window_id()).find_map(|w|w.downcast::<FugueWorkspace>())).unwrap().expect("New Window must open");
                let new_id=other.update(cx,|other,_,_|{assert_eq!(other.sessions.len(),1);other.active_session}).unwrap();
                assert_ne!(new_id,source);
                view.update_in(cx,|this,_,_|{assert_eq!(this.active_session,source);assert_eq!(this.sessions.len(),1);}).unwrap();
                let handle=gpui::AnyWindowHandle::from(other);
                let before=other.update(cx,|_,window,_|window.bounds()).unwrap();
                for full in [true,false]{
                    handle.update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("ctrl-alt-f").unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(600)).await;
                    other.update(cx,|_,win,_|{
                        assert_eq!(win.is_fullscreen(),full);
                        if !full{assert_eq!(win.bounds().size,before.size);}
                    }).unwrap();
                }
                other.update(cx,|view,win,cx|view.execute_command(ChangeShortcut,win,cx)).unwrap();
                handle.update(cx,|_,win,cx|{win.dispatch_keystroke(gpui::Keystroke::parse("enter").unwrap(),cx);}).unwrap();
                other.update(cx,|view,_,_|assert!(view.palette_editor.busy())).unwrap();
                let hwnd=cx.update(|window,_|own_handle(window)).unwrap();
                unsafe {windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(hwnd as *mut _);}
                cx.background_executor().timer(Duration::from_millis(300)).await;
                other.update(cx,|view,win,cx|{
                    assert!(!view.palette_editor.busy());
                    view.execute_command(CloseWindow,win,cx);
                }).unwrap();
                cx.background_executor().timer(Duration::from_millis(400)).await;
                view.update_in(cx,|this,_,_|{
                    assert_eq!(this.sessions.len(),1);
                    assert_eq!(this.active_session,source);
                    assert!(this.focused_pane().unwrap().accepts_input());
                }).unwrap();
                eprintln!("New window session, fullscreen restoration and focus cancellation verified");
                eprintln!("Recorded shortcut, rejected unmodified key, cancelled and confirmed reassignment, reloaded binding and opened a tab");
            }
            if name=="settings-shortcuts-ime"{
                let handle=view.update_in(cx,|this,_,_|this.settings_window.unwrap()).unwrap();
                handle.update(cx,|v,win,cx|v.replace_text_in_range(None,"Window",win,cx)).unwrap();
                view.update_in(cx,|this,_,_|{
                    assert_eq!(this.settings_editor.filter,"New Window");
                    assert!(!this.search.active() && !this.settings_editor.busy());
                }).unwrap();
            }
            if name=="settings-shortcuts" {
                let target=view.update_in(cx,|v,_,cx|v.settings_window.unwrap().update(cx,|_,w,_| LightTarget::new(w)).unwrap()).unwrap();
                target.expect_hit(714.,26.,false,cx).await;
                let settings=view.update_in(cx,|this,_,cx|{
                    this.settings_editor.focused=true;
                    this.settings_editor.insert("New Tab");
                    cx.notify();
                    this.settings_window.unwrap()
                }).unwrap();
                for (i,key) in ["enter","ctrl-shift-w","escape","enter","ctrl-alt-y","enter","backspace","escape"].iter().enumerate(){
                    gpui::AnyWindowHandle::from(settings).update(cx,|_,win,cx|{
                        win.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);
                    }).unwrap();
                    // Escape keeps the sheet's input barrier until its exit completes.
                    cx.background_executor().timer(Duration::from_millis(if i==2 { 260 } else { 100 })).await;
                    view.update_in(cx,|this,_,_|{
                        assert_eq!(this.prefs.shortcuts.display(NewTab,""),if i<4{"Ctrl+T"}else{"Ctrl+Alt+Y"});
                        assert_eq!(this.prefs.shortcuts.display(CloseWindow,""),"Ctrl+Shift+W");
                        if i==6{assert!(this.settings_editor.busy());}
                        if i==7{
                            assert!(!this.settings_editor.busy());
                            this.prefs.shortcuts=Default::default();
                            this.prefs.save();
                        }
                    }).unwrap();
                }
                eprintln!("Settings shortcut filter, conflict cancellation, change and bare Backspace passed");
            }
            if name=="palette-status-page" {
                for (i,key) in ["down","enter","enter","down","down","down","down","enter","down","enter","escape"].iter().enumerate(){
                    cx.update(|window,cx|{window.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(70)).await;
                    view.update_in(cx,|this,_,_|{
                        let p=this.prefs.notifications.policy(Status::Blocked);
                        assert_eq!(p.channels[Channel::Tabs as usize],i!=1);
                        if i==9{assert_eq!(p.tone,Tone::Warning);}
                        assert_eq!(matches!(this.overlay,ActiveOverlay::Choices(_)),i!=10);
                    }).unwrap();
                }
                eprintln!("Blocked status changes in place and returns from sound picker");
            }
            if name=="palette-go-to-directory" {
                view.update_in(cx,|this,_,cx|{
                    assert!(matches!(this.overlay,ActiveOverlay::Choices(_)));
                    this.insert_committed_text("al");
                    cx.notify();
                }).unwrap();
                for key in ["tab","enter"] {
                    cx.update(|window,cx|{window.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(),cx);}).unwrap();
                    cx.background_executor().timer(Duration::from_millis(350)).await;
                }
                let pane=view.update_in(cx,|this,_,_|{
                    assert!(matches!(this.overlay,ActiveOverlay::None));
                    let pane=this.focused_pane().unwrap();
                    assert!(std::path::Path::new(&*pane.cwd.lock().unwrap()).ends_with("fixture/alpha"));
                    pane
                }).unwrap();
                pane.write_input(b"echo \"cwd-$((Get-Location).Path.Split('\\')[-1])\"\r");
                let mut entered=false;
                for _ in 0..45 {
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    if pane.search("cwd-alpha").total()>0{entered=true;break;}
                }
                assert!(entered,"New shell should start in the completed directory");
                view.update_in(cx,|this,window,cx|{
                    this.execute_command(CloseTab,window,cx);
                    this.execute_command(CloseTab,window,cx);
                }).unwrap();
                eprintln!("Directory completion and shell working directory verified");
            }
            if name=="tab-mirror-window" {
                let hwnd=cx.update(|window,_|own_handle(window)).unwrap();
                unsafe {windows_sys::Win32::UI::Input::KeyboardAndMouse::SetActiveWindow(hwnd as *mut _);}
            }
            if name=="tab-mirror-source" {
                let other=mirror.take().unwrap();
                // The source was activated for its screenshot. A background
                // workspace ignores keyboard input, including Ctrl+Shift+W.
                other.update(cx, |v, win, _| {
                    win.activate_window();
                    v.focus_handle.focus(win);
                }).unwrap();
                let deadline = std::time::Instant::now() + Duration::from_secs(3);
                while !other.update(cx, |_, win, _| workspace_active(win)).unwrap() {
                    assert!(std::time::Instant::now() < deadline, "mirror failed to reactivate");
                    cx.background_executor().timer(Duration::from_millis(30)).await;
                }
                gpui::AnyWindowHandle::from(other).update(cx,|_,win,cx|{
                    win.dispatch_keystroke(gpui::Keystroke::parse("ctrl-shift-w").unwrap(),cx);
                }).unwrap();
                let deadline=std::time::Instant::now()+Duration::from_secs(3);
                while other.update(cx,|_,_,_|()).is_ok() {
                    assert!(std::time::Instant::now()<deadline);
                    cx.background_executor().timer(Duration::from_millis(60)).await;
                }
                let source=view.update_in(cx,|source,_,_|{
                    assert_eq!(source.active_session().unwrap().tabs.len(),3);
                    source.focused_pane().unwrap()
                }).unwrap();
                source.write_input(b"echo \"survived-$((6*7))\"\r");
                let mut survived=false;
                for _ in 0..40 {
                    cx.background_executor().timer(Duration::from_millis(100)).await;
                    if source.search("survived-42").total()>0{survived=true;break;}
                }
                assert!(survived,"Closing one mirror must leave the shared process live");
                eprintln!("Source PTY still responsive after closing mirror");
                presentation_roundtrip::verify(presentation.take().unwrap(),&view,cx).await;
            }
        }
        if matches!(std::env::var("FUGUE_GPUI_CAPTURE").as_deref(),Ok("1"|"utilities")) {
            diagnostic_states(&view,cx).await;
        }
        eprintln!("Closing settings");
        let (settings, target) = view.update_in(cx, |this, _, cx| {
            let settings = this.settings_window.take().unwrap();
            let target = settings.update(cx, |_, window, _| LightTarget::new(window)).unwrap();
            (settings, target)
        }).unwrap();
        target.click(26., 26.);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        // The GPUI view can disappear before the OS processes DestroyWindow.
        while settings.update(cx, |_,_,_| ()).is_ok()
            || unsafe { windows_sys::Win32::UI::WindowsAndMessaging::IsWindow(target.hwnd as _) != 0 } {
            assert!(std::time::Instant::now() < deadline, "Settings window remained registered");
            cx.background_executor().timer(Duration::from_millis(30)).await;
        }
        // Let GPUI drain WM_GPUI_CLOSE_ONE_WINDOW before changing the cursor.
        cx.background_executor().timer(Duration::from_millis(60)).await;
        eprintln!("Settings closed. Checking minimization");
        view.update_in(cx, |this, window, _| {
            let (x,y)=crate::chrome::light_origin(this.prefs.tab_style==TabStyle::Above, this.prefs.pane_style==PaneStyle::Compact);
            LightTarget::new(window).click(x+30., y+7.);
        }).unwrap();
        for minimized in [true, false] {
            cx.background_executor().timer(Duration::from_millis(650)).await;
            view.update_in(cx, |_, window, _| {
                // Query this fixture's window only.
                let iconic = unsafe {
                    windows_sys::Win32::UI::WindowsAndMessaging::IsIconic(own_handle(window) as *mut _)
                };
                assert_eq!(iconic != 0, minimized);
                if minimized {
                    use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindowAsync, SW_RESTORE};
                    unsafe { ShowWindowAsync(own_handle(window) as *mut _, SW_RESTORE); }
                }
            }).unwrap();
        }
        eprintln!("Window state checks passed: maximize, restore, minimize, reactivate");
        std::fs::write(FuguePreferences::config_path().with_file_name("passed.txt"), "Window state checks passed").unwrap();
        view.update_in(cx, |this, window, cx| this.execute_command(CloseWindow, window, cx)).unwrap();
    }).detach();
}

// Submit before the first directory read can finish. Each Tab must apply
// its own selection to the next listing, including non-ASCII folder names.
async fn directory_keys(view: &gpui::WeakEntity<FugueWorkspace>, cx: &mut gpui::AsyncWindowContext) {
    let root = FuguePreferences::config_path().with_file_name("Directory keys");
    for i in 0..24 {
        std::fs::create_dir_all(root.join(format!("Project {i}"))).unwrap();
    }
    let destination = root.join("Project 23").join("Alpha folder").join("工作 区");
    std::fs::create_dir_all(&destination).unwrap();
    let (hwnd, initial) = view.update_in(cx, |v, w, cx| {
        v.prefs.language = Language::English;
        let session = v.active_session_mut().unwrap();
        session.new_tab_at(Some(root.to_string_lossy().into_owned())).unwrap();
        let count = session.tabs.len();
        w.activate_window();
        v.focus_handle.focus(w);
        cx.notify();
        (own_handle(w), count)
    }).unwrap();
    macro_rules! wait_for {
        ($label:literal, $check:expr) => {{
            let start = std::time::Instant::now();
            while !view.update_in(cx, |v, _, _| ($check)(v)).unwrap() {
                assert!(start.elapsed() < Duration::from_secs(8), "Timed out at {}", $label);
                cx.background_executor().timer(Duration::from_millis(40)).await;
            }
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            cx.background_executor().timer(Duration::from_millis(330)).await;
            cx.background_executor().spawn(async move { capture(hwnd, $name) }).await;
        }};
    }
    let key = |cx: &mut gpui::AsyncWindowContext, k: &str| {
        cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(k).unwrap(), cx)).unwrap();
    };
    wait_for!("directory command", |v: &FugueWorkspace| v.can_open_directory());
    key(cx, "ctrl-shift-g");
    wait_for!("initial rows", |v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Choices(c) if v.choice_content(c).rows.len() == 25 && c.selected == 0));
    shot!("directory-keys-top");
    key(cx, "up");
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::Choices(c) = &v.overlay else { panic!("directory closed") };
        assert_eq!(c.selected, 24);
        assert_eq!(v.choice_content(c).rows[c.selected].title, "Project 23");
    }).unwrap();
    shot!("directory-keys-last");
    view.update_in(cx, |v, w, cx| {
        // Dismissal by a new edit must invalidate even a queued Return.
        v.insert_committed_text("Project");
        for k in ["up", "tab", "enter"] {
            v.choices_key(&gpui::Keystroke::parse(k).unwrap(), w, cx);
        }
        v.insert_committed_text(" missing");
        cx.notify();
    }).unwrap();
    wait_for!("no matches", |v: &FugueWorkspace| matches!(&v.overlay,
        ActiveOverlay::Choices(c) if v.choice_content(c).empty == "No matching folders"));
    shot!("directory-keys-empty");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.active_session().unwrap().tabs.len(), initial);
        v.execute_command(AppCommand::GoToDirectory, w, cx);
        v.insert_committed_text("Proj");
        for k in ["up", "tab", "down", "tab", "down", "enter"] {
            v.choices_key(&gpui::Keystroke::parse(k).unwrap(), w, cx);
        }
        cx.notify();
    }).unwrap();
    wait_for!("nested handoff", |v: &FugueWorkspace| matches!(v.overlay, ActiveOverlay::None)
        && v.active_session().unwrap().tabs.len() == initial + 1);
    view.update_in(cx, |v, w, cx| {
        let pane = v.focused_pane().unwrap();
        assert_eq!(std::path::Path::new(&*pane.cwd.lock().unwrap()), destination);
        v.open_value(ValuePage::Theme(true), w);
        v.insert_committed_text("a");
        assert!(v.value_content(ValuePage::Theme(true), "a", 0).rows.len() > 16);
        cx.notify();
    }).unwrap();
    shot!("directory-keys-theme");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(&v.overlay, ActiveOverlay::Value { selected: 0, text, .. } if text == "a"));
        assert!(v.menu_scroll.offset().y >= px(-5.), "hidden first theme");
    }).unwrap();
}

async fn relay_interactions(
    view: &gpui::WeakEntity<FugueWorkspace>,
    cx: &mut gpui::AsyncWindowContext,
    handle: isize,
) {
    macro_rules! keys {
        ($sequence:literal) => {{
            for key in $sequence.split_whitespace() {
                cx.update(|w, cx| w.dispatch_keystroke(gpui::Keystroke::parse(key).unwrap(), cx)).unwrap();
            }
            cx.background_executor().timer(Duration::from_millis(180)).await;
        }};
    }
    macro_rules! shot {
        ($name:literal) => {{
            cx.background_executor().spawn(async move { capture(handle, $name) }).await;
        }};
    }
    keys!("up");
    view.update_in(cx, |v, _, _| {
        let ActiveOverlay::Relay(page) = &v.overlay else { panic!("relay closed") };
        assert_eq!(page.selected + 1, v.relay_rows(page).len());
        assert!(v.menu_scroll.offset().y < px(-40.));
    }).unwrap();
    shot!("handoff-export");
    keys!("down");
    view.update_in(cx, |v, w, cx| {
        assert!(matches!(&v.overlay, ActiveOverlay::Relay(page) if page.selected == 0));
        v.replace_text_in_range(None, "trae review", w, cx);
    }).unwrap();
    keys!("shift-left shift-left shift-left shift-left shift-left shift-left");
    shot!("handoff-selection");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.selected_text_range(false, w, cx).unwrap().range, 5..11);
        v.replace_and_mark_text_in_range(None, "检查", Some(1..1), w, cx);
    }).unwrap();
    keys!("down enter");
    shot!("handoff-ime");
    view.update_in(cx, |v, w, cx| {
        assert!(matches!(&v.overlay, ActiveOverlay::Relay(p) if p.query == "trae review" && p.selected == 0));
        assert_eq!(v.marked_text_range(w, cx), Some(5..7));
        let origin = v.bounds_for_range(5..7, Default::default(), w, cx).unwrap().origin;
        assert!(origin.x > px(590.) && origin.x < px(800.) && origin.y > px(95.) && origin.y < px(130.));
        v.replace_text_in_range(None, "检查", w, cx);
        assert_eq!(v.text_query(), Some("trae 检查"));
    }).unwrap();
    keys!("ctrl-z");
    view.update_in(cx, |v, _, _| assert_eq!(v.text_query(), Some("trae review"))).unwrap();
    keys!("ctrl-shift-z");
    view.update_in(cx, |v, _, _| assert_eq!(v.text_query(), Some("trae 检查"))).unwrap();
    keys!("escape up");
    view.update_in(cx, |v, _, _| {
        assert_eq!(v.text_query(), Some(""));
        v.palette_transition.fixture_close_at = Some(Duration::from_millis(30));
    }).unwrap();
    keys!("escape");
    shot!("handoff-closing");
    view.update_in(cx, |v, _, cx| {
        assert!(matches!(v.overlay, ActiveOverlay::None));
        assert!((0.65..0.72).contains(&v.palette_transition.progress()));
        v.palette_transition.fixture_close_at = None;
        cx.notify();
    }).unwrap();
    keys!("");
    view.update_in(cx, |v, w, cx| {
        assert_eq!(v.palette_transition.progress(), 0.);
        v.execute_command(AppCommand::OpenCommandPalette, w, cx);
        v.replace_text_in_range(None, "Relay to Agent", w, cx);
        v.replace_and_mark_text_in_range(None, "接力", Some(2..2), w, cx);
    }).unwrap();
    keys!("down enter");
    view.update_in(cx, |v, w, cx| {
        assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette{selected:0,..}));
        assert_eq!(v.marked_text_range(w, cx), Some(14..16));
        v.replace_text_in_range(None, "", w, cx);
    }).unwrap();
    keys!("enter");
    view.update_in(cx, |v, _, _| assert!(matches!(v.overlay, ActiveOverlay::Relay(_)))).unwrap();
    keys!("backspace");
    view.update_in(cx, |v, _, _| {
        assert!(matches!(&v.overlay, ActiveOverlay::CommandPalette{query,selected:0} if query=="Relay to Agent"));
    }).unwrap();
    keys!("enter");
    view.update_in(cx, |v, w, cx| {
        v.replace_text_in_range(None, "trae", w, cx);
        let ActiveOverlay::Relay(page) = &v.overlay else { panic!("relay not restored") };
        let rows = v.relay_rows(page);
        assert_eq!(rows[0].title.as_ref(), "Relay to TRAE in Split Pane");
        assert_eq!(rows[1].title.as_ref(), "Relay to TRAE in New Tab");
    }).unwrap();
    keys!("");
    shot!("handoff-filter");
    eprintln!("Handoff wrap, export scroll, marked Return, replacement, undo, redo, fade and nested return passed");
}
