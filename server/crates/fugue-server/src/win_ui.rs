//! Modern dark-mode native Win32 control panel & system tray for single-file `fugue-server.exe`.
//!
//! Renders an anti-aliased custom-painted dark UI matching Fugue's Twilight theme, with:
//! - Windows 10/11 native dark titlebar (DWM) + Per-Monitor DPI scaling
//! - Double-buffered analytical-SDF rounded cards, animated pill toggle switches, and hoverable buttons
//! - Borderless dark native `EDIT` inputs for full Windows Chinese IME & clipboard support
//! - Floating toast feedback + live service & Relay status polling

use crate::config::{PersistedServerConfig, DEFAULT_HTTP_PORT};
use crate::win_ui_canvas::{Canvas, Color};
use std::cell::RefCell;
use std::ffi::c_void;
use std::fs::OpenOptions;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::ptr::{null, null_mut};
use std::time::{Duration, Instant};

// --- Process creation flags ---
const CREATE_NO_WINDOW: u32 = 0x0800_0000;
const DETACHED_PROCESS: u32 = 0x0000_0008;

// --- Window styles & messages ---
const WS_OVERLAPPED: u32 = 0x0000_0000;
const WS_CAPTION: u32 = 0x00C0_0000;
const WS_SYSMENU: u32 = 0x0008_0000;
const WS_MINIMIZEBOX: u32 = 0x0002_0000;
const WS_CLIPCHILDREN: u32 = 0x0200_0000;
const WS_VISIBLE: u32 = 0x1000_0000;
const WS_CHILD: u32 = 0x4000_0000;
const WS_TABSTOP: u32 = 0x0001_0000;
const ES_AUTOHSCROLL: u32 = 0x0080;
const ES_NUMBER: u32 = 0x2000;

const WM_CREATE: u32 = 0x0001;
const WM_DESTROY: u32 = 0x0002;
const WM_PAINT: u32 = 0x000F;
const WM_CLOSE: u32 = 0x0010;
const WM_ERASEBKGND: u32 = 0x0014;
const WM_SETCURSOR: u32 = 0x0020;
const WM_SETFONT: u32 = 0x0030;
const WM_COMMAND: u32 = 0x0111;
const WM_TIMER: u32 = 0x0113;
const WM_CTLCOLOREDIT: u32 = 0x0133;
const WM_CTLCOLORSTATIC: u32 = 0x0138;
const WM_MOUSEMOVE: u32 = 0x0200;
const WM_LBUTTONDOWN: u32 = 0x0201;
const WM_LBUTTONUP: u32 = 0x0202;
const WM_RBUTTONUP: u32 = 0x0205;
const WM_MOUSELEAVE: u32 = 0x02A3;
const WM_DPICHANGED: u32 = 0x02E0;
const WM_APP_TRAY: u32 = 0x8001;
const WM_SERVICE_EVENT: u32 = 0x8002;
const WM_REVEAL_TRAY: u32 = 0x8003;
const WM_YIELD_TRAY: u32 = 0x8004;
mod integrated;
pub use integrated::run_with_server;

const EN_SETFOCUS: u16 = 0x0100;
const EN_KILLFOCUS: u16 = 0x0200;
const EN_CHANGE: u16 = 0x0300;
const EM_SETCUEBANNER: u32 = 0x1501;

const SW_HIDE: i32 = 0;
const SW_SHOW: i32 = 5;
const SW_RESTORE: i32 = 9;
const TRANSPARENT: i32 = 1;
const OPAQUE: i32 = 2;
const SRCCOPY: u32 = 0x00CC_0020;
const DIB_RGB_COLORS: u32 = 0;
const BI_RGB: u32 = 0;
const CLEARTYPE_QUALITY: u32 = 5;
const DI_NORMAL: u32 = 0x0003;
const HTCLIENT: isize = 1;
const TME_LEAVE: u32 = 0x0000_0002;

const DT_LEFT: u32 = 0x0000_0000;
const DT_CENTER: u32 = 0x0000_0001;
const DT_VCENTER: u32 = 0x0000_0004;
const DT_SINGLELINE: u32 = 0x0000_0020;
const DT_NOPREFIX: u32 = 0x0000_0800;
const DT_END_ELLIPSIS: u32 = 0x0000_8000;

const NIM_ADD: u32 = 0x0000_0000;
const NIM_MODIFY: u32 = 0x0000_0001;
const NIM_DELETE: u32 = 0x0000_0002;
const NIF_MESSAGE: u32 = 0x0000_0001;
const NIF_ICON: u32 = 0x0000_0002;
const NIF_TIP: u32 = 0x0000_0004;

const MF_STRING: u32 = 0x0000_0000;
const MF_SEPARATOR: u32 = 0x0000_0800;
const TPM_RIGHTBUTTON: u32 = 0x0002;
const TPM_BOTTOMALIGN: u32 = 0x0020;

const CF_UNICODETEXT: u32 = 13;
const GMEM_MOVEABLE: u32 = 0x0002;

const IDC_ARROW: *const u16 = 32512 as *const u16;
const IDC_HAND: *const u16 = 32649 as *const u16;
const IDI_APPLICATION: *const u16 = 32512 as *const u16;
const IMAGE_ICON: u32 = 1;
const SM_CXSCREEN: i32 = 0;
const SM_CYSCREEN: i32 = 1;
const SM_CXICON: i32 = 11;
const SM_CYICON: i32 = 12;
const SM_CXSMICON: i32 = 49;
const SM_CYSMICON: i32 = 50;

const HKEY_CURRENT_USER: isize = -2147483647isize;
const KEY_READ: u32 = 0x20019;
const KEY_WRITE: u32 = 0x20006;
const REG_SZ: u32 = 1;
const ERROR_SUCCESS: i32 = 0;
const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
const STILL_ACTIVE: u32 = 259;

// Native EDIT child control IDs
const ID_EDIT_RELAY: i32 = 1011;
const ID_EDIT_NODE: i32 = 1012;
const ID_EDIT_TUNNEL: i32 = 1013;
const ID_EDIT_PORT: i32 = 1014;
const ID_EDIT_TOKEN: i32 = 1015;

// Tray menu IDs
const IDM_SHOW: u32 = 2001;
const IDM_START: u32 = 2002;
const IDM_STOP: u32 = 2003;
const IDM_OPEN_APP: u32 = 2004;
const IDM_LOG: u32 = 2005;
const IDM_EXIT_KEEP: u32 = 2006;
const IDM_OPEN_AGENTS: u32 = 2007;
mod tray_menu;
mod service_job;
const IDM_RESTART: u32 = 2008;
const IDM_AUTOSTART: u32 = 2009;

const TIMER_POLL_ID: usize = 1;
const TIMER_ANIM_ID: usize = 2;

// Logical DIP client dimensions
const LOGICAL_W: f32 = 540.0;
const LOGICAL_H: f32 = 648.0;

// --- Fugue Twilight Theme Palette ---
const C_BG: Color = Color::hex(0x0D0F17);
const C_CARD: Color = Color::hex(0x161A26);
const C_CARD_BORDER: Color = Color::hex(0x252C40);
const C_INPUT_BG: Color = Color::hex(0x0F121C);
const C_INPUT_DISABLED_BG: Color = Color::hex(0x131722);
const C_INPUT_BORDER: Color = Color::hex(0x2A324A);
const C_INPUT_FOCUS: Color = Color::hex(0x6C63FF);

const C_TEXT_PRIMARY: Color = Color::hex(0xF1F4FA);
const C_TEXT_SECONDARY: Color = Color::hex(0x8D97B0);
const C_TEXT_MUTED: Color = Color::hex(0x5E6882);

const C_ACCENT: Color = Color::hex(0x6C63FF);
const C_ACCENT_HOVER: Color = Color::hex(0x7D75FF);
const C_ACCENT_PRESS: Color = Color::hex(0x5B52E6);

const C_TEAL: Color = Color::hex(0x22D3A6);
const C_AMBER: Color = Color::hex(0xF5B73B);
const C_RED: Color = Color::hex(0xF45B69);
const C_BLUE: Color = Color::hex(0x60A5FA);

const C_BTN_SUBTLE: Color = Color::hex(0x212738);
const C_BTN_SUBTLE_HOVER: Color = Color::hex(0x2B3349);
const C_BTN_SUBTLE_PRESS: Color = Color::hex(0x1B2030);
const C_BTN_SUBTLE_BORDER: Color = Color::hex(0x313A54);

const C_BTN_DANGER_BG: Color = Color::hex(0x331B24);
const C_BTN_DANGER_HOVER: Color = Color::hex(0x45222F);
const C_BTN_DANGER_BORDER: Color = Color::hex(0x7F3145);

type HWND = *mut c_void;
type HINSTANCE = *mut c_void;
type HICON = *mut c_void;
type HCURSOR = *mut c_void;
type HBRUSH = *mut c_void;
type HMENU = *mut c_void;
type HFONT = *mut c_void;
type HDC = *mut c_void;
type HBITMAP = *mut c_void;
type HANDLE = *mut c_void;
type HMODULE = *mut c_void;
type WNDPROC = unsafe extern "system" fn(HWND, u32, usize, isize) -> isize;

#[repr(C)]
#[derive(Clone, Copy)]
struct POINT {
    x: i32,
    y: i32,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct RECT {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
}

#[repr(C)]
struct PAINTSTRUCT {
    hdc: HDC,
    f_erase: i32,
    rc_paint: RECT,
    f_restore: i32,
    f_inc_update: i32,
    rgb_reserved: [u8; 32],
}

#[repr(C)]
struct WNDCLASSEXW {
    cb_size: u32,
    style: u32,
    lpfn_wnd_proc: WNDPROC,
    cb_cls_extra: i32,
    cb_wnd_extra: i32,
    h_instance: HINSTANCE,
    h_icon: HICON,
    h_cursor: HCURSOR,
    hbr_background: HBRUSH,
    lpsz_menu_name: *const u16,
    lpsz_class_name: *const u16,
    h_icon_sm: HICON,
}

#[repr(C)]
struct MSG {
    hwnd: HWND,
    message: u32,
    w_param: usize,
    l_param: isize,
    time: u32,
    pt: POINT,
}

#[repr(C)]
struct NOTIFYICONDATAW {
    cb_size: u32,
    hwnd: HWND,
    u_id: u32,
    u_flags: u32,
    u_callback_message: u32,
    h_icon: HICON,
    sz_tip: [u16; 128],
}

#[repr(C)]
struct TRACKMOUSEEVENT {
    cb_size: u32,
    dw_flags: u32,
    hwnd_track: HWND,
    dw_hover_time: u32,
}

#[repr(C)]
struct BITMAPINFOHEADER {
    bi_size: u32,
    bi_width: i32,
    bi_height: i32,
    bi_planes: u16,
    bi_bit_count: u16,
    bi_compression: u32,
    bi_size_image: u32,
    bi_x_pels_per_meter: i32,
    bi_y_pels_per_meter: i32,
    bi_clr_used: u32,
    bi_clr_important: u32,
}

#[repr(C)]
struct BITMAPINFO {
    bmi_header: BITMAPINFOHEADER,
    bmi_colors: [u32; 1],
}

#[link(name = "user32")]
extern "system" {
    fn RegisterClassExW(lpwcx: *const WNDCLASSEXW) -> u16;
    fn CreateWindowExW(
        dw_ex_style: u32,
        lp_class_name: *const u16,
        lp_window_name: *const u16,
        dw_style: u32,
        x: i32,
        y: i32,
        n_width: i32,
        n_height: i32,
        hwnd_parent: HWND,
        h_menu: HMENU,
        h_instance: HINSTANCE,
        lp_param: *mut c_void,
    ) -> HWND;
    fn DefWindowProcW(hwnd: HWND, msg: u32, w_param: usize, l_param: isize) -> isize;
    fn GetMessageW(lp_msg: *mut MSG, hwnd: HWND, min: u32, max: u32) -> i32;
    fn IsDialogMessageW(h_dlg: HWND, lp_msg: *mut MSG) -> i32;
    fn TranslateMessage(lp_msg: *const MSG) -> i32;
    fn DispatchMessageW(lp_msg: *const MSG) -> isize;
    fn PostQuitMessage(exit_code: i32);
    fn MessageBoxW(hwnd: HWND, text: *const u16, caption: *const u16, kind: u32) -> i32;
    fn ShowWindow(hwnd: HWND, cmd_show: i32) -> i32;
    fn UpdateWindow(hwnd: HWND) -> i32;
    fn InvalidateRect(hwnd: HWND, lp_rect: *const RECT, b_erase: i32) -> i32;
    fn BeginPaint(hwnd: HWND, lp_paint: *mut PAINTSTRUCT) -> HDC;
    fn EndPaint(hwnd: HWND, lp_paint: *const PAINTSTRUCT) -> i32;
    fn GetClientRect(hwnd: HWND, lp_rect: *mut RECT) -> i32;
    fn AdjustWindowRectEx(lp_rect: *mut RECT, dw_style: u32, b_menu: i32, dw_ex_style: u32) -> i32;
    fn MoveWindow(hwnd: HWND, x: i32, y: i32, w: i32, h: i32, b_repaint: i32) -> i32;
    fn SetForegroundWindow(hwnd: HWND) -> i32;
    fn SetFocus(hwnd: HWND) -> HWND;
    fn DestroyWindow(hwnd: HWND) -> i32;
    fn FindWindowW(lp_class_name: *const u16, lp_window_name: *const u16) -> HWND;
    fn LoadIconW(h_instance: HINSTANCE, lp_icon_name: *const u16) -> HICON;
    fn LoadImageW(
        h_inst: HINSTANCE,
        name: *const u16,
        img_type: u32,
        cx: i32,
        cy: i32,
        fu_load: u32,
    ) -> HANDLE;
    fn DrawIconEx(
        hdc: HDC,
        x_left: i32,
        y_top: i32,
        h_icon: HICON,
        cx_width: i32,
        cy_width: i32,
        i_step_if_ani_cur: u32,
        hbr_flicker_free_draw: HBRUSH,
        di_flags: u32,
    ) -> i32;
    fn LoadCursorW(h_instance: HINSTANCE, lp_cursor_name: *const u16) -> HCURSOR;
    fn SetCursor(h_cursor: HCURSOR) -> HCURSOR;
    fn TrackMouseEvent(lp_event_track: *mut TRACKMOUSEEVENT) -> i32;
    fn GetDlgItem(hwnd: HWND, id: i32) -> HWND;
    fn SendMessageW(hwnd: HWND, msg: u32, w_param: usize, l_param: isize) -> isize;
    fn PostMessageW(hwnd: HWND, msg: u32, w_param: usize, l_param: isize) -> i32;
    fn SetWindowTextW(hwnd: HWND, text: *const u16) -> i32;
    fn GetWindowTextLengthW(hwnd: HWND) -> i32;
    fn GetWindowTextW(hwnd: HWND, buf: *mut u16, max_count: i32) -> i32;
    fn EnableWindow(hwnd: HWND, enable: i32) -> i32;
    fn SetTimer(hwnd: HWND, id: usize, elapse: u32, func: *const c_void) -> usize;
    fn KillTimer(hwnd: HWND, id: usize) -> i32;
    fn IsWindowVisible(hwnd: HWND) -> i32;
    fn GetWindowThreadProcessId(hwnd: HWND, pid: *mut u32) -> u32;
    fn GetSystemMetrics(index: i32) -> i32;
    fn DrawTextW(hdc: HDC, lpch_text: *const u16, cch_text: i32, lprc: *mut RECT, format: u32) -> i32;
    fn CreatePopupMenu() -> HMENU;
    fn AppendMenuW(h_menu: HMENU, u_flags: u32, u_id: usize, lp_new_item: *const u16) -> i32;
    fn TrackPopupMenu(
        h_menu: HMENU,
        u_flags: u32,
        x: i32,
        y: i32,
        n_reserved: i32,
        hwnd: HWND,
        prc_rect: *const c_void,
    ) -> i32;
    fn DestroyMenu(h_menu: HMENU) -> i32;
    fn GetCursorPos(lp_point: *mut POINT) -> i32;
    fn OpenClipboard(hwnd: HWND) -> i32;
    fn EmptyClipboard() -> i32;
    fn SetClipboardData(u_format: u32, h_mem: HANDLE) -> HANDLE;
    fn CloseClipboard() -> i32;
}

#[link(name = "gdi32")]
extern "system" {
    fn CreateCompatibleDC(hdc: HDC) -> HDC;
    fn DeleteDC(hdc: HDC) -> i32;
    fn CreateDIBSection(
        hdc: HDC,
        pbmi: *const BITMAPINFO,
        usage: u32,
        ppv_bits: *mut *mut c_void,
        h_section: HANDLE,
        offset: u32,
    ) -> HBITMAP;
    fn SelectObject(hdc: HDC, h: *mut c_void) -> *mut c_void;
    fn DeleteObject(ho: *mut c_void) -> i32;
    fn BitBlt(
        hdc: HDC,
        x: i32,
        y: i32,
        cx: i32,
        cy: i32,
        hdc_src: HDC,
        x1: i32,
        y1: i32,
        rop: u32,
    ) -> i32;
    fn CreateSolidBrush(color: u32) -> HBRUSH;
    fn CreateFontW(
        c_height: i32,
        c_width: i32,
        c_escapement: i32,
        c_orientation: i32,
        c_weight: i32,
        b_italic: u32,
        b_underline: u32,
        b_strike_out: u32,
        i_char_set: u32,
        i_out_precision: u32,
        i_clip_precision: u32,
        i_quality: u32,
        i_pitch_and_family: u32,
        psz_face_name: *const u16,
    ) -> HFONT;
    fn SetBkMode(hdc: HDC, mode: i32) -> i32;
    fn SetBkColor(hdc: HDC, color: u32) -> u32;
    fn SetTextColor(hdc: HDC, color: u32) -> u32;
}

#[link(name = "shell32")]
extern "system" {
    fn Shell_NotifyIconW(dw_message: u32, lp_data: *mut NOTIFYICONDATAW) -> i32;
    fn ShellExecuteW(
        hwnd: HWND,
        lp_operation: *const u16,
        lp_file: *const u16,
        lp_parameters: *const u16,
        lp_directory: *const u16,
        n_show_cmd: i32,
    ) -> HINSTANCE;
}

#[link(name = "kernel32")]
extern "system" {
    fn GetModuleHandleW(lp_module_name: *const u16) -> HINSTANCE;
    fn LoadLibraryW(lp_lib_file_name: *const u16) -> HMODULE;
    fn GetProcAddress(h_module: HMODULE, lp_proc_name: *const u8) -> *const c_void;
    fn OpenProcess(dw_desired_access: u32, b_inherit_handle: i32, dw_process_id: u32) -> HANDLE;
    fn QueryFullProcessImageNameW(process: HANDLE, flags: u32, name: *mut u16, len: *mut u32) -> i32;
    fn GetExitCodeProcess(h_process: HANDLE, lp_exit_code: *mut u32) -> i32;
    fn CloseHandle(h_object: HANDLE) -> i32;
    fn GlobalAlloc(u_flags: u32, dw_bytes: usize) -> HANDLE;
    fn GlobalLock(h_mem: HANDLE) -> *mut c_void;
    fn GlobalUnlock(h_mem: HANDLE) -> i32;
}

#[link(name = "advapi32")]
extern "system" {
    fn RegOpenKeyExW(
        h_key: isize,
        lp_sub_key: *const u16,
        ul_options: u32,
        sam_desired: u32,
        phk_result: *mut isize,
    ) -> i32;
    fn RegQueryValueExW(
        h_key: isize,
        lp_value_name: *const u16,
        lp_reserved: *mut u32,
        lp_type: *mut u32,
        lp_data: *mut u8,
        lpcb_data: *mut u32,
    ) -> i32;
    fn RegSetValueExW(
        h_key: isize,
        lp_value_name: *const u16,
        reserved: u32,
        dw_type: u32,
        lp_data: *const u8,
        cb_data: u32,
    ) -> i32;
    fn RegDeleteValueW(h_key: isize, lp_value_name: *const u16) -> i32;
    fn RegCloseKey(h_key: isize) -> i32;
}

// --- Logical geometry helpers ---
#[derive(Clone, Copy, Debug)]
struct BoxF {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
}

impl BoxF {
    const fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Self { x, y, w, h }
    }

    fn contains(&self, px: f32, py: f32) -> bool {
        px >= self.x && px <= self.x + self.w && py >= self.y && py <= self.y + self.h
    }

    fn scaled(&self, s: f32) -> Self {
        Self {
            x: self.x * s,
            y: self.y * s,
            w: self.w * s,
            h: self.h * s,
        }
    }

    fn to_rect(&self, s: f32) -> RECT {
        RECT {
            left: (self.x * s).round() as i32,
            top: (self.y * s).round() as i32,
            right: ((self.x + self.w) * s).round() as i32,
            bottom: ((self.y + self.h) * s).round() as i32,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HitId {
    ServiceToggle,
    ServiceRestart,
    SwitchRelay,
    SwitchAllowLan,
    SwitchAutoStart,
    BtnSave,
    BtnRegenToken,
    ChipRelayUrl,
    BtnCopyRelay,
    ChipDirectUrl,
    BtnCopyDirect,
    BtnFirewall,
    BtnOpenLog,
    BtnHideTray,
}

// Layout definitions in logical DIPs (540 x 648)
const R_HERO_CARD: BoxF = BoxF::new(20.0, 14.0, 500.0, 76.0);
const R_BTN_RESTART: BoxF = BoxF::new(350.0, 35.0, 62.0, 34.0);
const R_BTN_SERVICE: BoxF = BoxF::new(420.0, 35.0, 84.0, 34.0);

const R_RELAY_CARD: BoxF = BoxF::new(20.0, 102.0, 500.0, 174.0);
const R_SW_RELAY: BoxF = BoxF::new(462.0, 117.0, 42.0, 24.0);
const R_IN_RELAY: BoxF = BoxF::new(36.0, 168.0, 468.0, 34.0);
const R_IN_NODE: BoxF = BoxF::new(36.0, 228.0, 226.0, 34.0);
const R_IN_TUNNEL: BoxF = BoxF::new(278.0, 228.0, 226.0, 34.0);

const R_NET_CARD: BoxF = BoxF::new(20.0, 288.0, 500.0, 174.0);
const R_BTN_SAVE: BoxF = BoxF::new(394.0, 300.0, 110.0, 28.0);
const R_IN_PORT: BoxF = BoxF::new(36.0, 356.0, 108.0, 34.0);
const R_SW_LAN: BoxF = BoxF::new(278.0, 361.0, 42.0, 24.0);
const R_SW_AUTOSTART: BoxF = BoxF::new(462.0, 361.0, 42.0, 24.0);
const R_IN_TOKEN: BoxF = BoxF::new(36.0, 416.0, 372.0, 34.0);
const R_BTN_REGEN: BoxF = BoxF::new(416.0, 416.0, 88.0, 34.0);

const R_URL_CARD: BoxF = BoxF::new(20.0, 474.0, 500.0, 112.0);
const R_CHIP_RELAY: BoxF = BoxF::new(86.0, 492.0, 344.0, 34.0);
const R_BTN_COPY_RELAY: BoxF = BoxF::new(438.0, 492.0, 66.0, 34.0);
const R_CHIP_DIRECT: BoxF = BoxF::new(86.0, 536.0, 344.0, 34.0);
const R_BTN_COPY_DIRECT: BoxF = BoxF::new(438.0, 536.0, 66.0, 34.0);

const R_BTN_FIREWALL: BoxF = BoxF::new(20.0, 600.0, 126.0, 32.0);
const R_BTN_LOG: BoxF = BoxF::new(154.0, 600.0, 106.0, 32.0);
const R_BTN_HIDE: BoxF = BoxF::new(422.0, 600.0, 98.0, 32.0);

#[derive(Default)]
struct ServerRuntimeInfo {
    pid: Option<u32>,
    relay_state: String,
    relay_url: String,
    session_count: u64,
}

struct FontSet {
    title: HFONT,
    section: HFONT,
    label: HFONT,
    body: HFONT,
    btn: HFONT,
    mono: HFONT,
    badge: HFONT,
}

impl FontSet {
    unsafe fn create(scale: f32) -> Self {
        let ui_face = to_wide("Microsoft YaHei UI");
        let mono_face = to_wide("Consolas");
        let mk = |face: &[u16], px: f32, weight: i32| -> HFONT {
            CreateFontW(
                -((px * scale).round() as i32),
                0,
                0,
                0,
                weight,
                0,
                0,
                0,
                1,
                0,
                0,
                CLEARTYPE_QUALITY,
                0,
                face.as_ptr(),
            )
        };
        Self {
            title: mk(&ui_face, 19.0, 700),
            section: mk(&ui_face, 14.5, 600),
            label: mk(&ui_face, 12.0, 400),
            body: mk(&ui_face, 13.5, 400),
            btn: mk(&ui_face, 13.0, 600),
            mono: mk(&mono_face, 12.5, 400),
            badge: mk(&ui_face, 11.5, 600),
        }
    }

    unsafe fn destroy(&mut self) {
        for f in [
            self.title,
            self.section,
            self.label,
            self.body,
            self.btn,
            self.mono,
            self.badge,
        ] {
            if !f.is_null() {
                DeleteObject(f);
            }
        }
        *self = Self {
            title: null_mut(),
            section: null_mut(),
            label: null_mut(),
            body: null_mut(),
            btn: null_mut(),
            mono: null_mut(),
            badge: null_mut(),
        };
    }
}

struct BackBuffer {
    hdc: HDC,
    bitmap: HBITMAP,
    old_obj: *mut c_void,
    bits: *mut u8,
    width: i32,
    height: i32,
}

impl BackBuffer {
    fn empty() -> Self {
        Self {
            hdc: null_mut(),
            bitmap: null_mut(),
            old_obj: null_mut(),
            bits: null_mut(),
            width: 0,
            height: 0,
        }
    }

    unsafe fn ensure(&mut self, ref_dc: HDC, w: i32, h: i32) -> bool {
        if w <= 0 || h <= 0 {
            return false;
        }
        if self.width == w && self.height == h && !self.hdc.is_null() && !self.bits.is_null() {
            return true;
        }
        self.destroy();
        let hdc = CreateCompatibleDC(ref_dc);
        if hdc.is_null() {
            return false;
        }
        let bmi = BITMAPINFO {
            bmi_header: BITMAPINFOHEADER {
                bi_size: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                bi_width: w,
                bi_height: -h, // top-down DIB
                bi_planes: 1,
                bi_bit_count: 32,
                bi_compression: BI_RGB,
                bi_size_image: 0,
                bi_x_pels_per_meter: 0,
                bi_y_pels_per_meter: 0,
                bi_clr_used: 0,
                bi_clr_important: 0,
            },
            bmi_colors: [0],
        };
        let mut bits: *mut c_void = null_mut();
        let bmp = CreateDIBSection(hdc, &bmi, DIB_RGB_COLORS, &mut bits, null_mut(), 0);
        if bmp.is_null() || bits.is_null() {
            DeleteDC(hdc);
            return false;
        }
        let old = SelectObject(hdc, bmp);
        self.hdc = hdc;
        self.bitmap = bmp;
        self.old_obj = old;
        self.bits = bits as *mut u8;
        self.width = w;
        self.height = h;
        true
    }

    unsafe fn destroy(&mut self) {
        if !self.hdc.is_null() {
            if !self.old_obj.is_null() {
                SelectObject(self.hdc, self.old_obj);
            }
            if !self.bitmap.is_null() {
                DeleteObject(self.bitmap);
            }
            DeleteDC(self.hdc);
        }
        *self = Self::empty();
    }
}

struct ToastState {
    text: String,
    is_error: bool,
    shown_at: Instant,
    duration: Duration,
}

struct UiState {
    service_job: Option<service_job::Job>,
    /// The server's runtime directory: pid, `server-info.json`, `server.log`.
    state_dir: PathBuf,
    /// Its persistent directory: `server-config.json` (see `state_dirs.rs`).
    config_dir: PathBuf,
    dpi: u32,
    scale: f32,
    icon_large: HICON,
    icon_small: HICON,
    fonts: FontSet,
    brush_input: HBRUSH,
    brush_input_disabled: HBRUSH,
    backbuffer: BackBuffer,

    // Toggle & form states
    relay_enabled: bool,
    allow_lan: bool,
    auto_start: bool,
    dirty: bool,
    suppress_change: bool,

    // Smooth animation progress (0.0 ..= 1.0)
    anim_relay: f32,
    anim_lan: f32,
    anim_autostart: f32,
    anim_active: bool,

    // Interaction state
    hovered: Option<HitId>,
    pressed: Option<HitId>,
    focused_edit: Option<i32>,
    tracking_mouse: bool,

    // Live runtime snapshot
    runtime: ServerRuntimeInfo,
    relay_url_display: String,
    direct_url_display: String,

    // Floating toast notification
    toast: Option<ToastState>,
}

thread_local! {
    static UI: RefCell<Option<UiState>> = const { RefCell::new(None) };
}

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(std::iter::once(0)).collect()
}

fn enable_per_monitor_dpi() {
    unsafe {
        let name = to_wide("user32.dll");
        let hmod = GetModuleHandleW(name.as_ptr());
        if hmod.is_null() {
            return;
        }
        let proc = GetProcAddress(hmod, b"SetProcessDpiAwarenessContext\0".as_ptr());
        if !proc.is_null() {
            let func: extern "system" fn(*mut c_void) -> i32 = std::mem::transmute(proc);
            // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (DPI_AWARENESS_CONTEXT)-4
            let _ = func((-4isize) as *mut c_void);
        }
    }
}

fn get_window_dpi(hwnd: HWND) -> u32 {
    unsafe {
        let name = to_wide("user32.dll");
        let hmod = GetModuleHandleW(name.as_ptr());
        if !hmod.is_null() {
            let proc = GetProcAddress(hmod, b"GetDpiForWindow\0".as_ptr());
            if !proc.is_null() {
                let func: extern "system" fn(HWND) -> u32 = std::mem::transmute(proc);
                let dpi = func(hwnd);
                if dpi >= 72 {
                    return dpi;
                }
            }
        }
    }
    96
}

fn adjust_rect_for_dpi(rect: &mut RECT, style: u32, dpi: u32) {
    unsafe {
        let name = to_wide("user32.dll");
        let hmod = GetModuleHandleW(name.as_ptr());
        if !hmod.is_null() {
            let proc = GetProcAddress(hmod, b"AdjustWindowRectExForDpi\0".as_ptr());
            if !proc.is_null() {
                let func: extern "system" fn(*mut RECT, u32, i32, u32, u32) -> i32 =
                    std::mem::transmute(proc);
                if func(rect, style, 0, 0, dpi) != 0 {
                    return;
                }
            }
        }
        AdjustWindowRectEx(rect, style, 0, 0);
    }
}

fn apply_dwm_dark_titlebar(hwnd: HWND) {
    unsafe {
        let lib_name = to_wide("dwmapi.dll");
        let hmod = LoadLibraryW(lib_name.as_ptr());
        if hmod.is_null() {
            return;
        }
        let proc = GetProcAddress(hmod, b"DwmSetWindowAttribute\0".as_ptr());
        if proc.is_null() {
            return;
        }
        let dwm_set: extern "system" fn(HWND, u32, *const c_void, u32) -> i32 =
            std::mem::transmute(proc);
        let dark: u32 = 1;
        // DWMWA_USE_IMMERSIVE_DARK_MODE (20 on Win10 2004+/Win11, fallback 19 on Win10 1903)
        if dwm_set(hwnd, 20, &dark as *const u32 as *const c_void, 4) != 0 {
            let _ = dwm_set(hwnd, 19, &dark as *const u32 as *const c_void, 4);
        }
        // DWMWA_CAPTION_COLOR (35 on Win11): seamlessly match #0D0F17 canvas
        let caption_color: u32 = C_BG.colorref();
        let _ = dwm_set(hwnd, 35, &caption_color as *const u32 as *const c_void, 4);
        let text_color: u32 = C_TEXT_PRIMARY.colorref();
        let _ = dwm_set(hwnd, 36, &text_color as *const u32 as *const c_void, 4);
    }
}

fn self_exe_path() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| PathBuf::from("fugue-server.exe"))
}

fn is_process_alive(pid: u32) -> bool {
    unsafe {
        let handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if handle.is_null() {
            return false;
        }
        let mut code: u32 = 0;
        let ok = GetExitCodeProcess(handle, &mut code) != 0;
        CloseHandle(handle);
        ok && code == STILL_ACTIVE
    }
}

fn running_server_pid(state_dir: &Path) -> Option<u32> {
    let raw = std::fs::read_to_string(state_dir.join("server.pid")).ok()?;
    let pid: u32 = raw.trim().parse().ok()?;
    if is_process_alive(pid) {
        Some(pid)
    } else {
        None
    }
}

fn read_runtime_info(state_dir: &Path) -> ServerRuntimeInfo {
    let pid = running_server_pid(state_dir);
    let mut info = ServerRuntimeInfo {
        pid,
        ..Default::default()
    };
    if pid.is_none() {
        return info;
    }
    if let Some(v) = tray_menu::snapshot(state_dir, pid) {
        info.relay_state = v
            .get("relay_state")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string();
        info.relay_url = v
            .get("relay_url")
            .and_then(|s| s.as_str())
            .unwrap_or("")
            .to_string();
        info.session_count = v.get("session_count").and_then(|n| n.as_u64()).unwrap_or(0);
    }
    info
}

fn autostart_enabled() -> bool {
    let subkey = to_wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let val_name = to_wide("FugueServer");
    unsafe {
        let mut hkey: isize = 0;
        if RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_READ, &mut hkey) != ERROR_SUCCESS
        {
            return false;
        }
        let mut ty: u32 = 0;
        let mut sz: u32 = 0;
        let rc = RegQueryValueExW(
            hkey,
            val_name.as_ptr(),
            null_mut(),
            &mut ty,
            null_mut(),
            &mut sz,
        );
        RegCloseKey(hkey);
        rc == ERROR_SUCCESS && sz > 0
    }
}

fn set_autostart(enabled: bool) {
    let subkey = to_wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let val_name = to_wide("FugueServer");
    unsafe {
        let mut hkey: isize = 0;
        if RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_WRITE, &mut hkey)
            != ERROR_SUCCESS
        {
            return;
        }
        if enabled {
            let exe = self_exe_path();
            let cmd = format!("\"{}\" --minimized --auto-start", exe.display());
            let wide = to_wide(&cmd);
            let bytes = (wide.len() * std::mem::size_of::<u16>()) as u32;
            let _ = RegSetValueExW(
                hkey,
                val_name.as_ptr(),
                0,
                REG_SZ,
                wide.as_ptr() as *const u8,
                bytes,
            );
        } else {
            let _ = RegDeleteValueW(hkey, val_name.as_ptr());
        }
        RegCloseKey(hkey);
    }
}

fn start_service(state_dir: &Path) -> Result<(), String> {
    if running_server_pid(state_dir).is_some() {
        return Ok(());
    }
    let exe = self_exe_path();
    let _ = std::fs::create_dir_all(state_dir);
    let log_path = state_dir.join("server.log");
    let out_file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .map_err(|e| format!("无法打开日志文件: {e}"))?;
    let err_file = out_file
        .try_clone()
        .map_err(|e| format!("无法复制日志句柄: {e}"))?;

    Command::new(&exe)
        .args(["--minimized", "--auto-start"])
        .stdin(Stdio::null())
        .stdout(Stdio::from(out_file))
        .stderr(Stdio::from(err_file))
        .creation_flags(CREATE_NO_WINDOW | DETACHED_PROCESS)
        .spawn()
        .map_err(|e| format!("启动后台服务失败: {e}"))?;

    for _ in 0..50 {
        if running_server_pid(state_dir).is_some() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(80));
    }
    Err("服务启动超时，请检查服务日志。".into())
}

const MB_YESNO: u32 = 0x0000_0004;
const MB_ICONWARNING: u32 = 0x0000_0030;
const IDYES: i32 = 6;

// Match ServerStopConfirmation. A failed busy list never authorizes an
// unattended shutdown, even if the last process snapshot looked empty.
fn empty_service(info: &serde_json::Value, busy: &serde_json::Value) -> bool {
    info["block_count"].as_u64() == Some(0)
        && busy["count"].as_u64() == Some(0)
        && busy["terminals"].as_array().is_some_and(Vec::is_empty)
}

fn stop_warning(restart: bool, survives: bool, busy: &serde_json::Value, zh: bool) -> (&'static str, String) {
    let tr = |en: &'static str, cn: &'static str| if zh { cn } else { en };
    let (title, mut text) = if restart {
        (tr("Restart the Fugue Server?", "确定要重启 Fugue Server 吗？"),
         tr("Restarting the server will close active terminal sessions hosted on it.",
            "重启 Server 会关闭当前托管在后台的活跃终端会话。").to_owned())
    } else {
        (tr("Stop the Fugue Server?", "确定要停止 Fugue Server 吗？"),
         tr("Stopping the server will terminate active terminal sessions and pause Feishu sync.",
            "停止 Server 会终止活跃终端会话并暂停飞书同步。").to_owned())
    };
    if !restart && survives {
        text.push_str(tr(" Restarting the server instead keeps them running.", " 改为重启 Server 则可让它们继续运行。"));
    }
    let rows = busy["terminals"].as_array().map(Vec::as_slice).unwrap_or_default();
    let total = busy["count"].as_u64().unwrap_or_default().max(rows.len() as u64);
    let mut lines = Vec::new();
    for item in rows.iter().take(6) {
        let name = item["name"].as_str().unwrap_or_default()
            .split_whitespace().collect::<Vec<_>>().join(" ").replace('\0', "");
        let name = if name.is_empty() { tr("Terminal", "终端") } else { name.as_str() };
        let reason = match item["reason"].as_str() {
            Some("blocked") => tr("is waiting on a response", "正在等待响应"),
            Some("unseen") => tr("has a response you haven’t seen", "有你尚未查看的回复"),
            _ => tr("is still working", "仍在运行"),
        };
        lines.push(format!("{name} {reason}"));
    }
    let more = total.saturating_sub(lines.len() as u64);
    if more > 0 {
        lines.push(if zh { format!("以及另外 {more} 个") } else { format!("and {more} more") });
    }
    if !lines.is_empty() {
        text.push_str("\n\n");
        text.push_str(&lines.join("\n"));
    }
    (title, text)
}

fn confirm_stop_service(hwnd: HWND, restart: bool, survives: bool, busy: &serde_json::Value) -> bool {
    const MB_DEFBUTTON2: u32 = 0x0000_0100;
    let (title, text) = stop_warning(restart, survives, busy, tray_menu::chinese());
    let body = to_wide(&text);
    let caption = to_wide(title);
    unsafe { MessageBoxW(hwnd, body.as_ptr(), caption.as_ptr(), MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2) == IDYES }
}

#[test]
fn tray_shutdown_requires_two_consistent_empty_reads() {
    use serde_json::json;
    let info = json!({"block_count":0});
    let list = json!({"terminals":[], "count":0});
    assert!(empty_service(&info, &list));
    assert!(!empty_service(&info, &json!(null)));
    assert!(!empty_service(&json!({}), &list));
    assert!(!empty_service(&json!({"block_count":1}), &list));
    assert!(!empty_service(&info, &json!({"terminals":[], "count":1})));
    assert!(!empty_service(&info, &json!({"terminals":[{}], "count":0})));
}

#[test]
fn tray_restart_and_stop_describe_the_actual_impact() {
    use serde_json::json;
    let list = json!({"count":9, "terminals":[
        {"name":"one\nline","reason":"blocked"}, {"name":"two","reason":"unseen"},
        {}, {}, {}, {}, {"name":"not listed"}
    ]});
    let (title, text) = stop_warning(false, true, &list, false);
    assert_eq!(title, "Stop the Fugue Server?");
    assert!(text.contains("Feishu") && text.contains("keeps them running"));
    assert!(text.contains("one line is waiting") && text.contains("two has a response"));
    assert!(text.ends_with("and 3 more") && !text.contains("not listed"));
    let (title, text) = stop_warning(true, false, &list, true);
    assert!(title.contains("重启") && !text.contains("飞书"));
    assert!(text.contains("尚未查看") && text.ends_with("以及另外 3 个"));
}

// Windows named pipes are synchronous. Bound the UI wait, and never send a
// delayed mutation following a timeout or a daemon replacement.
fn request(pid: u32, method: &'static str, params: serde_json::Value) -> Result<serde_json::Value, String> {
    checked_request(pid, method, params, false)
}

fn checked_request(pid: u32, method: &'static str, params: serde_json::Value, require_empty: bool) -> Result<serde_json::Value, String> {
    let (tx, rx) = std::sync::mpsc::channel();
    let started = Instant::now();
    let timeout = Duration::from_secs(3);
    let zh = tray_menu::chinese();
    let unavailable = if zh { "服务未响应，请刷新后重试。" } else { "Server unavailable. Refresh and try again." };
    std::thread::spawn(move || {
        let result = (|| {
            let env = std::env::vars().collect();
            let path = fugue_cli::framed::server_socket_path(&env)?;
            #[cfg(debug_assertions)]
            let path = dev_profile().map(|(_, id)| format!(r"\\.\pipe\fugue-dev-{id}")).unwrap_or(path);
            if !path.starts_with(r"\\.\pipe\") { return None; }
            let mut pipe = fugue_cli::framed::FramedSocket::open(&path,timeout)?;
            let info = pipe.rpc("server.info", serde_json::json!({})).ok()?;
            if info["server_pid"].as_u64() != Some(pid.into()) || started.elapsed() >= timeout {
                return None;
            }
            if method == "server.info" {
                return Some(info);
            }
            if require_empty {
                // Recheck immediately before shutdown on the same daemon pipe.
                let busy = pipe.rpc("server.busy_terminals", serde_json::json!({})).ok()?;
                if !empty_service(&info, &busy) || started.elapsed() >= timeout {
                    return None;
                }
            }
            pipe.rpc(method, params).ok()
        })();
        let _ = tx.send(result);
    });
    rx.recv_timeout(timeout).ok().flatten().ok_or_else(||unavailable.to_owned())
}

fn stop_service(
    dir: &Path,
    pid: u32,
    restart: bool,
    confirm: impl Fn(bool, serde_json::Value) -> bool,
) -> Result<bool, String> {
    // The menu may outlive a daemon. Never stop its replacement.
    if running_server_pid(dir) != Some(pid) {
        return Ok(false);
    }
    let info = request(pid, "server.info", serde_json::json!({})).unwrap_or_default();
    let survives = fugue_protocol::terminals_survive_restart(&info);
    let response = if restart && survives {
        // The server verifies preservation again when it handles the request.
        let result = request(pid, "server.restart", serde_json::json!({"keep_terminals":true,"relaunch":false}));
        if result.is_err() && request(pid, "server.info", serde_json::json!({}))
            .is_ok_and(|fresh| fugue_protocol::restart_would_end_terminals(&fresh, pid.into()))
        {
            let busy = request(pid, "server.busy_terminals", serde_json::json!({})).unwrap_or_default();
            if !confirm(false, busy) { return Ok(false); }
            request(pid, "server.shutdown", serde_json::json!({}))
        } else {
            result
        }
    } else {
        let busy = request(pid, "server.busy_terminals", serde_json::json!({})).unwrap_or_default();
        let empty = empty_service(&info, &busy);
        if !empty && !confirm(survives, busy) { return Ok(false); }
        checked_request(pid, "server.shutdown", serde_json::json!({"only_if_empty":empty}), empty)
    };
    response?;
    for _ in 0..80 {
        if integrated::stopped(pid) {
            if !restart && pid == std::process::id() {
                integrated::keep_stopped_menu();
            }
            return Ok(running_server_pid(dir).is_none());
        }
        std::thread::sleep(Duration::from_millis(75));
    }
    Err(if tray_menu::chinese() { "服务仍在退出，请稍后重试。" } else { "Server is still stopping. Try again later." }.to_owned())
}

fn open_firewall_port(hwnd: HWND, port: u16) {
    let params = format!(
        "-NoProfile -Command \"New-NetFirewallRule -DisplayName 'Fugue Server {port}' -Direction Inbound -Protocol TCP -LocalPort {port} -Action Allow -ErrorAction SilentlyContinue\""
    );
    let verb = to_wide("runas");
    let file = to_wide("powershell.exe");
    let args = to_wide(&params);
    unsafe {
        ShellExecuteW(
            hwnd,
            verb.as_ptr(),
            file.as_ptr(),
            args.as_ptr(),
            null(),
            SW_HIDE,
        );
    }
}

fn open_log_file(hwnd: HWND, state_dir: &Path) {
    let log_path = state_dir.join("server.log");
    // Match the helper on macOS. If the log hasn't been written yet,
    // show its directory without creating an empty file.
    let target = if log_path.is_file() { log_path.as_path() } else { state_dir };
    let verb = to_wide("open");
    let file = to_wide(&target.to_string_lossy());
    unsafe {
        ShellExecuteW(hwnd, verb.as_ptr(), file.as_ptr(), null(), null(), SW_SHOW);
    }
}

fn copy_text_to_clipboard(hwnd: HWND, text: &str) -> bool {
    if text.is_empty() {
        return false;
    }
    let wide = to_wide(text);
    let bytes = wide.len() * std::mem::size_of::<u16>();
    unsafe {
        if OpenClipboard(hwnd) == 0 {
            return false;
        }
        EmptyClipboard();
        let hmem = GlobalAlloc(GMEM_MOVEABLE, bytes);
        let mut ok = false;
        if !hmem.is_null() {
            let ptr = GlobalLock(hmem) as *mut u16;
            if !ptr.is_null() {
                std::ptr::copy_nonoverlapping(wide.as_ptr(), ptr, wide.len());
                GlobalUnlock(hmem);
                ok = !SetClipboardData(CF_UNICODETEXT, hmem).is_null();
            }
        }
        CloseClipboard();
        ok
    }
}

unsafe fn set_edit_text(hwnd: HWND, id: i32, text: &str) {
    let ctrl = GetDlgItem(hwnd, id);
    if !ctrl.is_null() {
        let w = to_wide(text);
        SetWindowTextW(ctrl, w.as_ptr());
    }
}

unsafe fn get_edit_text(hwnd: HWND, id: i32) -> String {
    let ctrl = GetDlgItem(hwnd, id);
    if ctrl.is_null() {
        return String::new();
    }
    let len = GetWindowTextLengthW(ctrl);
    if len <= 0 {
        return String::new();
    }
    let mut buf = vec![0u16; (len + 1) as usize];
    let got = GetWindowTextW(ctrl, buf.as_mut_ptr(), len + 1);
    if got <= 0 {
        return String::new();
    }
    String::from_utf16_lossy(&buf[..got as usize])
}

unsafe fn set_edit_placeholder(hwnd: HWND, id: i32, placeholder: &str) {
    let ctrl = GetDlgItem(hwnd, id);
    if !ctrl.is_null() {
        let w = to_wide(placeholder);
        SendMessageW(ctrl, EM_SETCUEBANNER, 1, w.as_ptr() as isize);
    }
}

unsafe fn add_or_update_tray(hwnd: HWND, icon: HICON, tip: &str, modify: bool) -> bool {
    if integrated::hidden() { return false; }
    let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
    nid.cb_size = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hwnd = hwnd;
    nid.u_id = 1;
    nid.u_flags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.u_callback_message = WM_APP_TRAY;
    nid.h_icon = icon;
    let tip_u16: Vec<u16> = tip.encode_utf16().take(127).collect();
    for (i, ch) in tip_u16.iter().enumerate() {
        nid.sz_tip[i] = *ch;
    }
    // Explorer can drop the icon while the helper keeps running. The next
    // status poll re-registers the same HWND/id without restarting the daemon.
    (modify && Shell_NotifyIconW(NIM_MODIFY, &mut nid) != 0)
        || Shell_NotifyIconW(NIM_ADD, &mut nid) != 0
}

unsafe fn remove_tray_icon(hwnd: HWND) -> bool {
    let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
    nid.cb_size = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hwnd = hwnd;
    nid.u_id = 1;
    Shell_NotifyIconW(NIM_DELETE, &mut nid) != 0
}

// Fugue.exe and the CLI fugue.exe collide on case-insensitive filesystems.
// Only resolve the GUI in the installation root, never beside the daemon or via PATH.
fn settings_companion(server: &Path) -> Option<PathBuf> {
    let dir = server.parent()?;
    let name = dir.file_name()?.to_str()?;
    let root = dir.parent()?;
    if name.eq_ignore_ascii_case("server") || name.eq_ignore_ascii_case("bin") {
        Some(root.join("Fugue.exe"))
    } else if name == format!("windows-{}", std::env::consts::ARCH)
        && root.file_name()?.to_str()? == "server"
        && root.parent()?.file_name()?.to_str()? == "dist"
    {
        Some(root.parent()?.join("windows-dev").join("Fugue.exe"))
    } else {
        None
    }
}

fn agents_companion(server: &Path) -> Option<PathBuf> {
    Some(settings_companion(server)?.with_file_name("Fugue Agents.exe"))
}

#[test]
fn companion_resolution_skips_the_case_insensitive_cli_name() {
    let root = Path::new(r"C:\Fugue");
    for subdir in ["bin", "server"] {
        let server = root.join(subdir).join("fugue-server.exe");
        assert_eq!(settings_companion(&server), Some(root.join("Fugue.exe")));
        assert_eq!(agents_companion(&server), Some(root.join("Fugue Agents.exe")));
    }
    let dev = root.join("dist");
    assert_eq!(settings_companion(&dev.join("server").join(format!("windows-{}",std::env::consts::ARCH)).join("fugue-server.exe")), Some(dev.join("windows-dev/Fugue.exe")));
    assert_eq!(settings_companion(&root.join("fugue-server.exe")), None);
    assert_eq!(agents_companion(&root.join("fugue-server.exe")), None);
}

// Only forward a page name, never the tray's other startup arguments.
// The companion owns the page list and compatibility with older names.
fn settings_arguments(page: Option<&str>) -> Vec<&str> {
    let mut args = vec!["--server-settings"];
    if let Some(name) = page.filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric())) {
        args.extend(["--page", name]);
    }
    args
}

#[test]
fn companion_forwards_only_the_requested_settings_page() {
    for name in ["server", "integrations", "schedules", "remoteHosts", "agents", "webShell", "feishu"] {
        assert_eq!(settings_arguments(Some(name)), ["--server-settings", "--page", name]);
    }
    for invalid in [None, Some(""), Some("--tray"), Some("webShell --light")] {
        assert_eq!(settings_arguments(invalid), ["--server-settings"]);
    }
}

fn launch_companion(args: &[&str]) -> bool {
    launch_frontend(settings_companion(&self_exe_path()), args)
}

fn launch_frontend(path: Option<PathBuf>, args: &[&str]) -> bool {
    let Some(gui) = path.filter(|p| p.is_file()) else {
        return false;
    };
    Command::new(gui).args(args).creation_flags(CREATE_NO_WINDOW)
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().is_ok()
}

unsafe fn show_settings(hwnd: HWND) {
    if launch_companion(&settings_arguments(None)) { return; }
    // The single-file server distribution can still be managed without the GUI.
    if !UI.with(|c| c.borrow().as_ref().is_some_and(|s| s.dirty)) {
        load_config_into_ui(hwnd);
    }
    refresh_runtime_state(hwnd);
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
}

fn show_toast(hwnd: HWND, text: impl Into<String>, is_error: bool) {
    UI.with(|cell| {
        if let Some(st) = cell.borrow_mut().as_mut() {
            st.toast = Some(ToastState {
                text: text.into(),
                is_error,
                shown_at: Instant::now(),
                duration: Duration::from_millis(if is_error { 3200 } else { 2200 }),
            });
            ensure_anim_timer(hwnd, st);
        }
    });
    unsafe {
        InvalidateRect(hwnd, null(), 0);
    }
}

fn ensure_anim_timer(hwnd: HWND, st: &mut UiState) {
    if !st.anim_active {
        st.anim_active = true;
        unsafe {
            SetTimer(hwnd, TIMER_ANIM_ID, 16, null());
        }
    }
}

fn hit_test(st: &UiState, lx: f32, ly: f32) -> Option<HitId> {
    if st.service_job.is_none() && R_BTN_SERVICE.contains(lx, ly) {
        return Some(HitId::ServiceToggle);
    }
    if st.service_job.is_none() && st.runtime.pid.is_some() && R_BTN_RESTART.contains(lx, ly) {
        return Some(HitId::ServiceRestart);
    }
    if R_SW_RELAY.contains(lx, ly) {
        return Some(HitId::SwitchRelay);
    }
    if st.service_job.is_none() && R_BTN_SAVE.contains(lx, ly) {
        return Some(HitId::BtnSave);
    }
    if R_SW_LAN.contains(lx, ly) {
        return Some(HitId::SwitchAllowLan);
    }
    if R_SW_AUTOSTART.contains(lx, ly) {
        return Some(HitId::SwitchAutoStart);
    }
    if R_BTN_REGEN.contains(lx, ly) {
        return Some(HitId::BtnRegenToken);
    }
    if R_BTN_COPY_RELAY.contains(lx, ly) {
        return Some(HitId::BtnCopyRelay);
    }
    if R_CHIP_RELAY.contains(lx, ly) {
        return Some(HitId::ChipRelayUrl);
    }
    if R_BTN_COPY_DIRECT.contains(lx, ly) {
        return Some(HitId::BtnCopyDirect);
    }
    if R_CHIP_DIRECT.contains(lx, ly) {
        return Some(HitId::ChipDirectUrl);
    }
    if R_BTN_FIREWALL.contains(lx, ly) {
        return Some(HitId::BtnFirewall);
    }
    if R_BTN_LOG.contains(lx, ly) {
        return Some(HitId::BtnOpenLog);
    }
    if R_BTN_HIDE.contains(lx, ly) {
        return Some(HitId::BtnHideTray);
    }
    None
}

unsafe fn position_edit_controls(hwnd: HWND, st: &UiState) {
    let s = st.scale;
    let place = |id: i32, boxf: BoxF, font: HFONT| {
        let ctrl = GetDlgItem(hwnd, id);
        if ctrl.is_null() {
            return;
        }
        // Center single-line EDIT text vertically inside the 34px rounded container
        let pad_x = (10.0 * s).round() as i32;
        let text_h = (20.0 * s).round() as i32;
        let box_y = (boxf.y * s).round() as i32;
        let box_h = (boxf.h * s).round() as i32;
        let y = box_y + ((box_h - text_h) / 2).max(2);
        let x = (boxf.x * s).round() as i32 + pad_x;
        let w = ((boxf.w * s).round() as i32 - pad_x * 2).max(24);
        SendMessageW(ctrl, WM_SETFONT, font as usize, 1);
        MoveWindow(ctrl, x, y, w, text_h, 1);
    };
    place(ID_EDIT_RELAY, R_IN_RELAY, st.fonts.mono);
    place(ID_EDIT_NODE, R_IN_NODE, st.fonts.body);
    place(ID_EDIT_TUNNEL, R_IN_TUNNEL, st.fonts.mono);
    place(ID_EDIT_PORT, R_IN_PORT, st.fonts.mono);
    place(ID_EDIT_TOKEN, R_IN_TOKEN, st.fonts.mono);
}

unsafe fn create_edit_controls(hwnd: HWND, h_instance: HINSTANCE, st: &UiState) {
    let edit_cls = to_wide("EDIT");
    let mk = |id: i32, extra_style: u32, placeholder: &str| {
        let ctrl = CreateWindowExW(
            0,
            edit_cls.as_ptr(),
            to_wide("").as_ptr(),
            WS_CHILD | WS_VISIBLE | WS_TABSTOP | ES_AUTOHSCROLL | extra_style,
            0,
            0,
            100,
            20,
            hwnd,
            id as isize as HMENU,
            h_instance,
            null_mut(),
        );
        if !ctrl.is_null() && !placeholder.is_empty() {
            set_edit_placeholder(hwnd, id, placeholder);
        }
    };
    mk(ID_EDIT_RELAY, 0, "例如 192.0.2.22:8765");
    mk(ID_EDIT_NODE, 0, "本机显示名称");
    mk(ID_EDIT_TUNNEL, 0, "留空自动生成");
    mk(ID_EDIT_PORT, ES_NUMBER, "17777");
    mk(ID_EDIT_TOKEN, 0, "访问令牌");
    position_edit_controls(hwnd, st);
}

unsafe fn sync_relay_edit_enabled(hwnd: HWND, enabled: bool) {
    let flag = if enabled { 1 } else { 0 };
    for id in [ID_EDIT_RELAY, ID_EDIT_NODE, ID_EDIT_TUNNEL] {
        let ctrl = GetDlgItem(hwnd, id);
        if !ctrl.is_null() {
            EnableWindow(ctrl, flag);
            InvalidateRect(ctrl, null(), 1);
        }
    }
}

unsafe fn load_config_into_ui(hwnd: HWND) {
    let config_dir = UI.with(|c| c.borrow().as_ref().map(|s| s.config_dir.clone()));
    let Some(config_dir) = config_dir else { return };

    let mut cfg = PersistedServerConfig::load_or_default(&config_dir);
    let mut need_save = false;
    if cfg.auth_token.trim().is_empty() {
        cfg.auth_token = uuid::Uuid::new_v4().simple().to_string();
        need_save = true;
    }
    if cfg.node_name.trim().is_empty() && !PersistedServerConfig::config_path(&config_dir).is_file() {
        cfg.node_name = fugue_feishu::relay_client::default_node_name();
        need_save = true;
    }
    if need_save {
        let _ = cfg.save(&config_dir);
    }

    let autostart = autostart_enabled();
    UI.with(|cell| {
        if let Some(st) = cell.borrow_mut().as_mut() {
            st.suppress_change = true;
            st.relay_enabled = cfg.relay_enabled;
            st.allow_lan = cfg.allow_lan;
            st.auto_start = autostart;
            st.anim_relay = if cfg.relay_enabled { 1.0 } else { 0.0 };
            st.anim_lan = if cfg.allow_lan { 1.0 } else { 0.0 };
            st.anim_autostart = if autostart { 1.0 } else { 0.0 };
            st.dirty = false;
        }
    });

    set_edit_text(hwnd, ID_EDIT_RELAY, &cfg.relay_url);
    set_edit_text(hwnd, ID_EDIT_NODE, &cfg.node_name);
    set_edit_text(hwnd, ID_EDIT_TUNNEL, &cfg.tunnel_id);
    set_edit_text(hwnd, ID_EDIT_PORT, &cfg.http_port.to_string());
    set_edit_text(hwnd, ID_EDIT_TOKEN, &cfg.auth_token);
    sync_relay_edit_enabled(hwnd, cfg.relay_enabled);

    UI.with(|cell| {
        if let Some(st) = cell.borrow_mut().as_mut() {
            st.suppress_change = false;
        }
    });
}

unsafe fn read_form_config(hwnd: HWND) -> Result<PersistedServerConfig, String> {
    let port_str = get_edit_text(hwnd, ID_EDIT_PORT);
    let http_port: u16 = port_str
        .trim()
        .parse()
        .ok()
        .filter(|p: &u16| *p > 0)
        .ok_or_else(|| "监听端口必须是 1 ~ 65535 之间的数字".to_string())?;
    let relay_url = get_edit_text(hwnd, ID_EDIT_RELAY).trim().to_string();
    let (relay_enabled, allow_lan) = UI.with(|cell| {
        cell.borrow()
            .as_ref()
            .map(|s| (s.relay_enabled, s.allow_lan))
            .unwrap_or((false, true))
    });
    if relay_enabled && relay_url.is_empty() {
        return Err("启用了转发服务器，请填写转发地址（如 192.0.2.22:8765）".to_string());
    }
    let mut auth_token = get_edit_text(hwnd, ID_EDIT_TOKEN).trim().to_string();
    if auth_token.is_empty() {
        auth_token = uuid::Uuid::new_v4().simple().to_string();
        UI.with(|c| {
            if let Some(s) = c.borrow_mut().as_mut() {
                s.suppress_change = true;
            }
        });
        set_edit_text(hwnd, ID_EDIT_TOKEN, &auth_token);
        UI.with(|c| {
            if let Some(s) = c.borrow_mut().as_mut() {
                s.suppress_change = false;
            }
        });
    }
    let mut node_name = get_edit_text(hwnd, ID_EDIT_NODE).trim().to_string();
    if node_name.is_empty() {
        node_name = fugue_feishu::relay_client::default_node_name();
    }
    let tunnel_id = get_edit_text(hwnd, ID_EDIT_TUNNEL).trim().to_string();
    // The form has no field for the relay's token, the activity switches or the hosted
    // app-server switch: keep the file's.
    let saved = UI
        .with(|c| c.borrow().as_ref().map(|s| s.config_dir.clone()))
        .map(|dir| PersistedServerConfig::load_or_default(&dir));
    let relay_auth_token = saved
        .as_ref()
        .map(|c| c.relay_auth_token.clone())
        .unwrap_or_default();
    let codex_app_server = saved.as_ref().map(|c| c.codex_app_server).unwrap_or(true);
    let codex_hosted_app_server = saved
        .as_ref()
        .map(|c| c.codex_hosted_app_server)
        .unwrap_or(false);
    let activity = saved.map(|c| c.activity).unwrap_or_default();
    Ok(PersistedServerConfig {
        http_port,
        allow_lan,
        auth_token,
        relay_enabled,
        relay_url,
        relay_auth_token,
        tunnel_id,
        node_name,
        activity,
        codex_app_server,
        codex_hosted_app_server,
    })
}

unsafe fn refresh_runtime_state(hwnd: HWND) {
    let state_dir = UI.with(|c| c.borrow().as_ref().map(|s| s.state_dir.clone()));
    let Some(state_dir) = state_dir else { return };

    let info = read_runtime_info(&state_dir);
    let port_val: u16 = get_edit_text(hwnd, ID_EDIT_PORT)
        .trim()
        .parse()
        .unwrap_or(DEFAULT_HTTP_PORT);
    let token = get_edit_text(hwnd, ID_EDIT_TOKEN).trim().to_string();
    let suffix = if token.is_empty() {
        "/mobile".to_string()
    } else {
        format!("/mobile?token={token}")
    };

    let relay_url_display = if !info.relay_url.is_empty() {
        format!("{}{}", info.relay_url.trim_end_matches('/'), suffix)
    } else {
        String::new()
    };

    let allow_lan = UI.with(|c| c.borrow().as_ref().map(|s| s.allow_lan).unwrap_or(true));
    let host_ip = if allow_lan {
        fugue_feishu::relay_client::detect_primary_lan_ip()
            .unwrap_or_else(|| "127.0.0.1".to_string())
    } else {
        "127.0.0.1".to_string()
    };
    let direct_url_display = format!("http://{host_ip}:{port_val}{suffix}");

    let tray_tip = tray_menu::status(tray_menu::chinese(), info.pid.is_some());

    let icon = UI.with(|cell| {
        let mut borrow = cell.borrow_mut();
        if let Some(st) = borrow.as_mut() {
            st.runtime = info;
            st.relay_url_display = relay_url_display;
            st.direct_url_display = direct_url_display;
            Some(st.icon_small)
        } else {
            None
        }
    });
    if let Some(ic) = icon {
        add_or_update_tray(hwnd, ic, tray_tip, true);
    }
    InvalidateRect(hwnd, null(), 0);
}

unsafe fn save_and_maybe_restart(hwnd: HWND, restart_if_running: bool, quiet: bool) -> bool {
    let cfg = match read_form_config(hwnd) {
        Ok(c) => c,
        Err(msg) => {
            show_toast(hwnd, msg, true);
            return false;
        }
    };
    let state_dir = UI.with(|c| c.borrow().as_ref().map(|s| s.state_dir.clone()));
    let Some(state_dir) = state_dir else { return false };
    let config_dir = UI.with(|c| c.borrow().as_ref().map(|s| s.config_dir.clone()));
    let Some(config_dir) = config_dir else { return false };

    if let Err(err) = cfg.save(&config_dir) {
        show_toast(hwnd, format!("保存配置失败: {err}"), true);
        return false;
    }
    let autostart = UI.with(|c| c.borrow().as_ref().map(|s| s.auto_start).unwrap_or(false));
    set_autostart(autostart);

    UI.with(|c| {
        if let Some(st) = c.borrow_mut().as_mut() {
            st.dirty = false;
        }
    });

    if restart_if_running && running_server_pid(&state_dir).is_some() {
        service_job::begin(hwnd, IDM_RESTART, Some("✓ 设置已保存并重启生效"));
    } else if !quiet {
        show_toast(hwnd, "✓ 设置已保存", false);
    }
    refresh_runtime_state(hwnd);
    true
}

unsafe fn handle_click(hwnd: HWND, hit: HitId) {
    let state_dir = UI.with(|c| c.borrow().as_ref().map(|s| s.state_dir.clone()));
    let Some(state_dir) = state_dir else { return };

    match hit {
        HitId::ServiceToggle => {
            if running_server_pid(&state_dir).is_some() {
                service_job::begin(hwnd, IDM_STOP, Some("服务已停止"));
            } else if save_and_maybe_restart(hwnd, false, true) {
                service_job::begin(hwnd, IDM_START, Some("✓ 后台服务已启动"));
            }
        }
        HitId::ServiceRestart => {
            if save_and_maybe_restart(hwnd, false, true) {
                service_job::begin(hwnd, IDM_RESTART, Some("✓ 服务已重启"));
            }
        }
        HitId::SwitchRelay => {
            let new_val = UI.with(|cell| {
                let mut b = cell.borrow_mut();
                if let Some(st) = b.as_mut() {
                    st.relay_enabled = !st.relay_enabled;
                    st.dirty = true;
                    ensure_anim_timer(hwnd, st);
                    st.relay_enabled
                } else {
                    false
                }
            });
            sync_relay_edit_enabled(hwnd, new_val);
            if new_val && get_edit_text(hwnd, ID_EDIT_RELAY).trim().is_empty() {
                UI.with(|c| {
                    if let Some(s) = c.borrow_mut().as_mut() {
                        s.suppress_change = true;
                    }
                });
                set_edit_text(hwnd, ID_EDIT_RELAY, "192.0.2.22:8765");
                UI.with(|c| {
                    if let Some(s) = c.borrow_mut().as_mut() {
                        s.suppress_change = false;
                    }
                });
            }
            InvalidateRect(hwnd, null(), 0);
        }
        HitId::SwitchAllowLan => {
            UI.with(|cell| {
                if let Some(st) = cell.borrow_mut().as_mut() {
                    st.allow_lan = !st.allow_lan;
                    st.dirty = true;
                    ensure_anim_timer(hwnd, st);
                }
            });
            refresh_runtime_state(hwnd);
        }
        HitId::SwitchAutoStart => {
            let new_val = UI.with(|cell| {
                let mut b = cell.borrow_mut();
                if let Some(st) = b.as_mut() {
                    st.auto_start = !st.auto_start;
                    ensure_anim_timer(hwnd, st);
                    st.auto_start
                } else {
                    false
                }
            });
            set_autostart(new_val);
            show_toast(
                hwnd,
                if new_val {
                    "✓ 已开启开机自动启动"
                } else {
                    "已关闭开机自动启动"
                },
                false,
            );
        }
        HitId::BtnSave => {
            let _ = save_and_maybe_restart(hwnd, true, false);
        }
        HitId::BtnRegenToken => {
            let tok = uuid::Uuid::new_v4().simple().to_string();
            UI.with(|c| {
                if let Some(s) = c.borrow_mut().as_mut() {
                    s.suppress_change = true;
                    s.dirty = true;
                }
            });
            set_edit_text(hwnd, ID_EDIT_TOKEN, &tok);
            UI.with(|c| {
                if let Some(s) = c.borrow_mut().as_mut() {
                    s.suppress_change = false;
                }
            });
            refresh_runtime_state(hwnd);
            show_toast(hwnd, "已生成新令牌（请点击「保存并应用」生效）", false);
        }
        HitId::BtnCopyRelay | HitId::ChipRelayUrl => {
            let url = UI.with(|c| {
                c.borrow()
                    .as_ref()
                    .map(|s| s.relay_url_display.clone())
                    .unwrap_or_default()
            });
            if url.is_empty() {
                show_toast(hwnd, "中转隧道尚未连接，请先开启服务并启用转发", true);
            } else if copy_text_to_clipboard(hwnd, &url) {
                show_toast(hwnd, "✓ 已复制中转连接地址", false);
            }
        }
        HitId::BtnCopyDirect | HitId::ChipDirectUrl => {
            let url = UI.with(|c| {
                c.borrow()
                    .as_ref()
                    .map(|s| s.direct_url_display.clone())
                    .unwrap_or_default()
            });
            if !url.is_empty() && copy_text_to_clipboard(hwnd, &url) {
                show_toast(hwnd, "✓ 已复制局域网直连地址", false);
            }
        }
        HitId::BtnFirewall => {
            let port: u16 = get_edit_text(hwnd, ID_EDIT_PORT)
                .trim()
                .parse()
                .unwrap_or(DEFAULT_HTTP_PORT);
            open_firewall_port(hwnd, port);
            show_toast(hwnd, format!("正在请求放行 TCP 端口 {port} ..."), false);
        }
        HitId::BtnOpenLog => {
            open_log_file(hwnd, &state_dir);
        }
        HitId::BtnHideTray => {
            ShowWindow(hwnd, SW_HIDE);
        }
    }
}

unsafe fn draw_text_box(
    hdc: HDC,
    font: HFONT,
    color: Color,
    text: &str,
    rect: RECT,
    flags: u32,
) {
    let mut rc = rect;
    SelectObject(hdc, font);
    SetTextColor(hdc, color.colorref());
    let wide: Vec<u16> = text.encode_utf16().collect();
    DrawTextW(hdc, wide.as_ptr(), wide.len() as i32, &mut rc, flags | DT_NOPREFIX);
}

unsafe fn paint_window(hwnd: HWND) {
    let mut ps: PAINTSTRUCT = std::mem::zeroed();
    let hdc = BeginPaint(hwnd, &mut ps);
    if hdc.is_null() {
        return;
    }

    let mut client = RECT {
        left: 0,
        top: 0,
        right: 0,
        bottom: 0,
    };
    GetClientRect(hwnd, &mut client);
    let cw = (client.right - client.left).max(1);
    let ch = (client.bottom - client.top).max(1);

    UI.with(|cell| {
        let mut borrow = cell.borrow_mut();
        let Some(st) = borrow.as_mut() else { return };
        if !st.backbuffer.ensure(hdc, cw, ch) {
            return;
        }
        let s = st.scale;
        let len = (cw as usize) * (ch as usize) * 4;
        let pixels = std::slice::from_raw_parts_mut(st.backbuffer.bits, len);
        let mut canvas = Canvas::new(cw, ch, pixels);

        // 1. Deep midnight canvas background + subtle Fugue 3-color top accent hairline
        canvas.clear(C_BG);
        canvas.draw_horizontal_gradient_bar(
            0.0,
            0.0,
            cw as f32,
            (2.5 * s).max(2.0),
            Color::hex(0x635BFF),
            Color::hex(0x22D3A6),
            Color::hex(0xF5B73B),
        );

        let draw_card = |c: &mut Canvas, b: BoxF| {
            let sb = b.scaled(s);
            c.draw_rounded_rect(
                sb.x,
                sb.y,
                sb.w,
                sb.h,
                14.0 * s,
                C_CARD,
                Some((C_CARD_BORDER, 1.0 * s.max(1.0))),
            );
        };
        let draw_input_shell = |c: &mut Canvas, b: BoxF, edit_id: i32, disabled: bool| {
            let sb = b.scaled(s);
            let focused = !disabled && st.focused_edit == Some(edit_id);
            let bg = if disabled {
                C_INPUT_DISABLED_BG
            } else {
                C_INPUT_BG
            };
            let border = if focused {
                C_INPUT_FOCUS
            } else {
                C_INPUT_BORDER
            };
            let bw = if focused { 1.5 * s } else { 1.0 * s };
            c.draw_rounded_rect(sb.x, sb.y, sb.w, sb.h, 8.0 * s, bg, Some((border, bw)));
        };

        let is_hov = |id: HitId| st.hovered == Some(id);
        let is_prs = |id: HitId| st.pressed == Some(id);

        let draw_subtle_btn = |c: &mut Canvas, b: BoxF, id: HitId, radius: f32| {
            let sb = b.scaled(s);
            let bg = if is_prs(id) {
                C_BTN_SUBTLE_PRESS
            } else if is_hov(id) {
                C_BTN_SUBTLE_HOVER
            } else {
                C_BTN_SUBTLE
            };
            let border = if is_hov(id) {
                Color::hex(0x434F73)
            } else {
                C_BTN_SUBTLE_BORDER
            };
            c.draw_rounded_rect(sb.x, sb.y, sb.w, sb.h, radius * s, bg, Some((border, 1.0 * s)));
        };

        // --- Cards ---
        draw_card(&mut canvas, R_HERO_CARD);
        draw_card(&mut canvas, R_RELAY_CARD);
        draw_card(&mut canvas, R_NET_CARD);
        draw_card(&mut canvas, R_URL_CARD);

        // --- Hero Card visuals ---
        let running = st.runtime.pid.is_some();
        let working = st.service_job.is_some();
        let dot_color = if running { C_TEAL } else { Color::hex(0x64748B) };
        canvas.draw_status_dot(90.0 * s, 64.0 * s, 4.0 * s, dot_color, running);

        if working {
            draw_subtle_btn(&mut canvas, R_BTN_SERVICE, HitId::ServiceToggle, 9.0);
            if running {
                draw_subtle_btn(&mut canvas, R_BTN_RESTART, HitId::ServiceRestart, 9.0);
            }
        } else if running {
            draw_subtle_btn(&mut canvas, R_BTN_RESTART, HitId::ServiceRestart, 9.0);
            let sb = R_BTN_SERVICE.scaled(s);
            let bg = if is_prs(HitId::ServiceToggle) {
                Color::hex(0x2A141C)
            } else if is_hov(HitId::ServiceToggle) {
                C_BTN_DANGER_HOVER
            } else {
                C_BTN_DANGER_BG
            };
            canvas.draw_rounded_rect(
                sb.x,
                sb.y,
                sb.w,
                sb.h,
                9.0 * s,
                bg,
                Some((C_BTN_DANGER_BORDER, 1.0 * s)),
            );
        } else {
            let sb = R_BTN_SERVICE.scaled(s);
            let bg = if is_prs(HitId::ServiceToggle) {
                C_ACCENT_PRESS
            } else if is_hov(HitId::ServiceToggle) {
                C_ACCENT_HOVER
            } else {
                C_ACCENT
            };
            canvas.draw_rounded_rect(sb.x, sb.y, sb.w, sb.h, 9.0 * s, bg, None);
        }

        // --- Relay Card visuals ---
        // Relay status pill next to title
        let (relay_pill_bg, relay_pill_border, relay_pill_fg, relay_pill_text) = if !st.relay_enabled
        {
            (Color::hex(0x1F2434), Color::hex(0x2F3750), C_TEXT_SECONDARY, "未启用")
        } else if !running {
            (Color::hex(0x1F2434), Color::hex(0x2F3750), C_TEXT_SECONDARY, "等待启动")
        } else {
            match st.runtime.relay_state.as_str() {
                "connected" => (Color::hex(0x11332C), Color::hex(0x1F6E5B), C_TEAL, "已连接"),
                "connecting" => (Color::hex(0x332713), Color::hex(0x70531F), C_AMBER, "连接中"),
                _ => (Color::hex(0x331B24), Color::hex(0x6E2D40), C_RED, "未连接"),
            }
        };
        let r_pill = BoxF::new(182.0, 118.0, 62.0, 22.0).scaled(s);
        canvas.draw_rounded_rect(
            r_pill.x,
            r_pill.y,
            r_pill.w,
            r_pill.h,
            11.0 * s,
            relay_pill_bg,
            Some((relay_pill_border, 1.0 * s)),
        );

        let sw_relay = R_SW_RELAY.scaled(s);
        canvas.draw_toggle_switch(
            sw_relay.x,
            sw_relay.y,
            sw_relay.w,
            sw_relay.h,
            st.anim_relay,
            is_hov(HitId::SwitchRelay),
            C_TEAL,
        );

        draw_input_shell(&mut canvas, R_IN_RELAY, ID_EDIT_RELAY, !st.relay_enabled);
        draw_input_shell(&mut canvas, R_IN_NODE, ID_EDIT_NODE, !st.relay_enabled);
        draw_input_shell(&mut canvas, R_IN_TUNNEL, ID_EDIT_TUNNEL, !st.relay_enabled);

        // --- Network Card visuals ---
        {
            let sb = R_BTN_SAVE.scaled(s);
            if st.dirty && !working {
                let bg = if is_prs(HitId::BtnSave) {
                    C_ACCENT_PRESS
                } else if is_hov(HitId::BtnSave) {
                    C_ACCENT_HOVER
                } else {
                    C_ACCENT
                };
                canvas.draw_rounded_rect(sb.x, sb.y, sb.w, sb.h, 8.0 * s, bg, None);
            } else {
                draw_subtle_btn(&mut canvas, R_BTN_SAVE, HitId::BtnSave, 8.0);
            }
        }
        draw_input_shell(&mut canvas, R_IN_PORT, ID_EDIT_PORT, false);
        let sw_lan = R_SW_LAN.scaled(s);
        canvas.draw_toggle_switch(
            sw_lan.x,
            sw_lan.y,
            sw_lan.w,
            sw_lan.h,
            st.anim_lan,
            is_hov(HitId::SwitchAllowLan),
            C_ACCENT,
        );
        let sw_auto = R_SW_AUTOSTART.scaled(s);
        canvas.draw_toggle_switch(
            sw_auto.x,
            sw_auto.y,
            sw_auto.w,
            sw_auto.h,
            st.anim_autostart,
            is_hov(HitId::SwitchAutoStart),
            C_ACCENT,
        );
        draw_input_shell(&mut canvas, R_IN_TOKEN, ID_EDIT_TOKEN, false);
        draw_subtle_btn(&mut canvas, R_BTN_REGEN, HitId::BtnRegenToken, 8.0);

        // --- URL Card visuals ---
        let tag_relay = BoxF::new(36.0, 496.0, 42.0, 26.0).scaled(s);
        canvas.draw_rounded_rect(
            tag_relay.x,
            tag_relay.y,
            tag_relay.w,
            tag_relay.h,
            7.0 * s,
            Color::hex(0x182842),
            Some((Color::hex(0x2A4775), 1.0 * s)),
        );
        let chip_r = R_CHIP_RELAY.scaled(s);
        canvas.draw_rounded_rect(
            chip_r.x,
            chip_r.y,
            chip_r.w,
            chip_r.h,
            8.0 * s,
            C_INPUT_BG,
            Some((
                if is_hov(HitId::ChipRelayUrl) {
                    Color::hex(0x43517A)
                } else {
                    C_INPUT_BORDER
                },
                1.0 * s,
            )),
        );
        draw_subtle_btn(&mut canvas, R_BTN_COPY_RELAY, HitId::BtnCopyRelay, 8.0);

        let tag_direct = BoxF::new(36.0, 540.0, 42.0, 26.0).scaled(s);
        canvas.draw_rounded_rect(
            tag_direct.x,
            tag_direct.y,
            tag_direct.w,
            tag_direct.h,
            7.0 * s,
            Color::hex(0x12302A),
            Some((Color::hex(0x1E6656), 1.0 * s)),
        );
        let chip_d = R_CHIP_DIRECT.scaled(s);
        canvas.draw_rounded_rect(
            chip_d.x,
            chip_d.y,
            chip_d.w,
            chip_d.h,
            8.0 * s,
            C_INPUT_BG,
            Some((
                if is_hov(HitId::ChipDirectUrl) {
                    Color::hex(0x43517A)
                } else {
                    C_INPUT_BORDER
                },
                1.0 * s,
            )),
        );
        draw_subtle_btn(&mut canvas, R_BTN_COPY_DIRECT, HitId::BtnCopyDirect, 8.0);

        // --- Bottom utility bar ---
        draw_subtle_btn(&mut canvas, R_BTN_FIREWALL, HitId::BtnFirewall, 8.0);
        draw_subtle_btn(&mut canvas, R_BTN_LOG, HitId::BtnOpenLog, 8.0);
        draw_subtle_btn(&mut canvas, R_BTN_HIDE, HitId::BtnHideTray, 8.0);

        // --- Floating Toast Pill (if active) ---
        let toast_info = st.toast.as_ref().and_then(|t| {
            let elapsed = t.shown_at.elapsed();
            if elapsed >= t.duration {
                None
            } else {
                let rem = (t.duration - elapsed).as_secs_f32();
                let alpha = (rem / 0.35).clamp(0.0, 1.0);
                Some((t.text.clone(), t.is_error, alpha))
            }
        });
        if let Some((_, is_err, alpha)) = &toast_info {
            let a = (*alpha * 245.0).round() as u8;
            let (bg, border) = if *is_err {
                (Color::hex(0x3A1923).with_alpha(a), C_RED.with_alpha(a))
            } else {
                (Color::hex(0x11362E).with_alpha(a), C_TEAL.with_alpha(a))
            };
            let tb = BoxF::new(110.0, 598.0, 320.0, 34.0).scaled(s);
            canvas.draw_rounded_rect(tb.x, tb.y, tb.w, tb.h, 17.0 * s, bg, Some((border, 1.2 * s)));
        }

        // --- GDI crisp ClearType text & Fugue App Icon on top of the DIBSection ---
        let mem_dc = st.backbuffer.hdc;
        SetBkMode(mem_dc, TRANSPARENT);

        // Fugue App Icon in Hero Card
        let icon_sz = (40.0 * s).round() as i32;
        if !st.icon_large.is_null() {
            DrawIconEx(
                mem_dc,
                (36.0 * s).round() as i32,
                (32.0 * s).round() as i32,
                st.icon_large,
                icon_sz,
                icon_sz,
                0,
                null_mut(),
                DI_NORMAL,
            );
        }

        // Hero texts
        draw_text_box(
            mem_dc,
            st.fonts.title,
            C_TEXT_PRIMARY,
            "Fugue Server",
            BoxF::new(86.0, 26.0, 240.0, 26.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        let status_line = if let Some(pid) = st.runtime.pid {
            format!("运行中 · PID {pid} · {} 个会话", st.runtime.session_count)
        } else {
            "后台服务已停止".to_string()
        };
        draw_text_box(
            mem_dc,
            st.fonts.label,
            if running { C_TEAL } else { C_TEXT_SECONDARY },
            &status_line,
            BoxF::new(100.0, 54.0, 244.0, 20.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );

        if running {
            draw_text_box(
                mem_dc,
                st.fonts.btn,
                if working { C_TEXT_SECONDARY } else { C_TEXT_PRIMARY },
                "重启",
                R_BTN_RESTART.to_rect(s),
                DT_CENTER | DT_VCENTER | DT_SINGLELINE,
            );
            draw_text_box(
                mem_dc,
                st.fonts.btn,
                if working { C_TEXT_SECONDARY } else { C_RED },
                if working { "处理中…" } else { "停止服务" },
                R_BTN_SERVICE.to_rect(s),
                DT_CENTER | DT_VCENTER | DT_SINGLELINE,
            );
        } else {
            draw_text_box(
                mem_dc,
                st.fonts.btn,
                if working { C_TEXT_SECONDARY } else { Color::rgb(255, 255, 255) },
                if working { "处理中…" } else { "开启服务" },
                R_BTN_SERVICE.to_rect(s),
                DT_CENTER | DT_VCENTER | DT_SINGLELINE,
            );
        }

        // Card 1: Relay texts
        draw_text_box(
            mem_dc,
            st.fonts.section,
            C_TEXT_PRIMARY,
            "转发服务器 (Relay)",
            BoxF::new(36.0, 117.0, 144.0, 24.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.badge,
            relay_pill_fg,
            relay_pill_text,
            BoxF::new(182.0, 118.0, 62.0, 22.0).to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        let relay_lbl_color = if st.relay_enabled {
            C_TEXT_SECONDARY
        } else {
            C_TEXT_MUTED
        };
        draw_text_box(
            mem_dc,
            st.fonts.label,
            relay_lbl_color,
            "转发服务器地址（所有机器统一通过此服务器中转终端）",
            BoxF::new(36.0, 148.0, 460.0, 18.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            relay_lbl_color,
            "本机显示名称",
            BoxF::new(36.0, 208.0, 220.0, 18.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            relay_lbl_color,
            "固定隧道 ID（可选，留空自动生成）",
            BoxF::new(278.0, 208.0, 226.0, 18.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );

        // Card 2: Network & Security texts
        draw_text_box(
            mem_dc,
            st.fonts.section,
            C_TEXT_PRIMARY,
            "网络、安全与启动",
            BoxF::new(36.0, 302.0, 200.0, 24.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.btn,
            if st.dirty && !working {
                Color::rgb(255, 255, 255)
            } else {
                C_TEXT_SECONDARY
            },
            if st.dirty { "保存并应用" } else { "已保存" },
            R_BTN_SAVE.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            C_TEXT_SECONDARY,
            "监听端口",
            BoxF::new(36.0, 336.0, 108.0, 18.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.body,
            C_TEXT_PRIMARY,
            "允许局域网连接",
            BoxF::new(166.0, 360.0, 108.0, 26.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.body,
            C_TEXT_PRIMARY,
            "开机自动启动",
            BoxF::new(354.0, 360.0, 102.0, 26.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            C_TEXT_SECONDARY,
            "访问令牌 (Token)",
            BoxF::new(36.0, 396.0, 200.0, 18.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.btn,
            C_TEXT_PRIMARY,
            "重新生成",
            R_BTN_REGEN.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );

        // Card 3: Connection URLs
        draw_text_box(
            mem_dc,
            st.fonts.badge,
            C_BLUE,
            "中转",
            BoxF::new(36.0, 496.0, 42.0, 26.0).to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        let relay_chip_text = if st.relay_url_display.is_empty() {
            "开启服务并启用转发后自动生成中转地址".to_string()
        } else {
            st.relay_url_display.clone()
        };
        draw_text_box(
            mem_dc,
            st.fonts.mono,
            if st.relay_url_display.is_empty() {
                C_TEXT_MUTED
            } else {
                C_TEXT_PRIMARY
            },
            &relay_chip_text,
            BoxF::new(96.0, 492.0, 324.0, 34.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
        );
        draw_text_box(
            mem_dc,
            st.fonts.btn,
            C_TEXT_PRIMARY,
            "复制",
            R_BTN_COPY_RELAY.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );

        draw_text_box(
            mem_dc,
            st.fonts.badge,
            C_TEAL,
            "直连",
            BoxF::new(36.0, 540.0, 42.0, 26.0).to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.mono,
            C_TEXT_PRIMARY,
            &st.direct_url_display,
            BoxF::new(96.0, 536.0, 324.0, 34.0).to_rect(s),
            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
        );
        draw_text_box(
            mem_dc,
            st.fonts.btn,
            C_TEXT_PRIMARY,
            "复制",
            R_BTN_COPY_DIRECT.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );

        // Bottom utility buttons
        draw_text_box(
            mem_dc,
            st.fonts.label,
            C_TEXT_SECONDARY,
            "放行防火墙端口",
            R_BTN_FIREWALL.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            C_TEXT_SECONDARY,
            "查看运行日志",
            R_BTN_LOG.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );
        draw_text_box(
            mem_dc,
            st.fonts.label,
            C_TEXT_SECONDARY,
            "隐藏到托盘",
            R_BTN_HIDE.to_rect(s),
            DT_CENTER | DT_VCENTER | DT_SINGLELINE,
        );

        // Toast text
        if let Some((text, is_err, _)) = toast_info {
            draw_text_box(
                mem_dc,
                st.fonts.btn,
                if is_err { C_RED } else { C_TEAL },
                &text,
                BoxF::new(118.0, 598.0, 304.0, 34.0).to_rect(s),
                DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS,
            );
        }

        // Atomic flicker-free blit to window DC
        BitBlt(hdc, 0, 0, cw, ch, mem_dc, 0, 0, SRCCOPY);
    });

    EndPaint(hwnd, &ps);
}

fn step_anim(hwnd: HWND) {
    let mut keep_running = false;
    UI.with(|cell| {
        let mut b = cell.borrow_mut();
        let Some(st) = b.as_mut() else { return };

        let ease = |cur: &mut f32, target: bool| -> bool {
            let dst = if target { 1.0 } else { 0.0 };
            let diff = dst - *cur;
            if diff.abs() < 0.02 {
                *cur = dst;
                false
            } else {
                *cur += diff * 0.28;
                true
            }
        };

        if ease(&mut st.anim_relay, st.relay_enabled) {
            keep_running = true;
        }
        if ease(&mut st.anim_lan, st.allow_lan) {
            keep_running = true;
        }
        if ease(&mut st.anim_autostart, st.auto_start) {
            keep_running = true;
        }

        if let Some(t) = &st.toast {
            if t.shown_at.elapsed() >= t.duration {
                st.toast = None;
            } else {
                keep_running = true;
            }
        }

        if !keep_running && st.anim_active {
            st.anim_active = false;
            unsafe {
                KillTimer(hwnd, TIMER_ANIM_ID);
            }
        }
    });
    unsafe {
        InvalidateRect(hwnd, null(), 0);
    }
}

unsafe extern "system" fn wnd_proc(
    hwnd: HWND,
    msg: u32,
    w_param: usize,
    l_param: isize,
) -> isize {
    match msg {
        tray_menu::WM_MEASUREITEM | tray_menu::WM_DRAWITEM if tray_menu::draw_item(msg, l_param) => 1,
        WM_CREATE => {
            apply_dwm_dark_titlebar(hwnd);
            let h_instance = GetModuleHandleW(null());
            let dpi = get_window_dpi(hwnd);
            let scale = dpi as f32 / 96.0;
            UI.with(|cell| {
                if let Some(st) = cell.borrow_mut().as_mut() {
                    st.dpi = dpi;
                    st.scale = scale;
                    st.fonts.destroy();
                    st.fonts = FontSet::create(scale);
                    create_edit_controls(hwnd, h_instance, st);
                    add_or_update_tray(hwnd, st.icon_small, "Fugue Server", false);
                }
            });
            load_config_into_ui(hwnd);
            refresh_runtime_state(hwnd);
            SetTimer(hwnd, TIMER_POLL_ID, 2000, null());
            0
        }
        WM_ERASEBKGND => 1,
        WM_PAINT => {
            paint_window(hwnd);
            0
        }
        WM_CTLCOLOREDIT => {
            let hdc = w_param as HDC;
            SetTextColor(hdc, C_TEXT_PRIMARY.colorref());
            SetBkColor(hdc, C_INPUT_BG.colorref());
            SetBkMode(hdc, OPAQUE);
            UI.with(|c| {
                c.borrow()
                    .as_ref()
                    .map(|s| s.brush_input as isize)
                    .unwrap_or(0)
            })
        }
        WM_CTLCOLORSTATIC => {
            // Disabled EDIT controls send WM_CTLCOLORSTATIC instead of WM_CTLCOLOREDIT
            let hdc = w_param as HDC;
            SetTextColor(hdc, C_TEXT_MUTED.colorref());
            SetBkColor(hdc, C_INPUT_DISABLED_BG.colorref());
            SetBkMode(hdc, OPAQUE);
            UI.with(|c| {
                c.borrow()
                    .as_ref()
                    .map(|s| s.brush_input_disabled as isize)
                    .unwrap_or(0)
            })
        }
        WM_SETCURSOR => {
            let hit_code = (l_param & 0xFFFF) as i16 as isize;
            if hit_code == HTCLIENT {
                let over_clickable = UI.with(|c| {
                    c.borrow()
                        .as_ref()
                        .map(|s| s.hovered.is_some())
                        .unwrap_or(false)
                });
                if over_clickable {
                    SetCursor(LoadCursorW(null_mut(), IDC_HAND));
                    return 1;
                }
            }
            DefWindowProcW(hwnd, msg, w_param, l_param)
        }
        WM_MOUSEMOVE => {
            let x = (l_param & 0xFFFF) as i16 as f32;
            let y = ((l_param >> 16) & 0xFFFF) as i16 as f32;
            let changed = UI.with(|cell| {
                let mut b = cell.borrow_mut();
                let Some(st) = b.as_mut() else { return false };
                if !st.tracking_mouse {
                    st.tracking_mouse = true;
                    let mut tme = TRACKMOUSEEVENT {
                        cb_size: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                        dw_flags: TME_LEAVE,
                        hwnd_track: hwnd,
                        dw_hover_time: 0,
                    };
                    TrackMouseEvent(&mut tme);
                }
                let hit = hit_test(st, x / st.scale, y / st.scale);
                if st.hovered != hit {
                    st.hovered = hit;
                    true
                } else {
                    false
                }
            });
            if changed {
                InvalidateRect(hwnd, null(), 0);
            }
            0
        }
        WM_MOUSELEAVE => {
            UI.with(|cell| {
                if let Some(st) = cell.borrow_mut().as_mut() {
                    st.tracking_mouse = false;
                    st.hovered = None;
                    st.pressed = None;
                }
            });
            InvalidateRect(hwnd, null(), 0);
            0
        }
        WM_LBUTTONDOWN => {
            let x = (l_param & 0xFFFF) as i16 as f32;
            let y = ((l_param >> 16) & 0xFFFF) as i16 as f32;
            let focus_edit = UI.with(|cell| {
                let mut b = cell.borrow_mut();
                let Some(st) = b.as_mut() else { return None };
                let lx = x / st.scale;
                let ly = y / st.scale;
                st.pressed = hit_test(st, lx, ly);
                if st.pressed.is_none() {
                    if st.relay_enabled && R_IN_RELAY.contains(lx, ly) {
                        return Some(ID_EDIT_RELAY);
                    }
                    if st.relay_enabled && R_IN_NODE.contains(lx, ly) {
                        return Some(ID_EDIT_NODE);
                    }
                    if st.relay_enabled && R_IN_TUNNEL.contains(lx, ly) {
                        return Some(ID_EDIT_TUNNEL);
                    }
                    if R_IN_PORT.contains(lx, ly) {
                        return Some(ID_EDIT_PORT);
                    }
                    if R_IN_TOKEN.contains(lx, ly) {
                        return Some(ID_EDIT_TOKEN);
                    }
                }
                None
            });
            if let Some(id) = focus_edit {
                let ctrl = GetDlgItem(hwnd, id);
                if !ctrl.is_null() {
                    SetFocus(ctrl);
                }
            }
            InvalidateRect(hwnd, null(), 0);
            0
        }
        WM_LBUTTONUP => {
            let x = (l_param & 0xFFFF) as i16 as f32;
            let y = ((l_param >> 16) & 0xFFFF) as i16 as f32;
            let clicked = UI.with(|cell| {
                let mut b = cell.borrow_mut();
                let Some(st) = b.as_mut() else { return None };
                let hit = hit_test(st, x / st.scale, y / st.scale);
                let prs = st.pressed.take();
                if hit.is_some() && hit == prs {
                    hit
                } else {
                    None
                }
            });
            InvalidateRect(hwnd, null(), 0);
            if let Some(hit) = clicked {
                handle_click(hwnd, hit);
            }
            0
        }
        WM_COMMAND => {
            let id = (w_param & 0xFFFF) as u32;
            let code = ((w_param >> 16) & 0xFFFF) as u16;
            match id {
                IDM_SHOW => {
                    show_settings(hwnd);
                    return 0;
                }
                IDM_AUTOSTART => {
                    set_autostart(!autostart_enabled());
                    UI.with(|c| {
                        if let Some(s) = c.borrow_mut().as_mut() {
                            s.auto_start = autostart_enabled();
                            s.anim_autostart = if s.auto_start { 1.0 } else { 0.0 };
                        }
                    });
                    return 0;
                }
                IDM_START | IDM_STOP | IDM_RESTART => {
                    // GPUI owns the live edits. Never flush a hidden form on restart.
                    service_job::begin(hwnd, id, None);
                    return 0;
                }
                IDM_OPEN_APP => {
                    launch_companion(&["--show-window"]);
                    return 0;
                }
                IDM_OPEN_AGENTS => {
                    launch_frontend(agents_companion(&self_exe_path()), &[]);
                    return 0;
                }
                IDM_LOG => {
                    if let Some(dir) = UI.with(|c| c.borrow().as_ref().map(|s| s.state_dir.clone())) {
                        open_log_file(hwnd, &dir);
                    }
                    return 0;
                }
                IDM_EXIT_KEEP => {
                    // An upgrade can retry later. An explicit Quit waits for
                    // a running restart so it cannot strand a stopped daemon.
                    if service_job::defer_exit(l_param != 0) { return 1; }
                    integrated::quit_menu(hwnd);
                    return 0;
                }
                _ => {}
            }

            let edit_id = id as i32;
            if matches!(
                edit_id,
                ID_EDIT_RELAY | ID_EDIT_NODE | ID_EDIT_TUNNEL | ID_EDIT_PORT | ID_EDIT_TOKEN
            ) {
                match code {
                    EN_SETFOCUS => {
                        UI.with(|c| {
                            if let Some(s) = c.borrow_mut().as_mut() {
                                s.focused_edit = Some(edit_id);
                            }
                        });
                        InvalidateRect(hwnd, null(), 0);
                    }
                    EN_KILLFOCUS => {
                        UI.with(|c| {
                            if let Some(s) = c.borrow_mut().as_mut() {
                                if s.focused_edit == Some(edit_id) {
                                    s.focused_edit = None;
                                }
                            }
                        });
                        InvalidateRect(hwnd, null(), 0);
                    }
                    EN_CHANGE => {
                        let changed = UI.with(|c| {
                            let mut b = c.borrow_mut();
                            if let Some(s) = b.as_mut() {
                                if !s.suppress_change && !s.dirty {
                                    s.dirty = true;
                                    return true;
                                }
                            }
                            false
                        });
                        if changed {
                            InvalidateRect(hwnd, null(), 0);
                        }
                    }
                    _ => {}
                }
            }
            0
        }
        WM_REVEAL_TRAY => {
            integrated::reveal(hwnd);
            0
        }
        WM_YIELD_TRAY => {
            integrated::yield_to_server(hwnd, w_param as u32);
            0
        }
        WM_SERVICE_EVENT => {
            service_job::poll(hwnd);
            0
        }
        WM_TIMER => {
            if w_param == TIMER_POLL_ID {
                if integrated::should_exit() && !service_job::working() {
                    DestroyWindow(hwnd);
                    return 0;
                }
                // Also drain if the posted wakeup was lost.
                refresh_runtime_state(hwnd);
                service_job::poll(hwnd);
            } else if w_param == TIMER_ANIM_ID {
                step_anim(hwnd);
            }
            0
        }
        WM_DPICHANGED => {
            let new_dpi = (w_param & 0xFFFF) as u32;
            let suggested = l_param as *const RECT;
            UI.with(|cell| {
                if let Some(st) = cell.borrow_mut().as_mut() {
                    st.dpi = new_dpi.max(96);
                    st.scale = st.dpi as f32 / 96.0;
                    st.fonts.destroy();
                    st.fonts = FontSet::create(st.scale);
                    if !suggested.is_null() {
                        let r = *suggested;
                        MoveWindow(hwnd, r.left, r.top, r.right - r.left, r.bottom - r.top, 1);
                    }
                    position_edit_controls(hwnd, st);
                }
            });
            InvalidateRect(hwnd, null(), 0);
            0
        }
        WM_APP_TRAY => {
            let evt = (l_param as usize) & 0xFFFF;
            if evt == WM_LBUTTONUP as usize || evt == WM_RBUTTONUP as usize {
                if let Some(dir) = UI.with(|c| c.borrow().as_ref().map(|s| s.state_dir.clone())) {
                    tray_menu::show(hwnd, &dir);
                }
            }
            0
        }
        WM_CLOSE => {
            ShowWindow(hwnd, SW_HIDE);
            0
        }
        WM_DESTROY => {
            KillTimer(hwnd, TIMER_POLL_ID);
            KillTimer(hwnd, TIMER_ANIM_ID);
            remove_tray_icon(hwnd);
            UI.with(|cell| {
                if let Some(mut st) = cell.borrow_mut().take() {
                    st.fonts.destroy();
                    st.backbuffer.destroy();
                    if !st.brush_input.is_null() {
                        DeleteObject(st.brush_input);
                    }
                    if !st.brush_input_disabled.is_null() {
                        DeleteObject(st.brush_input_disabled);
                    }
                }
            });
            PostQuitMessage(0);
            0
        }
        _ => DefWindowProcW(hwnd, msg, w_param, l_param),
    }
}

// Upgrade just our own hidden helper. Never close an editor, replace a different
// installation, or send a stop/restart command to a daemon.
unsafe fn replace_hidden_tray(hwnd: HWND) -> bool {
    let mut pid = 0;
    GetWindowThreadProcessId(hwnd, &mut pid);
    let expected = std::env::args().find_map(|a| a.strip_prefix("--replace-tray=")?.parse::<u32>().ok());
    if expected != Some(pid) || pid == 0 || IsWindowVisible(hwnd) != 0 { return false; }
    if running_server_pid(&crate::state_dirs::default_runtime_dir()) == Some(pid) {
        return false;
    }
    let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
    if process.is_null() { return false; }
    let mut buf = vec![0u16;32768];
    let mut len = buf.len() as u32;
    let ok = QueryFullProcessImageNameW(process, 0, buf.as_mut_ptr(), &mut len);
    CloseHandle(process);
    if ok == 0 { return false; }
    let path = String::from_utf16_lossy(&buf[..len as usize]).to_lowercase();
    let exe = self_exe_path().to_string_lossy().to_lowercase();
    if path != exe && !path.strip_prefix(&format!("{exe}.")).and_then(|s|s.strip_suffix(".old"))
        .is_some_and(|s|s.len()==12 && s.bytes().all(|b|b.is_ascii_hexdigit())) {
        return false;
    }
    SendMessageW(hwnd, WM_COMMAND, IDM_EXIT_KEEP as usize, 1) == 0
}

// Double-clicking the helper and opening it at login start the service.
// A client asking for the tray icon or the settings window only must
// leave a deliberately stopped service alone.
fn start_on_open<'a>(args: impl IntoIterator<Item = &'a str>) -> bool {
    let mut manual = true;
    for arg in args {
        match arg {
            "--auto-start" => return true,
            "--minimized" | "--tray" | "--show-settings" | "--page" => manual = false,
            _ => {}
        }
    }
    manual
}

#[test]
fn tray_launch_distinguishes_manual_start_from_a_client_request() {
    assert!(start_on_open([]));
    assert!(start_on_open(["--ui"]));
    assert!(start_on_open(["--minimized", "--auto-start"]));
    assert!(!start_on_open(["--minimized", "--replace-tray=112"]));
    assert!(!start_on_open(["--tray"]));
    assert!(!start_on_open(["--show-settings"]));
    assert!(!start_on_open(["--ui", "--page", "general"]));
}

/// Scope development windows and IPC to the same disposable profile as GPUI.
/// Never forward a menu command from a test to the installed tray.
#[cfg(debug_assertions)]
pub fn dev_profile() -> Option<(PathBuf, uuid::Uuid)> {
    let root = PathBuf::from(std::env::var_os("FUGUE_GPUI_DEV_DIR")?);
    let id = uuid::Uuid::parse_str(&std::env::var("FUGUE_GPUI_DEV_SERVER").ok()?).ok()?;
    root.is_absolute().then(|| (root.join("diagnostic-server"), id))
}

fn run(integrated: bool) {
    enable_per_monitor_dpi();

    let class_name = to_wide("FugueServerUIWindowClass");
    #[cfg(debug_assertions)]
    let class_name = match dev_profile() {
        Some((_, id)) => to_wide(&format!("FugueServerUIWindowClass-{id}")),
        None => class_name,
    };
    let title = to_wide("Fugue Server");
    let start_minimized = std::env::args().any(|a| a == "--minimized" || a == "--tray");
    let args: Vec<_> = std::env::args().skip(1).collect();
    let auto_start_srv = start_on_open(args.iter().map(String::as_str));
    let initial_page = std::env::args().skip_while(|a| a != "--page").nth(1);
    let open_settings = || launch_companion(&settings_arguments(initial_page.as_deref()));
    // The config moves out of %LOCALAPPDATA%\Fugue before this window reads or writes it.
    let layout = crate::state_dirs::StateLayout::resolve_current(None);
    #[cfg(debug_assertions)]
    let layout = dev_profile().map(|(dir, _)| crate::state_dirs::StateLayout::single(dir)).unwrap_or(layout);
    let _ = layout.prepare();
    let state_dir = layout.runtime_dir.clone();
    let config_dir = layout.persistent_dir.clone();
    unsafe {
        let existing = FindWindowW(class_name.as_ptr(), null());
        if integrated && !existing.is_null() {
            // A stopped menu or the previous generation may still be completing
            // a restart. It yields only after verifying our PID in its profile.
            PostMessageW(existing, WM_YIELD_TRAY, std::process::id() as usize, 0);
        } else if !integrated && existing.is_null() && auto_start_srv && start_minimized {
            // Another launch won the instance lock but may not have created
            // its window yet. Do not install a second icon.
            return;
        } else if !existing.is_null() && !(start_minimized && !auto_start_srv && replace_hidden_tray(existing)) {
            PostMessageW(existing, WM_REVEAL_TRAY, 0, 0);
            // A tray started before an upgrade may still show its old form.
            // Prefer the companion shipped with the executable the user opened.
            if !start_minimized && !open_settings() {
                SendMessageW(existing, WM_COMMAND, IDM_SHOW as usize, 0);
            }
            return;
        }

        let h_instance = GetModuleHandleW(null());
        let res_icon_id = 1usize as *const u16;
        let mut icon_large = LoadImageW(
            h_instance,
            res_icon_id,
            IMAGE_ICON,
            GetSystemMetrics(SM_CXICON).max(32),
            GetSystemMetrics(SM_CYICON).max(32),
            0,
        ) as HICON;
        if icon_large.is_null() {
            icon_large = LoadIconW(h_instance, res_icon_id);
        }
        if icon_large.is_null() {
            icon_large = LoadIconW(null_mut(), IDI_APPLICATION);
        }
        let mut icon_small = LoadImageW(
            h_instance,
            res_icon_id,
            IMAGE_ICON,
            GetSystemMetrics(SM_CXSMICON).max(16),
            GetSystemMetrics(SM_CYSMICON).max(16),
            0,
        ) as HICON;
        if icon_small.is_null() {
            icon_small = icon_large;
        }

        let bg_brush = CreateSolidBrush(C_BG.colorref());
        let brush_input = CreateSolidBrush(C_INPUT_BG.colorref());
        let brush_input_disabled = CreateSolidBrush(C_INPUT_DISABLED_BG.colorref());

        UI.with(|cell| {
            *cell.borrow_mut() = Some(UiState {
                service_job: None,
                state_dir,
                config_dir,
                dpi: 96,
                scale: 1.0,
                icon_large,
                icon_small,
                fonts: FontSet::create(1.0),
                brush_input,
                brush_input_disabled,
                backbuffer: BackBuffer::empty(),
                relay_enabled: false,
                allow_lan: true,
                auto_start: false,
                dirty: false,
                suppress_change: false,
                anim_relay: 0.0,
                anim_lan: 1.0,
                anim_autostart: 0.0,
                anim_active: false,
                hovered: None,
                pressed: None,
                focused_edit: None,
                tracking_mouse: false,
                runtime: ServerRuntimeInfo::default(),
                relay_url_display: String::new(),
                direct_url_display: String::new(),
                toast: None,
            });
        });

        let wc = WNDCLASSEXW {
            cb_size: std::mem::size_of::<WNDCLASSEXW>() as u32,
            style: 0,
            lpfn_wnd_proc: wnd_proc,
            cb_cls_extra: 0,
            cb_wnd_extra: 0,
            h_instance,
            h_icon: icon_large,
            h_cursor: LoadCursorW(null_mut(), IDC_ARROW),
            hbr_background: bg_brush,
            lpsz_menu_name: null(),
            lpsz_class_name: class_name.as_ptr(),
            h_icon_sm: icon_small,
        };
        if RegisterClassExW(&wc) == 0 {
            DeleteObject(bg_brush);
            return;
        }

        let style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX | WS_CLIPCHILDREN;
        let mut rect = RECT {
            left: 0,
            top: 0,
            right: LOGICAL_W as i32,
            bottom: LOGICAL_H as i32,
        };
        AdjustWindowRectEx(&mut rect, style, 0, 0);
        let init_w = rect.right - rect.left;
        let init_h = rect.bottom - rect.top;

        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            title.as_ptr(),
            style,
            0,
            0,
            init_w,
            init_h,
            null_mut(),
            null_mut(),
            h_instance,
            null_mut(),
        );
        if hwnd.is_null() {
            return;
        }

        // Resize to exact DPI-scaled client size and center on screen
        let dpi = get_window_dpi(hwnd);
        let scale = dpi as f32 / 96.0;
        let mut dpi_rect = RECT {
            left: 0,
            top: 0,
            right: (LOGICAL_W * scale).round() as i32,
            bottom: (LOGICAL_H * scale).round() as i32,
        };
        adjust_rect_for_dpi(&mut dpi_rect, style, dpi);
        let win_w = dpi_rect.right - dpi_rect.left;
        let win_h = dpi_rect.bottom - dpi_rect.top;
        let screen_w = GetSystemMetrics(SM_CXSCREEN);
        let screen_h = GetSystemMetrics(SM_CYSCREEN);
        let x = ((screen_w - win_w) / 2).max(20);
        let y = ((screen_h - win_h) / 2).max(20);
        MoveWindow(hwnd, x, y, win_w, win_h, 0);

        ShowWindow(hwnd, if start_minimized || open_settings() { SW_HIDE } else { SW_SHOW });
        UpdateWindow(hwnd);

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, null_mut(), 0, 0) > 0 {
            if IsDialogMessageW(hwnd, &mut msg) == 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    }
}
