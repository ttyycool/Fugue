//! Keep the non-client frame in step with the window's own appearance.
//! GPUI initially chooses dark mode from Windows, which can differ from
//! Fugue's explicit color scheme. DWM owns the shadow and resize edges.
use gpui::{Window, WindowAppearance};
use std::cell::Cell;

// GPUI maps both wheels and touchpads to Lines. It also projects Shift
// + vertical wheel onto X and reads Ctrl from the keyboard instead of the
// message. Preserve the original source and axis during dispatch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum WheelGesture {
    Mouse,
    Scroll,
    Pinch,
}

#[derive(Clone, Copy)]
pub(crate) struct WheelInput {
    pub precise: bool,
    pub horizontal: bool,
    pub gesture: WheelGesture,
}

impl WheelInput {
    // Magnification isn't a scroll event in AppKit. Recover the source
    // axis before a native-style scroll view picks a component of the delta.
    pub(crate) fn scroll_delta(self, event: &gpui::ScrollWheelEvent) -> Option<gpui::ScrollDelta> {
        if self.gesture == WheelGesture::Pinch {
            return None;
        }
        Some(match event.delta {
            gpui::ScrollDelta::Lines(p) if event.modifiers.shift && !self.horizontal && p.y == 0. => {
                gpui::ScrollDelta::Lines(gpui::point(0., p.x))
            }
            delta => delta,
        })
    }
}

#[cfg(windows)]
impl WheelInput {
    fn native(horizontal: bool, w: usize, device: i32, control_down: bool) -> Self {
        use windows_sys::Win32::UI::{
            Input::{IMDT_TOUCHPAD, IMDT_UNAVAILABLE},
            WindowsAndMessaging::WHEEL_DELTA,
        };
        const MK_CONTROL: usize = 0x0008;
        let pad = device == IMDT_TOUCHPAD;
        let precise = pad || (w >> 16) as i16 % WHEEL_DELTA as i16 != 0;
        let unknown = device == IMDT_UNAVAILABLE;
        // Some compatibility drivers synthesize the Ctrl bit for a
        // pinch without pressing the key. Keep real Ctrl+mouse input
        // available to programs that request modified wheel reports.
        let pinch = !horizontal && w & MK_CONTROL != 0
            && (pad || (unknown && !control_down));
        let gesture = if pinch {
            WheelGesture::Pinch
        } else if pad || (unknown && precise) {
            WheelGesture::Scroll
        } else {
            WheelGesture::Mouse
        };
        Self { precise, horizontal, gesture }
    }
}

#[cfg(windows)]
thread_local! {
    static WHEEL_INPUT: Cell<Option<WheelInput>> = const { Cell::new(None) };
}

#[cfg(windows)]
fn wheel_dispatch<T>(input: WheelInput, send: impl FnOnce() -> T) -> T {
    let previous = WHEEL_INPUT.replace(Some(input));
    let result = send();
    WHEEL_INPUT.set(previous);
    result
}

pub(crate) fn wheel_input(event: &gpui::ScrollWheelEvent) -> WheelInput {
    #[cfg(windows)]
    if let Some(input) = WHEEL_INPUT.get() {
        return input;
    }
    let precise = match event.delta {
        gpui::ScrollDelta::Lines(p) => p.x.fract() != 0. || p.y.fract() != 0.,
        gpui::ScrollDelta::Pixels(_) => true,
    };
    WheelInput {
        precise,
        horizontal: false,
        gesture: if event.delta.precise() && event.modifiers.control {
            WheelGesture::Pinch
        } else if precise {
            WheelGesture::Scroll
        } else {
            WheelGesture::Mouse
        },
    }
}

#[cfg(all(windows, test))]
#[test]
fn shifted_vertical_wheel_keeps_its_axis_and_magnification_is_not_scrolling() {
    use windows_sys::Win32::UI::Input::{IMDT_MOUSE, IMDT_TOUCHPAD, IMDT_UNAVAILABLE};
    let mut event = gpui::ScrollWheelEvent {
        delta: gpui::ScrollDelta::Lines(gpui::point(-3., 0.)),
        ..Default::default()
    };
    event.modifiers.shift = true;
    let delta = |horizontal, device, bits: usize, ctrl| {
        WheelInput::native(horizontal, (120 << 16) | bits, device, ctrl)
            .scroll_delta(&event).map(|d| d.pixel_delta(gpui::px(20.)))
    };
    let y = Some(gpui::point(gpui::px(0.), gpui::px(-60.)));
    let x = Some(gpui::point(gpui::px(-60.), gpui::px(0.)));
    assert_eq!(delta(false, IMDT_MOUSE, 4, false), y);
    assert_eq!(delta(true, IMDT_MOUSE, 4, false), x);
    assert_eq!(delta(false, IMDT_MOUSE, 12, true), y);
    assert_eq!(delta(true, IMDT_TOUCHPAD, 12, true), x);
    assert_eq!(delta(false, IMDT_TOUCHPAD, 12, true), None);
    assert_eq!(delta(false, IMDT_UNAVAILABLE, 12, false), None);
}

#[cfg(all(windows, test))]
#[test]
fn wheel_precision_is_local_to_one_message_even_with_nested_dispatch() {
    use windows_sys::Win32::UI::Input::{IMDT_MOUSE, IMDT_TOUCHPAD, IMDT_UNAVAILABLE};
    let event = gpui::ScrollWheelEvent {
        delta: gpui::ScrollDelta::Lines(gpui::point(0., 1.)),
        ..Default::default()
    };
    let input = || wheel_input(&event);
    let notch = (120usize << 16) | 8;
    assert!(!input().precise);
    wheel_dispatch(WheelInput::native(false, 40 << 16, IMDT_UNAVAILABLE, false), || {
        assert!(input().precise);
        assert_eq!(input().gesture, WheelGesture::Scroll);
        wheel_dispatch(WheelInput::native(true, notch, IMDT_MOUSE, true), || {
            assert!(input().horizontal && !input().precise);
            assert_eq!(input().gesture, WheelGesture::Mouse);
        });
        assert!(!input().horizontal && input().precise);
    });
    assert!(!input().precise);
    for source in [IMDT_MOUSE, IMDT_UNAVAILABLE] {
        let mouse = WheelInput::native(false, notch, source, true);
        assert_eq!(mouse.gesture, WheelGesture::Mouse);
        assert!(!mouse.precise);
    }
    let pad = WheelInput::native(false, notch, IMDT_TOUCHPAD, false);
    assert!(pad.precise);
    assert_eq!(pad.gesture, WheelGesture::Pinch);
    assert_eq!(WheelInput::native(false, notch, IMDT_UNAVAILABLE, false).gesture, WheelGesture::Pinch);
    assert_eq!(WheelInput::native(true, notch, IMDT_TOUCHPAD, true).gesture, WheelGesture::Scroll);
    assert_eq!(WheelInput::native(false, 40 << 16, IMDT_MOUSE, false).gesture, WheelGesture::Mouse);
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
struct Style {
    system: WindowAppearance,
    dark: bool,
    square: bool,
    caption_blocked: bool,
    #[cfg(windows)]
    profile: Option<super::corners::Profile>,
}

#[derive(Default)]
pub(crate) struct WindowFrame;

// The HWND receives theme changes even when GPUI has no view to redraw.
// Keep its last requested style until WM_NCDESTROY, including while minimized.
#[cfg(windows)]
thread_local! {
    static FRAME_STYLES: std::cell::RefCell<std::collections::HashMap<isize, Style>> =
        Default::default();
}

#[cfg(windows)]
fn frame_style(hwnd: isize) -> Option<Style> {
    FRAME_STYLES.with_borrow(|styles| styles.get(&hwnd).copied())
}

#[cfg(windows)]
fn refreshes_frame(message: u32, setting: usize) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    matches!(message, WM_THEMECHANGED | WM_DWMCOMPOSITIONCHANGED)
        || (message == WM_SETTINGCHANGE && setting == SPI_SETHIGHCONTRAST as usize)
}

impl WindowFrame {
    pub(crate) fn sync(&self, window: &Window, dark: bool) {
        self.sync_controls(window, dark, super::WindowControls::CloseOnly);
    }

    pub(super) fn sync_controls(
        &self,
        window: &Window,
        dark: bool,
        controls: super::WindowControls,
    ) {
        let sheet = controls.blocked();
        // Reapply after a system appearance change, even when the user's
        // chosen scheme stays fixed. Never call DWM on each animation tick.
        let style = Style {
            system: window.appearance(),
            dark,
            square: window.is_fullscreen() || window.is_maximized(),
            caption_blocked: window.is_fullscreen() || sheet,
            #[cfg(windows)]
            profile: match controls {
                super::WindowControls::Standard | super::WindowControls::StandardSheetParent => {
                    Some(super::corners::Profile::Workspace)
                }
                super::WindowControls::Settings | super::WindowControls::SheetParent => {
                    Some(super::corners::Profile::Settings)
                }
                super::WindowControls::CloseOnly => None,
            },
        };
        #[cfg(windows)]
        {
            let Some(hwnd) = crate::app_icon::native::hwnd(window) else {
                return;
            };
            let previous = frame_style(hwnd);
            if previous == Some(style) {
                return;
            }
            if previous.map(|s| s.caption_blocked) != Some(style.caption_blocked) {
                // GPUI asks about drag regions before checking fullscreen.
                // Update the existing subclass even on maximized → fullscreen,
                // where both states have the same square DWM frame.
                unsafe {
                    if windows_sys::Win32::UI::Shell::SetWindowSubclass(
                        hwnd as _,
                        Some(caption_hit),
                        1,
                        usize::from(style.caption_blocked),
                    ) == 0
                    {
                        return;
                    }
                }
                if style.caption_blocked {
                    unsafe { super::cancel_caption_press(hwnd as _) };
                }
                clicks::cancel(hwnd as _);
            }
            FRAME_STYLES.with_borrow_mut(|styles| styles.insert(hwnd, style));
            style.apply(hwnd);
        }
    }
}

// The transparent title bar has two entry points. Windows handles a fresh
// non-client hit, and GPUI may also see a captured client press if the
// pointer just crossed into the caption. Both must honor the native style.
#[cfg(windows)]
pub(super) fn caption_blocked(hwnd: windows_sys::Win32::Foundation::HWND) -> bool {
    let mut blocked = 0;
    unsafe {
        windows_sys::Win32::UI::Shell::GetWindowSubclass(hwnd, Some(caption_hit), 1, &mut blocked);
    }
    blocked != 0
}

#[cfg(windows)]
pub(super) fn can_zoom(hwnd: windows_sys::Win32::Foundation::HWND) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    unsafe { GetWindowLongW(hwnd, GWL_STYLE) as u32 & WS_MAXIMIZEBOX != 0 }
}

// The system menu and taskbar can issue commands without a caption hit.
// Keep a minimized window reachable, even if it acquired a sheet while
// hidden. Closing goes through the owning view's window-close callback.
#[cfg(windows)]
fn blocked_caption_command(w: usize, minimized: bool) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    match (w & 0xfff0) as u32 {
        SC_MOVE | SC_SIZE | SC_MINIMIZE | SC_MAXIMIZE => true,
        SC_RESTORE => !minimized,
        _ => false,
    }
}

#[cfg(windows)]
fn is_resize_edge(hit: isize) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::*;
    matches!(
        hit as u32,
        HTLEFT | HTRIGHT | HTTOP | HTTOPLEFT | HTTOPRIGHT | HTBOTTOM | HTBOTTOMLEFT | HTBOTTOMRIGHT
    )
}

#[cfg(windows)]
fn resize_hit(
    hwnd: windows_sys::Win32::Foundation::HWND,
    pos: isize,
    client_y: i32,
) -> Option<isize> {
    use windows_sys::Win32::UI::{HiDpi::*, WindowsAndMessaging::*};
    unsafe {
        if IsZoomed(hwnd) != 0 || GetWindowLongW(hwnd, GWL_STYLE) as u32 & WS_THICKFRAME == 0 {
            return None;
        }
        // GPUI returns HTCAPTION before checking the native resize borders.
        // Restore the same borders as its normal client hit test, including
        // the extra top strip used by windows with a transparent title bar.
        let hit = DefWindowProcW(hwnd, WM_NCHITTEST, 0, pos);
        if is_resize_edge(hit) {
            return Some(hit);
        }
        let top = GetSystemMetricsForDpi(SM_CYFRAME, GetDpiForWindow(hwnd));
        (0..=top).contains(&client_y).then_some(HTTOP as isize)
    }
}

// Keep the same horizontal fraction of the title bar under the pointer
// after a maximize-to-windowed transition. All coordinates are physical.
#[cfg(any(windows, test))]
fn restored_grab(x: i32, old_width: i32, new_width: i32) -> i32 {
    let width = i64::from(old_width.max(1));
    let grab = i64::from(x).clamp(0, width);
    ((grab * i64::from(new_width.max(0)) + width / 2) / width) as i32
}

// Both points are expressed in physical pixels. A restored window keeps
// the grab's horizontal fraction, but the vertical offset (and both offsets
// of a windowed drag) tracks the same logical distance from the frame.
#[cfg(any(windows, test))]
#[derive(Clone, Copy)]
struct CaptionGrab {
    origin: (i32, i32),
    dpi: u32,
    maximized_width: Option<i32>,
}

#[cfg(any(windows, test))]
impl CaptionGrab {
    fn at(self, dpi: u32, client_width: i32) -> (i32, i32) {
        let scale = |v| {
            if self.dpi == 0 || dpi == 0 || dpi == self.dpi {
                v
            } else {
                (f64::from(v) * f64::from(dpi) / f64::from(self.dpi)).round() as i32
            }
        };
        let x = match self.maximized_width {
            Some(w) => restored_grab(self.origin.0, w, client_width),
            None => scale(self.origin.0),
        };
        (x, scale(self.origin.1))
    }
}

// PaneDrag.swift uses a four-point radial threshold, including diagonals.
#[cfg(any(windows, test))]
pub(super) fn drag_started(dx: i32, dy: i32, dpi: u32) -> bool {
    // If Windows cannot report a scale during a display transition,
    // keep the standard four-pixel threshold instead of treating jitter
    // as a drag and restoring a maximized window on a plain click.
    let dpi = if dpi == 0 { 96 } else { dpi };
    (dx as f64).hypot(dy as f64) * 96. >= 4. * dpi as f64
}

#[cfg(windows)]
fn primary_key(swapped: bool) -> i32 {
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{VK_LBUTTON, VK_RBUTTON};
    i32::from(if swapped { VK_RBUTTON } else { VK_LBUTTON })
}

#[cfg(windows)]
pub(super) fn primary_held() -> bool {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::GetAsyncKeyState, WindowsAndMessaging::*,
    };
    // WM_LBUTTONDOWN is logical, but GetAsyncKeyState reports physical buttons.
    unsafe { GetAsyncKeyState(primary_key(GetSystemMetrics(SM_SWAPBUTTON) != 0)) < 0 }
}

#[cfg(windows)]
pub(super) unsafe fn move_caption(
    hwnd: windows_sys::Win32::Foundation::HWND,
    origin: (i32, i32),
    end: (i32, i32),
    restore: bool,
) -> Option<windows_sys::Win32::Foundation::POINT> {
    use windows_sys::Win32::{
        Foundation::{POINT, RECT},
        Graphics::Gdi::ClientToScreen,
        UI::{HiDpi::*, WindowsAndMessaging::*},
    };
    let dpi = GetDpiForWindow(hwnd);
    let mut pointer = POINT { x: end.0, y: end.1 };
    if ClientToScreen(hwnd, &mut pointer) == 0 {
        return None;
    }
    let mut rect: RECT = std::mem::zeroed();
    let maximized_width = if restore {
        // Both held and queued-release drags begin with the same
        // proportional grab. Only a held drag enters the OS move loop.
        if GetClientRect(hwnd, &mut rect) == 0 {
            return None;
        }
        let width = rect.right;
        ShowWindow(hwnd, SW_RESTORE);
        if IsZoomed(hwnd) != 0 {
            return None;
        }
        Some(width)
    } else {
        None
    };
    let grab = CaptionGrab {
        origin,
        dpi,
        maximized_width,
    };
    // SetWindowPos can synchronously deliver WM_DPICHANGED and GPUI can
    // accept a different window rectangle. Measure again only in that case.
    // Limit this to one correction near a boundary between two monitors.
    for _ in 0..2 {
        let current_dpi = GetDpiForWindow(hwnd);
        if restore && GetClientRect(hwnd, &mut rect) == 0 {
            return None;
        }
        let (x, y) = grab.at(current_dpi, rect.right);
        let mut point = POINT { x, y };
        if ClientToScreen(hwnd, &mut point) == 0 || GetWindowRect(hwnd, &mut rect) == 0 {
            return None;
        }
        if point.x == pointer.x && point.y == pointer.y {
            break;
        }
        if SetWindowPos(
            hwnd,
            std::ptr::null_mut(),
            rect.left + (pointer.x - point.x),
            rect.top + (pointer.y - point.y),
            0,
            0,
            SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
        ) == 0
        {
            return None;
        }
        if GetDpiForWindow(hwnd) == current_dpi {
            break;
        }
    }
    Some(pointer)
}

// DefWindowProc handles caption presses in a modal loop. Forward only
// completed clicks, never a press, so dragging a background pane's header
// keeps the terminal focus where it was. Do not enter GPUI in the loop.
#[cfg(windows)]
pub(crate) mod clicks {
    use std::{
        cell::{Cell, RefCell},
        collections::HashMap,
    };
    use tokio::sync::mpsc;
    use windows_sys::Win32::{
        Foundation::HWND,
        UI::{Input::KeyboardAndMouse::GetDoubleClickTime, WindowsAndMessaging::*},
    };

    type Point = (i32, i32);

    // Native caption tracking can pump unrelated window events between
    // down and up. Snapshot the tiled header under the original press,
    // without borrowing a GPUI view in the native window procedure.
    #[derive(Clone, Copy, PartialEq, Debug)]
    pub(crate) struct Header {
        pub tab: uuid::Uuid,
        pub pane: uuid::Uuid,
        pub bounds: gpui::Bounds<gpui::Pixels>,
        pub move_handle: bool,
        pub scale: f32,
        revision: u64,
    }

    #[derive(Clone, Default)]
    pub(crate) struct Headers {
        bounds: std::rc::Rc<RefCell<Vec<Header>>>,
        client_press: std::rc::Rc<Cell<bool>>,
        revision: std::rc::Rc<Cell<u64>>,
    }

    impl Headers {
        pub(crate) fn route_press(&self, through_client: bool) {
            if !self.client_press.replace(through_client) && through_client {
                // A newly presented control must not inherit an old drag.
                self.invalidate();
            }
        }

        pub(crate) fn clear(&self) {
            self.bounds.borrow_mut().clear();
        }

        pub(crate) fn invalidate(&self) {
            self.revision.set(self.revision.get().wrapping_add(1));
        }

        pub(crate) fn current(&self, header: Header) -> bool {
            header.revision == self.revision.get()
        }

        pub(crate) fn measure(&self, tab: uuid::Uuid, pane: uuid::Uuid, move_handle: bool) -> impl gpui::IntoElement {
            use gpui::Styled;
            let headers = self.clone();
            gpui::canvas(
                move |bounds, w, _| {
                    headers.bounds.borrow_mut().push(Header {
                        tab, pane, bounds, move_handle, scale: w.scale_factor(),
                        revision: headers.revision.get(),
                    });
                },
                |_, _, _, _| {},
            ).absolute().inset_0()
        }

        fn at(&self, point: Point) -> Option<Header> {
            self.bounds.try_borrow().ok()?.iter().rev().copied().find(|h| {
                let x = gpui::px(point.0 as f32 / h.scale);
                let y = gpui::px(point.1 as f32 / h.scale);
                self.current(*h) && x >= h.bounds.left() && x < h.bounds.right()
                    && y >= h.bounds.top() && y < h.bounds.bottom()
            })
        }
    }

    struct Listener {
        headers: Headers,
        send: mpsc::UnboundedSender<Header>,
    }

    // GPUI's click counter doesn't see native caption presses, and counts
    // drags as clicks. Keep one sequence across the two routes, including
    // utility windows which don't subscribe to pane focus events.
    #[derive(Clone, Copy)]
    struct Press {
        hwnd: isize,
        point: Point,
        header: Option<Header>,
        time: u32,
        complete: bool,
        second: bool,
        moved: bool,
    }

    impl Press {
        fn follows(self, first: Self, interval: u32, tolerance: Point) -> bool {
            first.complete
                && first.hwnd == self.hwnd
                && first.header == self.header
                && self.time.wrapping_sub(first.time) <= interval
                && (self.point.0 - first.point.0).abs() * 2 <= tolerance.0
                && (self.point.1 - first.point.1).abs() * 2 <= tolerance.1
        }
    }

    thread_local! {
        static LISTENERS: RefCell<HashMap<isize, Listener>> = RefCell::default();
        static PRESS: Cell<Option<Press>> = const { Cell::new(None) };
    }

    pub(crate) fn subscribe(hwnd: isize, headers: Headers) -> mpsc::UnboundedReceiver<Header> {
        let (send, rx) = mpsc::unbounded_channel();
        LISTENERS.with_borrow_mut(|map| map.insert(hwnd, Listener { headers, send }));
        rx
    }
    pub(super) fn remove(hwnd: HWND) {
        cancel(hwnd);
        LISTENERS.with_borrow_mut(|map| map.remove(&(hwnd as isize)));
    }
    pub(in crate::chrome) fn cancel(hwnd: HWND) {
        if PRESS.get().is_some_and(|p| p.hwnd == hwnd as isize) {
            PRESS.set(None);
        }
    }
    pub(super) fn forget_completed() {
        if PRESS.get().is_some_and(|p| p.complete) {
            PRESS.set(None);
        }
    }
    // Outside presses must reach GPUI before Windows takes over a drag.
    // Only the initiating HWND participates, never a utility or mirror.
    pub(super) fn through_client(hwnd: HWND) -> bool {
        LISTENERS.with_borrow(|map| {
            map.get(&(hwnd as isize)).is_some_and(|l| l.headers.client_press.get())
        })
    }

    pub(in crate::chrome) fn move_handle(hwnd: HWND, point: Point) -> bool {
        LISTENERS.with_borrow(|map| {
            map.get(&(hwnd as isize)).and_then(|l| l.headers.at(point)).is_some_and(|h| h.move_handle)
        })
    }

    pub(in crate::chrome) fn waiting_for_zoom(hwnd: HWND) -> bool {
        PRESS.get().is_some_and(|p| p.hwnd == hwnd as isize && p.second)
    }

    // A tab can be replaced or its split rearranged during capture. Validate
    // the original grab, not the header currently underneath the moving mouse.
    pub(in crate::chrome) fn begin_drag(hwnd: HWND) -> bool {
        let Some(mut p) = PRESS.get().filter(|p| p.hwnd == hwnd as isize && !p.complete && !p.second)
        else { return false };
        let same = LISTENERS.with_borrow(|map| {
            map.get(&p.hwnd).and_then(|l| l.headers.at(p.point)) == p.header
        });
        if same {
            // A queued move may outlive the physical button. Remember that it
            // crossed the threshold even if the final up is back at the origin.
            p.moved = true;
            PRESS.set(Some(p));
        }
        same
    }

    pub(in crate::chrome) fn double_click(hwnd: HWND, point: Point) -> bool {
        let mut next = Press {
            hwnd: hwnd as isize,
            point,
            header: LISTENERS.with_borrow(|map| {
                map.get(&(hwnd as isize))?.headers.at(point)
            }),
            time: unsafe { GetMessageTime() as u32 },
            complete: false,
            second: false,
            moved: false,
        };
        if PRESS.take().is_some_and(|last| unsafe {
            next.follows(
                last,
                GetDoubleClickTime(),
                (
                    GetSystemMetrics(SM_CXDOUBLECLK),
                    GetSystemMetrics(SM_CYDOUBLECLK),
                ),
            )
        }) {
            // PaneMoveHandle waits for mouse-up. The top toolbar and
            // utility captions still zoom on the second down.
            if next.header.is_some_and(|h| h.move_handle) {
                next.second = true;
                PRESS.set(Some(next));
            }
            return true;
        }
        PRESS.set(Some(next));
        false
    }
    pub(in crate::chrome) fn finish(hwnd: HWND) -> bool {
        if let Some(mut p) = PRESS
            .get()
            .filter(|p| p.hwnd == hwnd as isize && !p.complete)
        {
            let unchanged = LISTENERS.with_borrow(|map| {
                let listener = map.get(&p.hwnd);
                if p.moved || listener.and_then(|l| l.headers.at(p.point)) != p.header {
                    return false;
                }
                if let (Some(listener), Some(header)) = (listener, p.header) {
                    let _ = listener.send.send(header);
                }
                true
            });
            p.complete = true;
            PRESS.set((unchanged && !p.second).then_some(p));
            return unchanged && p.second;
        }
        false
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn outside_press_routing_follows_only_the_presenting_workspace() {
            let headers = Headers::default();
            let _listener = subscribe(81, headers.clone());
            let _mirror = subscribe(82, Headers::default());
            assert!(!through_client(81 as HWND));
            headers.route_press(true);
            assert!(through_client(81 as HWND));
            assert!(!through_client(82 as HWND));
            headers.route_press(false);
            assert!(!through_client(81 as HWND));
            headers.route_press(true);
            remove(81 as HWND);
            remove(82 as HWND);
            assert!(!through_client(81 as HWND));
        }

        #[test]
        fn double_click_needs_a_completed_press_in_the_system_rectangle() {
            let first = Press {
                hwnd: 1,
                point: (40, 48),
                header: None,
                time: u32::MAX - 99,
                complete: true,
                second: false,
                moved: false,
            };
            let next = Press {
                time: 400,
                point: (42, 45),
                complete: false,
                ..first
            };
            assert!(next.follows(first, 500, (4, 6)));
            for other in [
                Press {
                    complete: false,
                    ..first
                },
                Press { hwnd: 2, ..first },
                Press {
                    time: first.time - 1,
                    ..first
                },
                Press {
                    point: (39, 48),
                    ..first
                },
                Press {
                    point: (40, 49),
                    ..first
                },
            ] {
                assert!(!next.follows(other, 500, (4, 6)));
            }
        }

        fn fixture_header() -> Header {
            use gpui::{point, px, size, Bounds};
            Header {
                tab: uuid::Uuid::new_v4(),
                pane: uuid::Uuid::new_v4(),
                bounds: Bounds::new(point(px(20.), px(6.)), size(px(160.), px(35.))),
                move_handle: true,
                scale: 2.,
                revision: 0,
            }
        }

        #[test]
        fn caption_click_never_transfers_to_a_replacement_or_moved_header() {
            let hwnd = 2usize as HWND;
            let headers = Headers::default();
            let mut clicks = subscribe(2, headers.clone());
            let original = fixture_header();
            let mut moved = original;
            moved.bounds.origin.x += gpui::px(1.);
            for replacement in [
                Header { tab: uuid::Uuid::new_v4(), ..original },
                Header { pane: uuid::Uuid::new_v4(), ..original },
                moved,
                Header { scale: 1.5, ..original },
                Header { move_handle: false, ..original },
            ] {
                headers.bounds.borrow_mut().push(original);
                assert_eq!(headers.at((40, 12)), Some(original));
                assert_eq!(headers.at((360, 12)), None);
                assert_eq!(headers.at((40, 82)), None);
                assert!(!double_click(hwnd, (80, 18)));
                headers.clear();
                headers.bounds.borrow_mut().push(replacement);
                assert!(!begin_drag(hwnd));
                finish(hwnd);
                assert!(clicks.try_recv().is_err());
                assert!(PRESS.get().is_none());
                assert!(!double_click(hwnd, (80, 18)));
                cancel(hwnd);
                headers.clear();
            }
            // A press in the tab strip must not become a pane click either.
            assert!(!double_click(hwnd, (80, 18)));
            headers.bounds.borrow_mut().push(original);
            finish(hwnd);
            assert!(clicks.try_recv().is_err());
            remove(hwnd);
        }

        #[test]
        fn header_drag_tracks_the_layout_even_when_the_grab_point_does_not_move() {
            let hwnd = 4usize as HWND;
            let headers = Headers::default();
            let mut clicks = subscribe(4, headers.clone());
            let original = fixture_header();
            headers.bounds.borrow_mut().push(original);
            let point = (80, 18);
            assert!(!double_click(hwnd, point));
            assert!(begin_drag(hwnd));
            assert!(begin_drag(hwnd));
            // A queued up ends at the original pixel after crossing the threshold.
            assert!(!finish(hwnd));
            assert!(clicks.try_recv().is_err());
            assert!(!double_click(hwnd, point));
            headers.invalidate();
            assert!(!headers.current(original));
            headers.clear();
            headers.bounds.borrow_mut().push(Header { revision: 1, ..original });
            assert!(!begin_drag(hwnd));
            assert!(!finish(hwnd));
            assert!(clicks.try_recv().is_err());
            assert!(!double_click(hwnd, point));
            headers.route_press(true);
            assert!(!begin_drag(hwnd));
            remove(hwnd);
        }

        #[test]
        fn pane_header_zoom_requires_an_unchanged_second_release() {
            let hwnd = 3usize as HWND;
            let headers = Headers::default();
            headers.bounds.borrow_mut().push(fixture_header());
            let _listener = subscribe(3, headers.clone());
            let point = (80, 18);
            let pair = || {
                assert!(!double_click(hwnd, point));
                assert!(!finish(hwnd));
                assert!(double_click(hwnd, point));
                assert!(waiting_for_zoom(hwnd));
            };
            pair();
            assert!(!begin_drag(hwnd));
            cancel(hwnd);
            assert!(!finish(hwnd));
            pair();
            assert!(finish(hwnd));
            assert!(!finish(hwnd));
            pair();
            headers.clear();
            assert!(!finish(hwnd));
            remove(hwnd);
        }

        #[test]
        fn cancelled_caption_never_focuses_a_pane_or_arms_zoom() {
            let hwnd = 1usize as HWND;
            let headers = Headers::default();
            let header = fixture_header();
            headers.bounds.borrow_mut().push(header);
            let mut clicks = subscribe(1, headers);
            let point = (80, 18);
            assert!(!double_click(hwnd, point));
            cancel(hwnd);
            finish(hwnd);
            assert!(clicks.try_recv().is_err());
            assert!(!double_click(hwnd, point));
            finish(hwnd);
            finish(hwnd);
            assert_eq!(clicks.try_recv().unwrap(), header);
            assert!(clicks.try_recv().is_err());
            forget_completed();
            assert!(!double_click(hwnd, point));
            remove(hwnd);
            assert!(PRESS.get().is_none());
        }
    }
}

// GPUI tracks the client and non-client areas separately. Either leave
// message may arrive late, even after a fresh caption move at the same
// pixel. Let GPUI end its tracking, but keep that hit if the pointer
// is still at the exact point in the same unobscured window.
#[cfg(windows)]
unsafe fn still_on_caption(
    hwnd: windows_sys::Win32::Foundation::HWND,
    last: Option<(isize, i32, i32)>,
) -> bool {
    use windows_sys::Win32::{
        Foundation::POINT,
        Graphics::Gdi::ScreenToClient,
        UI::WindowsAndMessaging::{GetCursorPos, WindowFromPoint},
    };
    let Some((owner, x, y)) = last else {
        return false;
    };
    let mut p = POINT { x: 0, y: 0 };
    owner == hwnd as isize
        && GetCursorPos(&mut p) != 0
        && WindowFromPoint(p) == hwnd
        && ScreenToClient(hwnd, &mut p) != 0
        && (p.x, p.y) == (x, y)
}

// GPUI 0.2.2 takes the frame callback out on every SIZE_MINIMIZED.
// A second notification before restoration would overwrite it with None.
#[cfg(any(windows, test))]
#[derive(Default)]
struct Minimized(std::collections::HashSet<isize>);

#[cfg(any(windows, test))]
impl Minimized {
    fn should_forward(&mut self, hwnd: isize, minimized: bool) -> bool {
        if minimized {
            self.0.insert(hwnd)
        } else {
            self.0.remove(&hwnd);
            true
        }
    }
}

// GPUI 0.2's WM_NCHITTEST callback can only inspect the hitboxes of
// the last pointer event. Never return a stale HTCAPTION over a tab or
// window button. A fresh client down gets a position-based GPUI hit test,
// including the draggable() fallback. Preserve resize borders and all
// non-caption results. Coordinates are signed physical client pixels.
#[cfg(windows)]
unsafe extern "system" fn caption_hit(
    hwnd: windows_sys::Win32::Foundation::HWND,
    msg: u32,
    w: usize,
    l: isize,
    id: usize,
    blocked: usize,
) -> isize {
    use windows_sys::Win32::{
        Foundation::POINT,
        Graphics::Gdi::ScreenToClient,
        UI::{Controls::WM_MOUSELEAVE, Shell::*, WindowsAndMessaging::*},
    };
    thread_local! {
        static LAST: Cell<Option<(isize, i32, i32)>> = const { Cell::new(None) };
        static ON_CAPTION: Cell<bool> = const { Cell::new(false) };
        static MINIMIZED: std::cell::RefCell<Minimized> = Default::default();
    }
    let client = |screen: bool| {
        let mut p = POINT {
            x: l as i16 as i32,
            y: (l >> 16) as i16 as i32,
        };
        (!screen || ScreenToClient(hwnd, &mut p) != 0).then_some((hwnd as isize, p.x, p.y))
    };
    let remember = |screen| {
        ON_CAPTION.set(msg == WM_NCMOUSEMOVE && w == HTCAPTION as usize);
        LAST.set(client(screen));
    };
    // The contour already has eight resize grips inside the client. Keep
    // the proposed rectangle intact instead of reserving a second strip.
    // Let GPUI handle maximized work areas and fullscreen as usual.
    if msg == WM_NCCALCSIZE && super::corners::edge_to_edge(hwnd) {
        return 0;
    }
    if msg == WM_TIMER && w == super::corners::SHADOW_TIMER {
        super::corners::sync_shadow(hwnd);
        return 0;
    }
    if msg == WM_SYSCOMMAND && blocked != 0 && blocked_caption_command(w, IsIconic(hwnd) != 0) {
        return 0;
    }
    // Commit this before changing the corner region. SetWindowRgn can
    // synchronously deliver another WM_SIZE on the same thread.
    if msg == WM_SIZE && !MINIMIZED.with_borrow_mut(|set| {
        set.should_forward(hwnd as isize, w == SIZE_MINIMIZED as usize)
    }) {
        return 0;
    }
    if msg == WM_SIZE {
        super::corners::resize(hwnd);
    } else if msg == WM_WINDOWPOSCHANGED && l != 0 {
        // A change of z-order (including pinning a window) can invalidate
        // DWM's non-client edge even when the client size is unchanged.
        let flags = (*(l as *const WINDOWPOS)).flags;
        // Entering or leaving fullscreen changes WS_THICKFRAME. A client
        // of the same size may never get another WM_SIZE.
        if flags & SWP_FRAMECHANGED != 0 {
            super::corners::resize(hwnd);
        }
        if flags & SWP_NOZORDER == 0 || flags & SWP_SHOWWINDOW != 0 {
            super::corners::request_shadow(hwnd);
        }
    }
    if matches!(msg, WM_CANCELMODE | WM_KILLFOCUS | WM_NCDESTROY | WM_ENTERSIZEMOVE
        | WM_MOVE | WM_SIZE | WM_DPICHANGED | WM_SHOWWINDOW)
    {
        super::light_capture::cancel_green(hwnd);
    }
    // GPUI releases capture before dispatching each button-up. Separate
    // the primary release from an interruption by another window.
    match msg {
        WM_LBUTTONUP => super::light_capture::released(hwnd),
        WM_CANCELMODE | WM_KILLFOCUS | WM_NCDESTROY | WM_LBUTTONDOWN => {
            super::light_capture::cancel(hwnd);
        }
        WM_CAPTURECHANGED => super::light_capture::cancel(hwnd),
        // A late release can still land on the same client pixel after an
        // external move, resize or display change. A tab drag, on the other
        // hand, may deliberately span multiple displays.
        WM_MOVE | WM_SIZE | WM_DPICHANGED | WM_SHOWWINDOW => {
            super::light_capture::cancel_light(hwnd);
        }
        // GPUI calls SetCapture on every down and ReleaseCapture on every
        // up. Keep both halves of a secondary chord out of that path while
        // a light, tab or pane owns the press. Never recapture after a transfer.
        WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONUP
        | WM_XBUTTONUP
            if super::light_capture::owns_chord(hwnd, w) =>
        {
            return isize::from(matches!(msg, WM_XBUTTONDOWN | WM_XBUTTONUP));
        }
        _ => {}
    }
    match msg {
        WM_CANCELMODE | WM_KILLFOCUS | WM_NCDESTROY => {
            super::light_capture::cancel_rollover(hwnd);
            super::terminal_capture::cancel(hwnd);
        }
        WM_CAPTURECHANGED => {
            if super::terminal_capture::changed(hwnd, l) {
                super::light_capture::cancel_rollover(hwnd);
            }
        }
        WM_LBUTTONUP | WM_RBUTTONUP | WM_MBUTTONUP | WM_XBUTTONUP => {
            remember(false);
            return super::terminal_capture::release(hwnd, msg, w, || DefSubclassProc(hwnd, msg, w, l));
        }
        _ => {}
    }
    match msg {
        WM_LBUTTONDOWN => {
            remember(false);
            let result = DefSubclassProc(hwnd, msg, w, l);
            // A fresh caption starts a pending press in caption_mouse_down.
            // An intervening client control must break the previous pair.
            clicks::forget_completed();
            return result;
        }
        WM_MOUSEMOVE => remember(false),
        WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN => {
            clicks::forget_completed();
            remember(false);
        }
        WM_NCRBUTTONDOWN | WM_NCMBUTTONDOWN | WM_NCXBUTTONDOWN | WM_NCLBUTTONDOWN
            if w != HTCAPTION as usize || msg != WM_NCLBUTTONDOWN =>
        {
            clicks::forget_completed()
        }
        WM_NCMOUSEMOVE => remember(true),
        WM_MOUSEWHEEL | WM_MOUSEHWHEEL => {
            remember(true);
            use windows_sys::Win32::UI::Input::{
                GetCurrentInputMessageSource, INPUT_MESSAGE_SOURCE, IMDT_UNAVAILABLE,
                KeyboardAndMouse::{GetKeyState, VK_CONTROL},
            };
            let mut source = INPUT_MESSAGE_SOURCE { deviceType: IMDT_UNAVAILABLE, originId: 0 };
            let device = if GetCurrentInputMessageSource(&mut source) != 0 {
                source.deviceType
            } else {
                IMDT_UNAVAILABLE
            };
            let input = WheelInput::native(
                msg == WM_MOUSEHWHEEL, w, device, GetKeyState(VK_CONTROL.into()) < 0,
            );
            return wheel_dispatch(input, || DefSubclassProc(hwnd, msg, w, l));
        }
        WM_ENTERSIZEMOVE | WM_CANCELMODE | WM_KILLFOCUS | WM_DPICHANGED | WM_SIZE | WM_MOVE
        | WM_SHOWWINDOW | WM_MOUSELEAVE | WM_NCMOUSELEAVE | WM_NCDESTROY => {
            match msg {
                WM_NCDESTROY => {
                    MINIMIZED.with_borrow_mut(|set| set.0.remove(&(hwnd as isize)));
                    FRAME_STYLES.with_borrow_mut(|styles| styles.remove(&(hwnd as isize)));
                    super::corners::forget(hwnd);
                    clicks::remove(hwnd);
                    RemoveWindowSubclass(hwnd, Some(caption_hit), id);
                }
                WM_MOUSELEAVE | WM_NCMOUSELEAVE => {
                    if blocked == 0 && ON_CAPTION.get() && still_on_caption(hwnd, LAST.get()) {
                        return DefSubclassProc(hwnd, msg, w, l);
                    }
                }
                _ => clicks::cancel(hwnd),
            }
            // A layout change or returning to the same pixel after leaving
            // the window must get a fresh hit test, even on a stationary click.
            if LAST.get().is_some_and(|p| p.0 == hwnd as isize) {
                LAST.set(None);
            }
        }
        // Do not forward a native caption down through GPUI's ordinary controls.
        // Pane headers own a four-point click/drag threshold. Other caption
        // surfaces can enter Windows' native move loop immediately.
        WM_NCLBUTTONDOWN | WM_NCLBUTTONDBLCLK if w == HTCAPTION as usize => {
            if blocked != 0 {
                return 0;
            }
            let Some((_, x, y)) = client(true) else {
                clicks::cancel(hwnd);
                return 0;
            };
            let double = clicks::double_click(hwnd, (x, y));
            // The OS counts HWND clicks even when the first press was
            // cancelled or its target has since changed underneath it.
            if msg == WM_NCLBUTTONDBLCLK && !double {
                clicks::cancel(hwnd);
                return 0;
            }
            if clicks::move_handle(hwnd, (x, y)) {
                super::capture_header_press(hwnd, (x, y));
                return 0;
            }
            if double {
                clicks::cancel(hwnd);
                return if can_zoom(hwnd) {
                    DefWindowProcW(hwnd, WM_NCLBUTTONDBLCLK, w, l)
                } else {
                    0
                };
            }
            let result = DefWindowProcW(hwnd, msg, w, l);
            // Windows consumes the up during caption tracking. A move
            // (even one ending at the starting point) canceled the click.
            clicks::finish(hwnd);
            return result;
        }
        WM_NCHITTEST => {
            let hit = DefSubclassProc(hwnd, msg, w, l);
            if blocked != 0 && (hit == HTCAPTION as isize || is_resize_edge(hit)) {
                return HTCLIENT as isize;
            }
            if blocked == 0 && (hit == HTCLIENT as isize || hit == HTCAPTION as isize || is_resize_edge(hit)) {
                if let Some((_, x, y)) = client(true) {
                    if let Some(edge) = super::corners::resize_edge(hwnd, x, y) {
                        return edge;
                    }
                }
            }
            // GPUI synthesizes HTTOP for the first few client pixels even
            // on fixed utilities. Let the current client hit choose the
            // draggable background or foreground control instead.
            if is_resize_edge(hit) && GetWindowLongW(hwnd, GWL_STYLE) as u32 & WS_THICKFRAME == 0 {
                return HTCLIENT as isize;
            }
            if hit == HTCAPTION as isize {
                let point = client(true);
                if let Some((_, _, y)) = point {
                    if let Some(edge) = resize_hit(hwnd, l, y) {
                        return edge;
                    }
                }
                // Match draggable() for modified tab-strip presses even when
                // the system has already classified the spot as a caption.
                use windows_sys::Win32::UI::Input::KeyboardAndMouse::*;
                let modified = [VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN, VK_RWIN]
                    .into_iter()
                    .any(|key| GetKeyState(key.into()) < 0);
                // A stationary pointer can already have a valid caption
                // hit when a palette or rename field appears. Dispatch the
                // down through GPUI so it can commit/dismiss first, then
                // caption_mouse_down owns the same move/double-click.
                if modified || point.is_none() || point != LAST.get() || clicks::through_client(hwnd) {
                    return HTCLIENT as isize;
                }
            }
            return hit;
        }
        _ => {}
    }
    let result = DefSubclassProc(hwnd, msg, w, l);
    if refreshes_frame(msg, w) {
        // GPUI may synchronously update the appearance or close the window.
        // Re-read the current request after dispatch without holding a map
        // borrow across SetWindowRgn. A theme reset can also drop the shadow
        // while the physical dimensions of the mask stay unchanged.
        if let Some(style) = frame_style(hwnd as isize) {
            style.apply(hwnd as isize);
            super::corners::request_shadow(hwnd);
        }
    }
    if msg == WM_DPICHANGED {
        // GPUI accepts the suggested rectangle during dispatch. WM_SIZE
        // normally updated the mask already. If it didn't, use the final
        // client offset here, never the old rectangle at the new scale.
        super::corners::resize(hwnd);
    }
    result
}

#[cfg(windows)]
impl Style {
    fn attributes(self, high_contrast: bool) -> [(i32, u32); 3] {
        use windows_sys::Win32::Graphics::Dwm::*;
        let corners = if self.square {
            DWMWCP_DONOTROUND
        } else {
            DWMWCP_ROUND
        };
        [
            (DWMWA_USE_IMMERSIVE_DARK_MODE, u32::from(self.dark)),
            (DWMWA_WINDOW_CORNER_PREFERENCE, corners as u32),
            (
                DWMWA_BORDER_COLOR,
                if high_contrast {
                    DWMWA_COLOR_DEFAULT
                } else {
                    DWMWA_COLOR_NONE
                },
            ),
        ]
    }

    fn retained_profile(self, high_contrast: bool) -> Option<super::corners::Profile> {
        // Keep the requested curve even while the visible frame is square.
        // WM_SIZE can restore a maximized window and start the native move
        // loop before the next GPUI frame. corners::update checks the live
        // HWND style to decide whether the region is currently visible.
        self.profile.filter(|_| !high_contrast)
    }

    fn apply(self, hwnd: isize) {
        use windows_sys::Win32::Graphics::Dwm::DwmSetWindowAttribute;
        use windows_sys::Win32::UI::{
            Accessibility::{HCF_HIGHCONTRASTON, HIGHCONTRASTW},
            WindowsAndMessaging::{SystemParametersInfoW, SPI_GETHIGHCONTRAST},
        };
        // Keep the system outline for contrast themes.
        let mut info: HIGHCONTRASTW = unsafe { std::mem::zeroed() };
        info.cbSize = std::mem::size_of::<HIGHCONTRASTW>() as u32;
        let high_contrast = unsafe {
            SystemParametersInfoW(
                SPI_GETHIGHCONTRAST,
                info.cbSize,
                std::ptr::from_mut(&mut info).cast(),
                0,
            ) == 0
                || info.dwFlags & HCF_HIGHCONTRASTON != 0
        };
        for (key, value) in self.attributes(high_contrast) {
            // Older builds ignore unsupported attributes. Leave the native
            // hit-test region intact, including for snapped windows.
            unsafe {
                DwmSetWindowAttribute(
                    hwnd as _,
                    key as u32,
                    std::ptr::from_ref(&value).cast(),
                    std::mem::size_of::<u32>() as u32,
                );
            }
        }
        super::corners::update(hwnd as _, self.retained_profile(high_contrast));
    }
}

// The settings title bar has a one-point highlight, with the stronger
// half facing the outside. Resolve both halves into one pixel at 1x.
fn highlight(dark: bool, start: f32, end: f32) -> f32 {
    let (outer, inner) = if dark { (0.2, 0.1) } else { (0.5, 0.25) };
    let overlap = |lo: f32, hi: f32| (end.min(hi) - start.max(lo)).max(0.);
    (outer * overlap(0., 0.5) + inner * overlap(0.5, 1.)) / (end - start)
}

pub(crate) fn settings_highlight(dark: bool) -> impl gpui::IntoElement {
    use gpui::{canvas, fill, hsla, px, Styled};
    canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            if window.is_maximized() || window.is_fullscreen() {
                return;
            }
            let scale = window.scale_factor();
            let mut strip = bounds;
            strip.size.height = px(1. / scale);
            for row in 0..scale.ceil() as u32 {
                let top = row as f32 / scale;
                strip.origin.y = bounds.top() + px(top);
                let alpha = highlight(dark, top, (row + 1) as f32 / scale);
                window.paint_quad(fill(strip, hsla(0., 0., 1., alpha)));
            }
        },
    )
    .absolute()
    .top_0()
    .left_0()
    .w_full()
    .h(px(1.))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duplicate_minimization_does_not_discard_the_saved_frame_callback() {
        let mut state = Minimized::default();
        assert!(state.should_forward(1, true));
        assert!(!state.should_forward(1, true));
        assert!(state.should_forward(2, true));
        assert!(state.should_forward(1, false));
        assert!(state.should_forward(1, false));
        assert!(!state.should_forward(2, true));
        assert!(state.should_forward(1, true));
    }

    #[test]
    fn caption_click_tolerates_jitter_until_four_logical_points() {
        for (dpi, limit) in [(0, 4), (96, 4), (120, 5), (144, 6), (168, 7), (192, 8)] {
            assert!(!drag_started(0, limit - 1, dpi));
            assert!(drag_started(-limit, 0, dpi));
        }
        assert!(!drag_started(2, 3, 96));
        assert!(drag_started(-3, 3, 96));
        assert!(drag_started(3, -4, 120));
    }

    #[cfg(windows)]
    #[test]
    fn locked_caption_filters_system_commands_but_allows_taskbar_restore() {
        use windows_sys::Win32::UI::WindowsAndMessaging::*;
        for command in [SC_MOVE | HTCAPTION, SC_SIZE | 8, SC_MINIMIZE, SC_MAXIMIZE] {
            assert!(blocked_caption_command(command as usize, false));
        }
        assert!(blocked_caption_command(SC_RESTORE as usize, false));
        assert!(!blocked_caption_command(SC_RESTORE as usize, true));
        for command in [SC_CLOSE, SC_KEYMENU, SC_NEXTWINDOW] {
            assert!(!blocked_caption_command(command as usize, false));
        }
    }

    #[cfg(windows)]
    #[test]
    fn physical_primary_tracks_the_windows_button_order() {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::*;
        assert_eq!(primary_key(false), i32::from(VK_LBUTTON));
        assert_eq!(primary_key(true), i32::from(VK_RBUTTON));
    }

    #[cfg(windows)]
    #[test]
    fn fixed_windows_filter_only_resize_edges() {
        use windows_sys::Win32::UI::WindowsAndMessaging::*;
        for edge in [
            HTTOP,
            HTBOTTOM,
            HTLEFT,
            HTRIGHT,
            HTTOPLEFT,
            HTTOPRIGHT,
            HTBOTTOMLEFT,
            HTBOTTOMRIGHT,
        ] {
            assert!(is_resize_edge(edge as isize));
        }
        for other in [
            HTCLIENT,
            HTCAPTION,
            HTCLOSE,
            HTMAXBUTTON,
            HTMINBUTTON,
            HTNOWHERE,
        ] {
            assert!(!is_resize_edge(other as isize));
        }
    }

    #[test]
    fn restored_caption_anchor_tracks_the_pointer_fraction_on_either_side() {
        for (x, width, restored, expected) in [
            (0, 1920, 1280, 0),
            (960, 1920, 1280, 640),
            (1728, 1920, 1280, 1152),
            (1, 2, 1001, 501),
            (1500, 2400, 1280, 800),
            (-10, 1920, 1280, 0),
            (2100, 1920, 1280, 1280),
            (0, 0, 1280, 0),
        ] {
            assert_eq!(restored_grab(x, width, restored), expected);
        }
    }

    #[test]
    fn crossing_monitors_preserves_logical_offsets_and_restored_width_fraction() {
        let normal = CaptionGrab {
            origin: (720, 24),
            dpi: 144,
            maximized_width: None,
        };
        let zoomed = CaptionGrab {
            maximized_width: Some(1920),
            ..normal
        };
        for (dpi, x, y) in [
            (96, 480, 16),
            (120, 600, 20),
            (144, 720, 24),
            (192, 960, 32),
        ] {
            assert_eq!(normal.at(dpi, 0), (x, y));
            assert_eq!(zoomed.at(dpi, 1000), (375, y));
        }
        let fractional = CaptionGrab {
            origin: (-16, 23),
            dpi: 96,
            maximized_width: None,
        };
        assert_eq!(fractional.at(120, 0), (-20, 29));
        assert_eq!(fractional.at(0, 0), (-16, 23));
        assert_eq!(
            CaptionGrab {
                dpi: 0,
                ..fractional
            }
            .at(144, 0),
            (-16, 23)
        );
    }

    #[test]
    fn settings_chrome_has_the_same_total_highlight_across_monitors() {
        for dark in [true, false] {
            for scale in [1_f32, 1.25, 1.5, 1.75, 2., 2.5, 3., 4.] {
                let sum = (0..scale.ceil() as u32)
                    .map(|row| highlight(dark, row as f32 / scale, (row + 1) as f32 / scale))
                    .sum::<f32>();
                let expected = if dark { 0.15 } else { 0.375 };
                assert!((sum / scale - expected).abs() < 0.0001);
            }
        }
    }

    #[cfg(windows)]
    #[test]
    fn native_theme_reset_reapplies_the_frame_even_when_the_color_scheme_is_unchanged() {
        use windows_sys::Win32::UI::WindowsAndMessaging::*;
        assert!(refreshes_frame(WM_THEMECHANGED, 0));
        assert!(refreshes_frame(WM_DWMCOMPOSITIONCHANGED, 0));
        assert!(refreshes_frame(WM_SETTINGCHANGE, SPI_SETHIGHCONTRAST as usize));
        assert!(!refreshes_frame(WM_SETTINGCHANGE, SPI_SETWHEELSCROLLLINES as usize));
        for msg in [WM_MOVE, WM_SIZE, WM_WINDOWPOSCHANGED, WM_PAINT, WM_NCDESTROY] {
            assert!(!refreshes_frame(msg, 0));
        }
    }

    #[cfg(windows)]
    #[test]
    fn restore_keeps_the_requested_curve_through_square_frames() {
        use crate::chrome::corners::Profile;
        for profile in [Some(Profile::Workspace), Some(Profile::Settings), None] {
            for (square, caption_blocked) in [
                (false, false),
                (true, false),
                (true, true),
                (false, true),
                (false, false),
            ] {
                let style = Style {
                    system: WindowAppearance::Dark,
                    dark: true,
                    square,
                    caption_blocked,
                    profile,
                };
                assert_eq!(style.retained_profile(false), profile);
                assert_eq!(style.retained_profile(true), None);
            }
        }
    }

    #[cfg(windows)]
    #[test]
    fn frame_tracks_app_scheme_independently_of_system_scheme() {
        use windows_sys::Win32::Graphics::Dwm::*;
        for system in [WindowAppearance::Light, WindowAppearance::Dark] {
            for dark in [true, false] {
                for square in [true, false] {
                    let style = Style {
                        system,
                        dark,
                        square,
                        caption_blocked: false,
                        profile: Some(crate::chrome::corners::Profile::Workspace),
                    };
                    let attrs = style.attributes(false);
                    assert_eq!(style.attributes(true)[2].1, DWMWA_COLOR_DEFAULT);
                    assert_eq!(attrs[0].1, dark as u32);
                    assert_eq!(
                        attrs[1].1,
                        if square {
                            DWMWCP_DONOTROUND
                        } else {
                            DWMWCP_ROUND
                        } as u32
                    );
                    assert_eq!(attrs[2], (DWMWA_BORDER_COLOR, DWMWA_COLOR_NONE));
                }
            }
        }
    }
}
