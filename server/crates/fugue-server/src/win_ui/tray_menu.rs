//! Windows counterpart of HelperAppDelegate's status menu. Use the daemon's pairing
//! decision, including the *effective* port and token. Never serialize the URL into a label.
use super::*;
use serde_json::Value;

const PAIR: u32 = 2010;
const SETUP_RELAY: u32 = 2015;
const OPEN: u32 = 2011;
const COPY: u32 = 2012;
const ALLOW: u32 = 2013;
const MF_GRAYED: u32 = 1;
const MF_OWNERDRAW: u32 = 0x100;
pub(super) const WM_DRAWITEM: u32 = 0x002b;
pub(super) const WM_MEASUREITEM: u32 = 0x002c;
const ODT_MENU: u32 = 1;

#[repr(C)]
struct MeasureItem {
    kind: u32,
    control: u32,
    id: u32,
    width: u32,
    height: u32,
    data: usize,
}
#[repr(C)]
struct DrawItem {
    kind: u32,
    control: u32,
    id: u32,
    action: u32,
    state: u32,
    window: HWND,
    dc: HDC,
    rect: RECT,
    data: usize,
}

#[link(name = "user32")]
extern "system" {
    fn GetSysColor(index: i32) -> u32;
    fn GetSysColorBrush(index: i32) -> HBRUSH;
    fn FillRect(dc: HDC, rect: *const RECT, brush: HBRUSH) -> i32;
}

// MobilePairingMenuRow places its title and caption beside the code. Keep
// whole modules on low-DPI monitors, even if that needs a wider menu.
struct PairingRow {
    code: BackBuffer,
    dpi: u32,
    zh: bool,
    via_relay: bool,
}

impl PairingRow {
    fn px(&self, points: u32) -> i32 {
        ((points * self.dpi + 48) / 96) as i32
    }

    unsafe fn draw(&self, d: &DrawItem) -> bool {
        const ODS_SELECTED: u32 = 1;
        const DT_WORDBREAK: u32 = 0x10;
        let selected = d.state & ODS_SELECTED != 0;
        let (bg, fg) = if selected { (13, 14) } else { (4, 7) }; // highlight / menu
        FillRect(d.dc, &d.rect, GetSysColorBrush(bg));
        let x = d.rect.left + self.px(14);
        let y = (d.rect.top + d.rect.bottom - self.code.height) / 2;
        if BitBlt(
            d.dc,
            x,
            y,
            self.code.width,
            self.code.height,
            self.code.hdc,
            0,
            0,
            SRCCOPY,
        ) == 0
        {
            return false;
        }
        let title = if self.zh {
            "配对移动端"
        } else {
            "Pair Mobile Device"
        };
        let caption = match (self.zh, self.via_relay) {
            (true, true) => "用手机扫码（经中继访问）",
            (true, false) => "用同一网络下的手机扫码",
            (false, true) => "Scan with your phone (through the relay)",
            (false, false) => "Scan with a phone on the same network",
        };
        let face = to_wide(if self.zh {
            "Microsoft YaHei UI"
        } else {
            "Segoe UI"
        });
        let top = (d.rect.top + d.rect.bottom - self.px(if self.zh { 36 } else { 48 })) / 2;
        let old_mode = SetBkMode(d.dc, TRANSPARENT);
        let old_color = SetTextColor(d.dc, GetSysColor(fg));
        for (label, size, weight, offset) in [(title, 13, 600, 0), (caption, 12, 400, 20)] {
            let mut rect = RECT {
                left: x + self.code.width + self.px(10),
                right: d.rect.right - self.px(12),
                top: top + self.px(offset),
                bottom: d.rect.bottom,
            };
            let font = CreateFontW(
                -self.px(size),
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
            );
            let old = SelectObject(d.dc, font);
            DrawTextW(
                d.dc,
                to_wide(label).as_ptr(),
                -1,
                &mut rect,
                DT_NOPREFIX | DT_WORDBREAK,
            );
            if !old.is_null() {
                SelectObject(d.dc, old);
            }
            DeleteObject(font);
        }
        SetTextColor(d.dc, old_color);
        SetBkMode(d.dc, old_mode);
        true
    }
}

thread_local! {
    // Only the popup on this UI thread can reference the DIB. Don't treat
    // itemData on arbitrary incoming messages as a pointer.
    static PAIRING_ROW: RefCell<Option<PairingRow>> = const { RefCell::new(None) };
}

// MF_BITMAP tiles the trailing columns on Windows 11 when the other rows
// make the popup wider than the code. Always blit the original square once.
pub(super) unsafe fn draw_item(msg: u32, param: isize) -> bool {
    if param == 0 {
        return false;
    }
    PAIRING_ROW.with(|slot| {
        let current = slot.borrow();
        let Some(row) = current.as_ref() else {
            return false;
        };
        match msg {
            WM_MEASUREITEM => {
                let m = &mut *(param as *mut MeasureItem);
                if m.kind != ODT_MENU || m.id != PAIR {
                    return false;
                }
                m.width = (row.code.width + row.px(202)) as u32;
                m.height = (row.code.height.max(row.px(66)) + row.px(12)) as u32;
                true
            }
            WM_DRAWITEM => {
                let d = &*(param as *const DrawItem);
                if d.kind != ODT_MENU || d.id != PAIR {
                    return false;
                }
                row.draw(d)
            }
            _ => false,
        }
    })
}

const MF_CHECKED: u32 = 8;
const TPM_RETURNCMD: u32 = 0x100;

#[link(name = "kernel32")]
extern "system" {
    fn GetUserDefaultUILanguage() -> u16;
}

// Use the same localized status in Explorer's tooltip and in the menu.
// Match HelperAppDelegate even when the runtime snapshot has no version yet.
pub(super) fn status(zh: bool, running: bool) -> &'static str {
    match (zh, running) {
        (false, true) => "Fugue Server is running",
        (false, false) => "Fugue Server is stopped",
        (true, true) => "Fugue Server 正在运行",
        (true, false) => "Fugue Server 已停止",
    }
}

pub(super) fn chinese() -> bool {
    let prefs = std::env::var_os("APPDATA")
        .map(PathBuf::from)
        .and_then(|dir| std::fs::read(dir.join("Fugue/gpui-prefs.json")).ok())
        .and_then(|data| serde_json::from_slice::<Value>(&data).ok());
    match prefs.as_ref().and_then(|p| p["language"].as_str()) {
        Some("SimplifiedChinese") => true,
        Some("English") => false,
        _ => unsafe { GetUserDefaultUILanguage() & 0x3ff == 4 },
    }
}

pub(super) fn snapshot(dir: &Path, pid: Option<u32>) -> Option<Value> {
    let pid = pid?;
    let data = std::fs::read(dir.join("server-info.json")).ok()?;
    let v: Value = serde_json::from_slice(&data).ok()?;
    (v["server_pid"].as_u64() == Some(pid.into())).then_some(v)
}

fn web_url(value: &Value) -> Option<&str> {
    let url = value.as_str()?.trim();
    let uri = url.parse::<axum::http::Uri>().ok()?;
    (matches!(uri.scheme_str(), Some("http" | "https"))
        && uri.host().is_some()
        && !url.contains(['\\', '"'])
        && !uri.authority()?.as_str().contains('@'))
    .then_some(url)
}

fn pending_relay(info: &Value) -> Option<&str> {
    info["mobile_pairing"]["relay_state"]
        .as_str()
        .or_else(|| info["relay_state"].as_str())
        .map(str::trim)
        .filter(|s| !matches!(*s, "" | "off" | "connected" | "disconnected"))
}

fn can_allow_lan(info: &Value) -> bool {
    let pairing = &info["mobile_pairing"];
    pairing["reason"] == "loopback_only" && pairing["lan_locked"] != true
}

fn mobile_url(info: &Value) -> Option<&str> {
    let p = &info["mobile_pairing"];
    match p["via"].as_str()? {
        "relay" | "lan" => web_url(&p["url"]),
        _ => None,
    }
}

// HelperAppDelegate opens Mobile Web locally. Only the QR code and
// Copy URL use the reachable address advertised to a phone.
fn link_for(info: &Value, action: u32) -> Option<String> {
    match action {
        COPY => mobile_url(info).map(str::to_owned),
        OPEN => {
            let url = web_url(&info["mobile_url"])?;
            // Also handle a tray upgrade ahead of an older server.
            for (wildcard, local) in [
                ("http://0.0.0.0:", "http://127.0.0.1:"),
                ("http://[::]:", "http://[::1]:"),
            ] {
                if let Some(rest) = url.strip_prefix(wildcard) {
                    return Some(format!("{local}{rest}"));
                }
            }
            Some(url.to_owned())
        }
        _ => None,
    }
}

fn same_instance(shown: &Value, fresh: &Value) -> bool {
    shown["server_pid"].is_u64()
        && shown["server_pid"] == fresh["server_pid"]
        && shown["started_at_ms"] == fresh["started_at_ms"]
}

fn current_link(shown: &Value, fresh: &Value, action: u32) -> Option<String> {
    if !same_instance(shown, fresh) {
        return None;
    }
    let url = link_for(shown, action)?;
    (link_for(fresh, action).as_ref() == Some(&url)).then_some(url)
}

fn qr_pixels(url: &str, dpi: u32) -> Option<(i32, Vec<u32>)> {
    let code = qrcode::QrCode::new(url.as_bytes()).ok()?;
    let modules = code.width() + 8;
    let scale = ((66 * dpi.clamp(96, 384) as usize / 96) / modules).max(2);
    let side = modules * scale;
    let mut pixels = vec![0xffff_ffff; side * side];
    for y in 0..code.width() {
        for x in 0..code.width() {
            if code[(x, y)] == qrcode::Color::Dark {
                let start = ((y + 4) * side + x + 4) * scale;
                for dy in 0..scale {
                    pixels[start + dy * side..start + dy * side + scale].fill(0xff00_0000);
                }
            }
        }
    }
    Some((side as i32, pixels))
}

pub(super) unsafe fn show(hwnd: HWND, dir: &Path) {
    let pid = running_server_pid(dir);
    let info = snapshot(dir, pid).unwrap_or(Value::Null);
    let id = choose(hwnd, pid, &info);
    dispatch(hwnd, dir, pid, &info, id);
}

fn disabled(id: u32, working: bool) -> bool {
    id == 0 || (working && matches!(id, IDM_START | IDM_RESTART | IDM_STOP))
}

#[test]
fn a_pending_service_operation_only_disables_service_commands() {
    for id in [IDM_START, IDM_RESTART, IDM_STOP] {
        assert!(disabled(id, true));
        assert!(!disabled(id, false));
    }
    for id in [IDM_SHOW, IDM_OPEN_APP, IDM_OPEN_AGENTS, IDM_AUTOSTART, IDM_LOG, IDM_EXIT_KEEP, PAIR] {
        assert!(!disabled(id, true));
    }
}

unsafe fn choose(hwnd: HWND, pid: Option<u32>, info: &Value) -> u32 {
    let menu = CreatePopupMenu();
    if menu.is_null() {
        return 0;
    }
    let zh = chinese();
    let tr = |en: &'static str, cn: &'static str| if zh { cn } else { en };
    let working = service_job::working();
    let add = |id: u32, label: &str| {
        let flags = if disabled(id, working) {
            MF_GRAYED
        } else if id == IDM_AUTOSTART && autostart_enabled() {
            MF_CHECKED
        } else {
            MF_STRING
        };
        let w = to_wide(&label.replace('&', "&&"));
        AppendMenuW(menu, flags, id as usize, w.as_ptr());
    };
    let divider = || {
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
    };
    let companion = settings_companion(&self_exe_path()).is_some_and(|p| p.is_file());
    let prior = PAIRING_ROW.take();
    if pid.is_some() {
        let version = info["version"]
            .as_str()
            .filter(|v| !v.is_empty())
            .map(|v| format!(" · v{v}"))
            .unwrap_or_default();
        add(0, &format!("{}{version}", status(zh, true)));
        divider();
        add(IDM_RESTART, tr("Restart Server…", "重新启动服务…"));
        add(IDM_STOP, tr("Stop Server…", "停止服务…"));
    } else {
        add(0, status(zh, false));
        divider();
        add(IDM_START, tr("Start Server", "启动服务"));
    }
    divider();
    let mobile = mobile_url(info);
    let open_url = link_for(info, OPEN);
    let pairing = &info["mobile_pairing"];
    if let Some(url) = mobile {
        let dpi = get_window_dpi(hwnd).clamp(96, 384);
        if let Some((side, pixels)) = qr_pixels(url, dpi) {
            let mut bitmap = BackBuffer::empty();
            if bitmap.ensure(null_mut(), side, side) {
                std::ptr::copy_nonoverlapping(
                    pixels.as_ptr(),
                    bitmap.bits.cast::<u32>(),
                    pixels.len(),
                );
                if AppendMenuW(menu, MF_OWNERDRAW, PAIR as usize, null()) != 0 {
                    PAIRING_ROW.set(Some(PairingRow {
                        code: bitmap,
                        dpi,
                        zh,
                        via_relay: pairing["via"] == "relay",
                    }));
                } else {
                    bitmap.destroy();
                }
            }
        }
        if PAIRING_ROW.with(|row| row.borrow().is_none()) {
            add(PAIR, tr("Pair Mobile Device", "配对移动端"));
        }
        if open_url.is_some() {
            add(OPEN, tr("Open", "打开"));
        }
        add(COPY, tr("Copy URL", "复制链接"));
    } else if pid.is_some() {
        add(PAIR, tr("Pair Mobile Device", "配对移动端"));
        add(
            0,
            match pairing["reason"].as_str() {
                Some("loopback_only") => tr(
                    "Phones cannot reach this PC on 127.0.0.1.",
                    "仅监听 127.0.0.1，手机无法访问本机。",
                ),
                Some("no_lan_address") => tr(
                    "No LAN address. Join a network or set up a relay.",
                    "本机没有局域网地址，请连接网络或配置中继。",
                ),
                Some("no_listener") => tr(
                    "Web port disabled. Phones cannot pair.",
                    "Fugue Server 未开启网页端口，手机无法配对。",
                ),
                _ => tr("Waiting for server info…", "正在等待服务信息…"),
            },
        );
        if pairing["reason"] == "loopback_only" {
            if let Some(state) = pending_relay(info) {
                add(0, &format!("{} · {state}", tr("Relay", "中继")));
            }
            if can_allow_lan(info) {
                add(ALLOW, tr("Allow LAN", "允许局域网"));
            } else {
                add(
                    0,
                    tr(
                        "LAN access is fixed by startup options",
                        "局域网访问由启动参数指定",
                    ),
                );
            }
        }
        add(SETUP_RELAY, tr("Set Up Relay…", "设置中继…"));
        if open_url.is_some() {
            add(OPEN, tr("Open", "打开"));
        }
    } else {
        add(
            0,
            tr(
                "Start Fugue Server to enable Mobile Web",
                "启动 Fugue Server 后可使用移动端 Web",
            ),
        );
    }
    if info["feishu_enabled"] == true {
        let bot = info["feishu_bot_name"]
            .as_str()
            .filter(|n| !n.is_empty())
            .map(|s| format!(" ({s})"))
            .unwrap_or_default();
        add(
            0,
            &format!(
                "{} · {}{bot}",
                tr("Feishu", "飞书"),
                info["feishu_state"].as_str().unwrap_or_default()
            ),
        );
    }
    divider();
    add(IDM_SHOW, tr("Settings…", "设置…"));
    if companion {
        add(IDM_OPEN_APP, tr("Open Fugue", "打开 Fugue"));
        if agents_companion(&self_exe_path()).is_some_and(|p| p.is_file()) {
            add(IDM_OPEN_AGENTS, tr("Open Fugue Agents", "打开 Fugue Agents"));
        }
    }
    if pid.is_some() {
        add(IDM_LOG, tr("Show Server Log", "查看 Server 日志"));
    }
    divider();
    add(IDM_AUTOSTART, tr("Open at Login", "登录时启动"));
    add(IDM_EXIT_KEEP, tr("Quit", "退出"));
    let mut pt = POINT { x: 0, y: 0 };
    GetCursorPos(&mut pt);
    #[cfg(test)]
    {
        pt = POINT { x: 640, y: 800 };
    }
    SetForegroundWindow(hwnd);
    let id = TrackPopupMenu(
        menu,
        TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_RETURNCMD,
        pt.x,
        pt.y,
        0,
        hwnd,
        null(),
    ) as u32;
    DestroyMenu(menu);
    if let Some(mut row) = PAIRING_ROW.replace(prior) {
        row.code.destroy();
    }
    id
}

unsafe fn dispatch(hwnd: HWND, dir: &Path, pid: Option<u32>, info: &Value, id: u32) {
    let current = || snapshot(dir, running_server_pid(dir)).unwrap_or(Value::Null);
    match id {
        0 => (),
        IDM_START | IDM_STOP | IDM_RESTART if running_server_pid(dir) != pid => show_settings(hwnd),
        IDM_START | IDM_STOP | IDM_RESTART => service_job::begin_for(hwnd, id, pid, None),
        PAIR | SETUP_RELAY => {
            let page = if id == PAIR {
                "--pair-mobile"
            } else {
                "--setup-relay"
            };
            if !launch_companion(&["--server-settings", page]) {
                show_settings(hwnd);
            }
        }
        COPY | OPEN => {
            if let Some(link) = current_link(info, &current(), id) {
                let url = link.as_str();
                if id == COPY {
                    copy_text_to_clipboard(hwnd, url);
                } else {
                    ShellExecuteW(
                        hwnd,
                        to_wide("open").as_ptr(),
                        to_wide(url).as_ptr(),
                        null(),
                        null(),
                        SW_SHOW,
                    );
                }
            } else {
                show_settings(hwnd);
            }
        }
        ALLOW => {
            let fresh = current();
            if !same_instance(info, &fresh) || !can_allow_lan(info) || !can_allow_lan(&fresh) {
                return show_settings(hwnd);
            }
            if let Some(pid) = pid {
                if let Err(err) = request(
                    pid,
                    "server.set_config",
                    serde_json::json!({"allow_lan":true}),
                ) {
                    MessageBoxW(
                        hwnd,
                        to_wide(&err).as_ptr(),
                        to_wide("Fugue Server").as_ptr(),
                        MB_ICONWARNING,
                    );
                }
            }
        }
        _ => {
            SendMessageW(hwnd, WM_COMMAND, id as usize, 0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn tray_status_matches_the_helper_in_both_languages() {
        let catalog = include_str!("../../../../../Sources/FugueServerSettingsKit/Localization/ServerSettingsStrings.swift");
        for running in [true, false] {
            let en = status(false, running);
            let zh = status(true, running);
            assert_eq!(
                en,
                if running {
                    "Fugue Server is running"
                } else {
                    "Fugue Server is stopped"
                }
            );
            assert!(catalog.contains(&format!(r#""{en}": "{zh}""#)));
        }
    }

    #[test]
    fn relay_caption_matches_the_helper_with_older_server_snapshots() {
        let mut info = json!({"relay_state": " connecting ", "mobile_pairing": {}});
        assert_eq!(pending_relay(&info), Some("connecting"));
        for state in ["", "disconnected", "off", " connected "] {
            info["mobile_pairing"]["relay_state"] = json!(state);
            assert_eq!(pending_relay(&info), None);
        }
        info["mobile_pairing"]["relay_state"] = json!("retrying");
        assert_eq!(pending_relay(&info), Some("retrying"));
    }

    #[link(name = "user32")]
    extern "system" {
        fn EndMenu() -> i32;
    }

    thread_local! {
        static PAINTED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    }

    // Exercise the real popup with a dummy URL. Never dispatch the returned
    // command or read a user's connection settings, even if a row is clicked.
    #[test]
    #[ignore = "interactive Windows tray inspection"]
    fn preview_pairing_menu() {
        let info = json!({
            "version": "0.1.0",
            "mobile_url":"http://127.0.0.1:17777/mobile?token=fixture-only",
            "mobile_pairing": {"via":"lan","url":"https://example.org/mobile?token=fixture-only"},
            "feishu_enabled": true, "feishu_state":"connected","feishu_bot_name":"Demo"
        });
        unsafe {
            enable_per_monitor_dpi();
            unsafe extern "system" fn preview(hwnd: HWND, msg: u32, w: usize, l: isize) -> isize {
                if msg == WM_TIMER {
                    KillTimer(hwnd, w);
                    EndMenu();
                    return 0;
                }
                if draw_item(msg, l) {
                    if msg == WM_DRAWITEM {
                        PAINTED.set(true);
                    }
                    return 1;
                }
                DefWindowProcW(hwnd, msg, w, l)
            }
            let name = to_wide("FugueTrayFixture");
            let class = WNDCLASSEXW {
                cb_size: std::mem::size_of::<WNDCLASSEXW>() as u32,
                style: 0,
                lpfn_wnd_proc: preview,
                cb_cls_extra: 0,
                cb_wnd_extra: 0,
                h_instance: GetModuleHandleW(null()),
                h_icon: null_mut(),
                h_cursor: null_mut(),
                hbr_background: 6usize as HBRUSH,
                lpsz_menu_name: null(),
                lpsz_class_name: name.as_ptr(),
                h_icon_sm: null_mut(),
            };
            assert_ne!(RegisterClassExW(&class), 0);
            let hwnd = CreateWindowExW(
                0,
                name.as_ptr(),
                to_wide("Fugue Tray Preview").as_ptr(),
                WS_CAPTION | WS_SYSMENU,
                580,
                310,
                440,
                320,
                null_mut(),
                null_mut(),
                GetModuleHandleW(null()),
                null_mut(),
            );
            assert!(!hwnd.is_null());
            // Use the fixture HWND alone. Removing its icon simulates an
            // Explorer restart without disturbing the installed helper.
            let icon = LoadIconW(null_mut(), IDI_APPLICATION);
            assert!(add_or_update_tray(hwnd, icon, status(false, false), false));
            assert!(add_or_update_tray(hwnd, icon, status(true, true), true));
            assert!(remove_tray_icon(hwnd));
            assert!(add_or_update_tray(hwnd, icon, status(false, true), true));
            assert!(remove_tray_icon(hwnd));
            ShowWindow(hwnd, SW_SHOW);
            UpdateWindow(hwnd);
            PAINTED.set(false);
            assert_ne!(SetTimer(hwnd, 1, 850, null()), 0);
            let _ = choose(hwnd, Some(123), &info);
            DestroyWindow(hwnd);
            assert!(PAINTED.get(), "Windows did not paint the pairing row");
            assert!(PAIRING_ROW.with(|slot| slot.borrow().is_none()));
        }
    }

    #[test]
    fn uses_only_reachable_web_pairing_and_never_a_local_fallback_for_qr() {
        for url in [
            "file:///settings",
            "javascript:alert(1)",
            "https://user@host/mobile",
            "",
        ] {
            assert!(web_url(&json!(url)).is_none());
        }
        let mut v = json!({"mobile_url":"http://localhost/mobile","mobile_pairing":{"via":"none","reason":"loopback_only"}});
        assert_eq!(mobile_url(&v), None);
        assert!(can_allow_lan(&v));
        v["mobile_pairing"]["lan_locked"] = json!(true);
        assert!(!can_allow_lan(&v));
        for via in ["lan", "relay"] {
            v["mobile_pairing"] = json!({"url":"https://example.org/mobile?token=demo","via":via});
            assert_eq!(
                mobile_url(&v),
                Some("https://example.org/mobile?token=demo")
            );
        }
    }
    #[test]
    fn open_and_copy_follow_different_addresses_and_recheck_each_action() {
        let mut shown = json!({
            "server_pid": 123, "started_at_ms": 1,
            "mobile_url": "http://0.0.0.0:33952/mobile?token=demo%2B",
            "mobile_pairing":{"via":"relay", "url":"https://example.org/mobile?token=demo%2B"}
        });
        let local = "http://127.0.0.1:33952/mobile?token=demo%2B";
        let phone = "https://example.org/mobile?token=demo%2B";
        assert_eq!(current_link(&shown, &shown, OPEN).as_deref(), Some(local));
        assert_eq!(current_link(&shown, &shown, COPY).as_deref(), Some(phone));
        let mut fresh = shown.clone();
        fresh["mobile_pairing"] = json!({"reason":"loopback_only"});
        assert_eq!(current_link(&shown, &fresh, OPEN).as_deref(), Some(local));
        assert_eq!(current_link(&shown, &fresh, COPY), None);
        fresh = shown.clone();
        fresh["mobile_url"] = Value::Null;
        assert_eq!(current_link(&shown, &fresh, OPEN), None);
        assert_eq!(current_link(&shown, &fresh, COPY).as_deref(), Some(phone));
        fresh = shown.clone();
        fresh["started_at_ms"] = json!(2);
        for action in [COPY, OPEN] {
            assert_eq!(current_link(&shown, &fresh, action), None);
            assert_eq!(current_link(&shown, &Value::Null, action), None);
        }
        shown["mobile_url"] = json!("http://[::]:17777/mobile");
        assert_eq!(
            link_for(&shown, OPEN).as_deref(),
            Some("http://[::1]:17777/mobile")
        );
    }
    #[test]
    fn pairing_qr_has_a_four_module_quiet_zone_at_multiple_dpis() {
        for dpi in [96, 120, 144, 168, 192, 288, 384] {
            let url = "https://example.org/mobile";
            let (side, pixels) = qr_pixels(url, dpi).unwrap();
            let side = side as usize;
            let scale = side / (qrcode::QrCode::new(url).unwrap().width() + 8);
            assert!(scale >= 2);
            assert!(side <= (66 * dpi / 96) as usize || scale == 2);
            assert!(pixels[..side * 4 * scale].iter().all(|p| *p == u32::MAX));
            assert_eq!(pixels[(side + 1) * scale * 4], 0xff00_0000);
        }
    }
}
