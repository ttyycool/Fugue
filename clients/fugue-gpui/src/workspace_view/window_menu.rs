//! Mirror NSApplication's Window menu. Commands retain a GPUI ID, never an HWND
//! that might be reused between opening the menu and choosing a row.
use super::*;
use gpui::{AnyWindowHandle, App, WindowId};
#[cfg(windows)]
use windows_sys::Win32::UI::WindowsAndMessaging::*;

pub(super) struct Entry {
    pub id: WindowId,
    pub title: String,
    pub minimized: bool,
}

fn title(label: Option<&str>, program: &str, directory: &str, session: &str) -> String {
    let content = match label.filter(|label| !label.trim().is_empty()) {
        Some(label) => label.to_owned(),
        None => [program, directory]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" "),
    };
    let content = if content.is_empty() {
        "Fugue"
    } else {
        &content
    };
    format!("{content} - {session}").replace(['\0', '\r', '\n'], " ")
}

impl FugueWorkspace {
    pub(super) fn sync_window_title(&mut self, window: &mut Window) {
        let next = if let Some(s) = self.active_session() {
            let label = s.active_tab().and_then(|tab| tab.label.as_deref());
            let pane = s.focused_pane();
            title(
                label,
                &pane.as_ref().map(|p| p.display_title()).unwrap_or_default(),
                &pane.as_ref().map(|p| p.short_cwd()).unwrap_or_default(),
                &s.name,
            )
        } else {
            "Fugue".into()
        };
        if self.native_title != next {
            window.set_window_title(&next);
            self.native_title = next;
        }
    }
    pub(super) fn collect_menu_windows(&mut self, cx: &mut App) {
        let mut list = vec![Entry {
            id: self.window_id,
            title: self.native_title.clone(),
            minimized: false,
        }];
        for handle in windows(cx).filter(|h| h.window_id() != self.window_id) {
            if let Ok(Some(entry)) = handle.update(cx, |_, w, _| entry(w)) {
                list.push(entry);
            }
        }
        list.sort_by_cached_key(|entry| (entry.title.to_lowercase(), entry.id.as_u64()));
        self.menu_windows = list;
    }
}

pub(super) fn windows(cx: &App) -> impl Iterator<Item = AnyWindowHandle> + 'static {
    cx.windows().into_iter().filter(|handle| {
        handle.downcast::<FugueWorkspace>().is_some()
            || handle.downcast::<SettingsWindow>().is_some()
            || handle.downcast::<diagnostics::Diagnostics>().is_some()
            || handle.downcast::<about::About>().is_some()
            || handle.downcast::<permissions::Panel>().is_some()
    })
}

#[cfg(windows)]
fn entry(window: &Window) -> Option<Entry> {
    let hwnd = crate::app_icon::native::hwnd(window)? as _;
    unsafe {
        if IsWindowVisible(hwnd) == 0 {
            return None;
        }
        let mut text = vec![0u16; GetWindowTextLengthW(hwnd) as usize + 1];
        let n = GetWindowTextW(hwnd, text.as_mut_ptr(), text.len() as i32);
        (n > 0).then(|| Entry {
            id: window.window_handle().window_id(),
            title: String::from_utf16_lossy(&text[..n as usize]),
            minimized: IsIconic(hwnd) != 0,
        })
    }
}
#[cfg(not(windows))]
fn entry(window: &Window) -> Option<Entry> {
    Some(Entry {
        id: window.window_handle().window_id(),
        title: window.window_title(),
        minimized: false,
    })
}

pub(super) fn activate(id: WindowId, current: &Window, cx: &mut App) {
    if id != current.window_handle().window_id() {
        if let Some(handle) = windows(cx).find(|h| h.window_id() == id) {
            let _ = handle.update(cx, |_, w, cx| hotkey::show(w, cx));
        }
    }
}

#[cfg(windows)]
pub(super) fn bring_all(current: &Window, cx: &mut App) {
    let front = current.window_handle();
    let peers = windows(cx)
        .filter(|h| h.window_id() != front.window_id())
        .collect::<Vec<_>>();
    // WM_WINDOWPOSCHANGED can synchronously re-enter GPUI. Release all
    // window borrows before changing z-order, leaving minimized windows alone.
    cx.spawn(async move |cx| {
        let Ok(Some(front)) = front.update(cx, |_, w, _| crate::app_icon::native::hwnd(w)) else {
            return;
        };
        let mut after = front as _;
        for peer in peers {
            let Ok(Some(hwnd)) = peer.update(cx, |_, w, _| crate::app_icon::native::hwnd(w)) else {
                continue;
            };
            unsafe {
                let hwnd = hwnd as _;
                if IsWindowVisible(hwnd) != 0
                    && IsIconic(hwnd) == 0
                    && SetWindowPos(
                        hwnd,
                        after,
                        0,
                        0,
                        0,
                        0,
                        SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE | SWP_NOOWNERZORDER,
                    ) != 0
                {
                    after = hwnd;
                }
            }
        }
    })
    .detach();
}
#[cfg(not(windows))]
pub(super) fn bring_all(current: &Window, cx: &mut App) {
    for peer in windows(cx).filter(|h| h.window_id() != current.window_handle().window_id()) {
        let _ = peer.update(cx, |_, w, _| w.activate_window());
    }
    current.activate_window();
}

#[test]
fn workspace_titles_follow_the_active_tab_and_session() {
    assert_eq!(
        title(None, "Codex", "~/src", "Local"),
        "Codex ~/src - Local"
    );
    assert_eq!(title(Some("审查"), "Codex", "~/src", "开发"), "审查 - 开发");
    assert_eq!(title(None, "PowerShell", "", "Local"), "PowerShell - Local");
    assert_eq!(title(Some("  "), "", "", "Local"), "Fugue - Local");
    assert_eq!(title(None, "task\n2", "", "Local"), "task 2 - Local");
}
