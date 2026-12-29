//! One optional global visibility shortcut per process. RegisterHotKey only
//! delivers the requested chord. No keyboard hook or background key capture.
use super::*;
#[cfg(windows)]
use windows_sys::Win32::UI::{Input::KeyboardAndMouse::*, WindowsAndMessaging::*};

#[derive(Default)]
struct Visibility {
    registered: Option<Registration>,
    last: Option<gpui::AnyWindowHandle>,
    #[cfg(windows)]
    hidden: Vec<gpui::AnyWindowHandle>,
}
impl gpui::Global for Visibility {}
struct Registration {
    key: String,
    events: mpsc::Receiver<()>,
    #[cfg(windows)]
    thread: u32,
}

#[cfg(windows)]
impl Drop for Registration {
    fn drop(&mut self) {
        unsafe {
            PostThreadMessageW(self.thread, WM_QUIT, 0, 0);
        }
    }
}

#[cfg(windows)]
fn virtual_key(key: &str) -> Option<u32> {
    Some(match key {
        "enter" => VK_RETURN.into(),
        "tab" => VK_TAB.into(),
        "space" => VK_SPACE.into(),
        "backspace" => VK_BACK.into(),
        "left" => VK_LEFT.into(),
        "right" => VK_RIGHT.into(),
        "down" => VK_DOWN.into(),
        "up" => VK_UP.into(),
        "home" => VK_HOME.into(),
        "end" => VK_END.into(),
        "delete" => VK_DELETE.into(),
        "insert" => VK_INSERT.into(),
        "pageup" => VK_PRIOR.into(),
        "pagedown" => VK_NEXT.into(),
        k if k.starts_with('f') && k.len() > 1 => {
            let n = k[1..]
                .parse::<u32>()
                .ok()
                .filter(|n| (1..=24).contains(n))?;
            VK_F1 as u32 + n - 1
        }
        k if k.len() == 1 => {
            let code = unsafe { VkKeyScanW(k.as_bytes()[0] as u16) };
            if code == -1 {
                return None;
            }
            (code & 255) as u32
        }
        _ => return None,
    })
}

#[cfg(windows)]
fn register(key: &str) -> Result<Registration, &'static str> {
    let invalid = "That shortcut is unavailable. Try another combination.";
    let ks = gpui::Keystroke::parse(key).map_err(|_| invalid)?;
    if !(ks.modifiers.control || ks.modifiers.alt || ks.modifiers.platform) {
        return Err(invalid);
    }
    let vk = virtual_key(&ks.key).ok_or(invalid)?;
    let mut flags = MOD_NOREPEAT;
    if ks.modifiers.control {
        flags |= MOD_CONTROL;
    }
    if ks.modifiers.shift {
        flags |= MOD_SHIFT;
    }
    if ks.modifiers.alt {
        flags |= MOD_ALT;
    }
    if ks.modifiers.platform {
        flags |= MOD_WIN;
    }
    let (ack, ready) = mpsc::channel();
    let (tx, events) = mpsc::channel();
    std::thread::Builder::new()
        .name("fugue-visibility".into())
        .spawn(move || unsafe {
            let hwnd = std::ptr::null_mut();
            if RegisterHotKey(hwnd, 1, flags, vk) == 0 {
                return;
            }
            let mut msg: MSG = std::mem::zeroed();
            PeekMessageW(&mut msg, hwnd, 0, 0, PM_NOREMOVE);
            if ack
                .send(windows_sys::Win32::System::Threading::GetCurrentThreadId())
                .is_ok()
            {
                while GetMessageW(&mut msg, hwnd, 0, 0) > 0 {
                    if msg.message == WM_HOTKEY && tx.send(()).is_err() {
                        break;
                    }
                }
            }
            UnregisterHotKey(hwnd, 1);
        })
        .map_err(|_| invalid)?;
    let thread = ready.recv().map_err(|_| invalid)?;
    Ok(Registration {
        key: key.to_owned(),
        thread,
        events,
    })
}

pub(super) fn sync(
    bindings: &crate::shortcuts::Bindings,
    cx: &mut gpui::App,
) -> Result<(), &'static str> {
    let key = bindings.first(crate::shortcuts::ACTIONS[0]);
    if cx.try_global::<Visibility>().is_none() {
        cx.set_global(Visibility::default());
    }
    let state = cx.global_mut::<Visibility>();
    if state.registered.as_ref().map_or("", |r| r.key.as_str()) == key {
        return Ok(());
    }
    if key.is_empty() {
        state.registered = None;
        return Ok(());
    }
    if cfg!(feature = "visual-tests") {
        return Err("Global shortcuts are disabled in visual tests.");
    }
    #[cfg(windows)]
    {
        state.registered = Some(register(key)?);
        Ok(())
    }
    #[cfg(not(windows))]
    {
        Err("Global shortcuts require Windows.")
    }
}

pub(super) fn poll(cx: &mut gpui::App) {
    let Some(state) = cx.try_global::<Visibility>() else {
        return;
    };
    if !state
        .registered
        .as_ref()
        .is_some_and(|r| r.events.try_recv().is_ok())
    {
        return;
    }
    let last = state.last;
    if quit_alert::bring_forward(cx) {return;}
    cx.defer(move |cx| {
        let windows = application_windows(cx);
        if let Some(handle) = cx.active_window()
            .filter(|id| windows.contains(id))
            .or_else(|| last.filter(|id| windows.contains(id)))
            .or_else(|| {
                cx.windows()
                    .into_iter()
                    .find(|id| id.downcast::<FugueWorkspace>().is_some())
            })
        {
            let _ = handle.update(cx, |_, window, cx| toggle(window, cx));
        } else {
            desktop::dispatch(TrayAction::ShowWindow, cx);
        }
    });
}

// Keep the background tray proxy, non-activating preview panels and
// transient tips out of the application visibility cycle.
fn application_windows(cx: &gpui::App) -> Vec<gpui::AnyWindowHandle> {
    window_menu::windows(cx).chain(cx.windows().into_iter().filter(|id| {
        id.downcast::<deck::Agents>().is_some() || id.downcast::<path_browser::Panel>().is_some()
    })).collect()
}

pub(super) fn remember(window: &Window, cx: &mut gpui::App) {
    if workspace_active(window) && cx.try_global::<Visibility>().is_some() {
        cx.global_mut::<Visibility>().last = Some(window.window_handle());
    }
}

pub(super) fn toggle(window: &Window, cx: &mut gpui::App) {
    #[cfg(windows)]
    set_visibility(window, cx, None);
    #[cfg(not(windows))]
    if window.is_window_active() {
        window.minimize_window();
    } else {
        window.activate_window();
    }
}

pub(super) fn show(window: &Window, cx: &mut gpui::App) {
    #[cfg(windows)]
    set_visibility(window, cx, Some(true));
    #[cfg(not(windows))]
    window.activate_window();
}

#[cfg(windows)]
fn live_hwnd(view: gpui::AnyWindowHandle, cx: &mut gpui::AsyncApp) -> Option<isize> {
    view.update(cx, |_, w, _| crate::app_icon::native::hwnd(w)).ok().flatten()
}

#[cfg(windows)]
fn restore_peers(front: gpui::AnyWindowHandle, cx: &mut gpui::AsyncApp) {
    let Ok(peers) = cx.update(|cx| {
        let state = cx.global_mut::<Visibility>();
        std::mem::take(&mut state.hidden)
    }) else { return };
    for peer in peers.into_iter().filter(|id| *id != front) {
        let Some(hwnd) = live_hwnd(peer, cx) else { continue };
        if terminal_window_visible(hwnd) { continue; }
        // Only the intended front window should receive keyboard focus
        // and send a terminal focus-in report.
        unsafe {
            let command = if IsIconic(hwnd as _) != 0 { SW_SHOWNOACTIVATE } else { SW_SHOWNA };
            ShowWindow(hwnd as _, command);
        }
        let _ = peer.update(cx, |_, win, _| win.refresh());
    }
}

#[cfg(windows)]
pub(super) fn set_visibility(window: &Window, cx: &mut gpui::App, visible: Option<bool>) {
    // ShowWindow synchronously sends activation messages. Release GPUI's
    // window borrow first, and revalidate the handle after the deferred call.
    let view = window.window_handle();
    let tray = desktop::tray(cx).is_some_and(|tray| tray.is_visible());
    if cx.try_global::<Visibility>().is_none() {
        cx.set_global(Visibility::default());
    }
    cx.spawn(async move |cx| {
        let Some(hwnd) = live_hwnd(view, cx) else { return };
        let show = visible.unwrap_or_else(|| {
            !terminal_window_visible(hwnd) || unsafe { GetForegroundWindow() } != hwnd as _
        });
        if !show {
            if visible == Some(false) {
                unsafe { ShowWindow(hwnd as _, SW_HIDE); }
                return;
            }
            // AppDelegate.toggleVisibility hides the app. Hide the key
            // window last to avoid focusing a sibling on the way out.
            let Ok(windows) = cx.update(|cx| application_windows(cx)) else { return };
            let mut hidden = Vec::new();
            for peer in windows.into_iter().filter(|id| *id != view) {
                let Some(other) = live_hwnd(peer, cx) else { continue };
                if !terminal_window_visible(other) { continue; }
                unsafe { ShowWindow(other as _, if tray { SW_HIDE } else { SW_SHOWMINNOACTIVE }); }
                if !terminal_window_visible(other) { hidden.push(peer); }
            }
            if let Some(front) = live_hwnd(view, cx) {
                unsafe { ShowWindow(front as _, if tray { SW_HIDE } else { SW_MINIMIZE }); }
                if !terminal_window_visible(front) { hidden.push(view); }
            }
            let _ = cx.update(|cx| {
                let state = cx.global_mut::<Visibility>();
                state.last = Some(view);
                for peer in hidden {
                    if !state.hidden.contains(&peer) { state.hidden.push(peer); }
                }
            });
            return;
        }
        restore_peers(view, cx);
        if let Some(hwnd) = live_hwnd(view, cx) {
            let resurfaced = unsafe {
                let hwnd = hwnd as _;
                let minimized = IsIconic(hwnd) != 0;
                let hidden = minimized || IsWindowVisible(hwnd) == 0;
                ShowWindow(hwnd, if minimized { SW_RESTORE } else { SW_SHOW });
                SetForegroundWindow(hwnd);
                hidden && IsWindowVisible(hwnd) != 0 && IsIconic(hwnd) == 0
            };
            if resurfaced {
                // GPUI can draw synchronously in WM_SHOWWINDOW, before
                // IsWindowVisible turns true. The PTY may already be idle
                // and the blink clock parked. Repaint once after ShowWindow
                // returns, letting the normal render path resolve focus.
                let _ = view.update(cx, |_, win, _| win.refresh());
            }
        }
    })
    .detach();
}
