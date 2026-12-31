//! Route helper actions to the existing desktop or settings window for this
//! profile. Neither the translated title nor a terminal session identifies it.
use super::FuguePreferences;
use std::{
    hash::{DefaultHasher, Hash, Hasher},
    sync::LazyLock,
};
use windows_sys::Win32::{Foundation::HWND, UI::WindowsAndMessaging::*};

#[derive(Clone, Copy)]
pub(in crate::workspace_view) enum Kind {
    Desktop,
    Terminal,
    Agents,
    Settings,
}

fn key(role: &str) -> Vec<u16> {
    let mut hash = DefaultHasher::new();
    FuguePreferences::config_path()
        .to_string_lossy()
        .to_lowercase()
        .hash(&mut hash);
    format!("Fugue.{role}.{:016x}\0", hash.finish())
        .encode_utf16()
        .collect()
}

impl Kind {
    pub(in crate::workspace_view) fn marker(self) -> *const u16 {
        static DESKTOP: LazyLock<Vec<u16>> = LazyLock::new(|| key("Desktop"));
        static TERMINAL: LazyLock<Vec<u16>> = LazyLock::new(|| key("Terminal"));
        static AGENTS: LazyLock<Vec<u16>> = LazyLock::new(|| key("Agents"));
        static SETTINGS: LazyLock<Vec<u16>> = LazyLock::new(|| key("ServerSettings"));
        match self {
            Self::Desktop => DESKTOP.as_ptr(),
            Self::Terminal => TERMINAL.as_ptr(),
            Self::Agents => AGENTS.as_ptr(),
            Self::Settings => SETTINGS.as_ptr(),
        }
    }
}

pub(in crate::workspace_view) fn find(kind: Kind) -> Option<HWND> {
    struct Search {
        kind: Kind,
        found: HWND,
    }
    unsafe extern "system" fn visit(hwnd: HWND, param: isize) -> i32 {
        let search = &mut *(param as *mut Search);
        if GetPropW(hwnd, search.kind.marker()) == hwnd {
            search.found = hwnd;
            return 0;
        }
        1
    }
    let mut search = Search {
        kind,
        found: std::ptr::null_mut(),
    };
    unsafe {
        EnumWindows(Some(visit), &mut search as *mut Search as isize);
    }
    (!search.found.is_null()).then_some(search.found)
}

pub(super) fn reveal_message() -> u32 {
    static MESSAGE: LazyLock<u32> = LazyLock::new(|| unsafe {
        RegisterWindowMessageW(windows_sys::w!("Fugue.Desktop.ShowWindow"))
    });
    *MESSAGE
}

pub(crate) fn reveal_existing() -> bool {
    let Some(target) = find(Kind::Desktop) else {
        return false;
    };
    let msg = reveal_message();
    if msg == 0 {
        return false;
    }
    unsafe {
        let mut pid = 0;
        GetWindowThreadProcessId(target, &mut pid);
        if pid == 0 {
            return false;
        }
        // The caller was started from a foreground menu. Transfer activation
        // to the window owner before the launcher exits.
        AllowSetForegroundWindow(pid);
        PostMessageW(target, msg, 0, 0) != 0
    }
}
