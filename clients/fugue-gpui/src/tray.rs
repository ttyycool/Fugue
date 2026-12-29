#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayAction {
    ShowWindow,
    NewWindow,
    NewSession,
    AddRemoteHost,
    OpenSettings,
    ServerSettings,
    OpenDiagnostics,
    Quit,
}

#[cfg(target_os = "windows")]
mod win_tray {
    use super::TrayAction;
    use crate::app_icon::Choice;
    use crate::language::Language;
    use std::cell::Cell;
    use tray_icon::menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem};
    use tray_icon::{
        Icon, MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent,
    };

    pub struct FugueTray {
        _tray: TrayIcon,
        guid: u128,
        status: MenuItem,
        items: Vec<(MenuItem, TrayAction, &'static str)>,
        state: Cell<Option<(Language, Option<bool>)>>,
        badge: Cell<usize>,
        artwork: Cell<Choice>,
        development: bool,
        visible: Cell<bool>,
    }

    impl FugueTray {
        pub fn new(language: Language, development: bool) -> Option<Self> {
            use TrayAction::*;
            let menu = Menu::new();
            let status = MenuItem::new("", false, None);
            menu.append(&status).ok()?;
            let mut items = Vec::new();
            for (action, label) in [
                (ShowWindow, "Show Fugue"),
                (NewSession, "New Session"),
                (NewWindow, "New Window"),
                (AddRemoteHost, "Add Remote Host…"),
                (OpenDiagnostics, "Fugue Diagnostics…"),
                (OpenSettings, "Settings…"),
                (ServerSettings, "Fugue Server Settings…"),
                (Quit, "Quit Fugue"),
            ] {
                if matches!(action, ShowWindow | OpenDiagnostics | Quit) {
                    menu.append(&PredefinedMenuItem::separator()).ok()?;
                }
                let item = MenuItem::new(language.text(label), true, None);
                menu.append(&item).ok()?;
                items.push((item, action, label));
            }
            let guid = uuid::Uuid::new_v4().as_u128();
            let tray = TrayIconBuilder::new()
                .with_guid(guid)
                .with_menu(Box::new(menu))
                .with_menu_on_left_click(false)
                .with_tooltip(if development { "Fugue Dev" } else { "Fugue" })
                .with_icon(build_fugue_tray_icon(Choice::Bright, false, 0)?)
                .build()
                .ok()?;
            let tray = Self {
                _tray: tray,
                guid,
                status,
                items,
                state: Cell::new(None),
                badge: Cell::new(0),
                artwork: Cell::new(Choice::Bright),
                development,
                visible: Cell::new(true),
            };
            tray.sync(language, None);
            Some(tray)
        }
        // Drain both queues on the GPUI thread. Only one consumer owns the
        // process-wide menu receiver, even after closing and opening windows.
        #[cfg(all(debug_assertions, feature = "visual-tests"))]
        pub fn click_fixture(&self) {
            use windows_sys::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_LBUTTONUP};
            assert!(std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some());
            // tray-icon 0.27's private WM_USER_TRAYICON message to this test's
            // own Shell_NotifyIcon callback window. No global mouse events.
            unsafe {
                assert_ne!(
                    PostMessageW(
                        self._tray.window_handle() as _,
                        6002,
                        0,
                        WM_LBUTTONUP as isize
                    ),
                    0
                );
            }
        }

        pub fn drain(&self) -> Vec<TrayAction> {
            let mut actions = Vec::new();
            for event in TrayIconEvent::receiver().try_iter() {
                if let TrayIconEvent::Click {
                    id,
                    button: MouseButton::Left,
                    button_state: MouseButtonState::Up,
                    ..
                } = event
                {
                    if id == *self._tray.id() && actions.is_empty() {
                        actions.push(TrayAction::ShowWindow);
                    }
                }
            }
            for event in MenuEvent::receiver().try_iter() {
                if let Some((_, action, _)) = self
                    .items
                    .iter()
                    .find(|(item, _, _)| item.id() == &event.id)
                {
                    actions.push(*action);
                }
            }
            actions
        }
        pub fn sync(&self, language: Language, server: Option<bool>) {
            if self.state.get() == Some((language, server)) {
                return;
            }
            let previous = self.state.replace(Some((language, server)));
            if previous.is_none_or(|(old, _)| old != language) {
                for (item, _, label) in &self.items {
                    item.set_text(language.text(label));
                }
            }
            let label = match server {
                Some(true) => "Fugue Server running",
                Some(false) => "Local ConPTY mode",
                None => "Running in Background",
            };
            self.status.set_text(format!("● {}", language.text(label)));
            self.refresh_icon();
        }
        fn refresh_icon(&self) {
            let connected = matches!(self.state.get(), Some((_, Some(true))));
            if let Some(icon) =
                build_fugue_tray_icon(self.artwork.get(), connected, self.badge.get())
            {
                let _ = self._tray.set_icon(Some(icon));
            }
        }
        pub fn set_visible(&self, show: bool) {
            if self.visible.get() != show && self._tray.set_visible(show).is_ok() {
                self.visible.set(show);
                if show {
                    self.refresh_icon();
                }
            }
        }
        pub fn is_visible(&self) -> bool {
            self.visible.get()
        }
        #[cfg(all(debug_assertions, feature = "visual-tests"))]
        pub fn fixture_badge(&self) -> (usize, Choice) {
            assert!(self.development);
            (self.badge.get(), self.artwork.get())
        }
        pub fn set_artwork(&self, choice: Choice) {
            if self.artwork.replace(choice) != choice {
                self.refresh_icon();
            }
        }
        pub fn set_badge(&self, badge: usize) {
            if self.badge.replace(badge) != badge {
                let name = if self.development {
                    "Fugue Dev"
                } else {
                    "Fugue"
                };
                let tip = if badge == 0 {
                    name.to_string()
                } else {
                    format!("{name} · {badge}")
                };
                let _ = self._tray.set_tooltip(Some(tip));
                self.refresh_icon();
            }
        }
        pub fn notify(&self, body: &str) {
            use windows_sys::Win32::UI::Shell::*;
            // Address this process's tray icon only. Sound is handled separately.
            unsafe {
                let mut data: NOTIFYICONDATAW = std::mem::zeroed();
                data.cbSize = std::mem::size_of_val(&data) as u32;
                data.hWnd = self._tray.window_handle() as _;
                data.uFlags = NIF_GUID | NIF_INFO;
                data.guidItem = windows_sys::core::GUID::from_u128(self.guid);
                data.dwInfoFlags = NIIF_INFO | NIIF_NOSOUND;
                for (dst, ch) in data.szInfoTitle.iter_mut().zip("Fugue".encode_utf16()) {
                    *dst = ch;
                }
                for (dst, ch) in data.szInfo.iter_mut().zip(body.encode_utf16().take(255)) {
                    *dst = ch;
                }
                if Shell_NotifyIconW(NIM_MODIFY, &data) == 0 {
                    tracing::warn!("Windows did not accept the tray notification");
                }
            }
        }
    }

    fn build_fugue_tray_icon(choice: Choice, active: bool, count: usize) -> Option<Icon> {
        let rgba = crate::app_icon::badge::tray_icon(choice, active, count);
        Icon::from_rgba(rgba.into_raw(), 32, 32).ok()
    }
}

#[cfg(not(target_os = "windows"))]
mod win_tray {
    use super::TrayAction;
    use crate::app_icon::Choice;
    use crate::language::Language;
    pub struct FugueTray;
    impl FugueTray {
        pub fn set_visible(&self, _: bool) {}
        pub fn is_visible(&self) -> bool {
            false
        }
        pub fn set_artwork(&self, _choice: Choice) {}
        pub fn set_badge(&self, _badge: usize) {}
        pub fn notify(&self, _body: &str) {}
        pub fn new(_: Language, _: bool) -> Option<Self> {
            None
        }
        pub fn drain(&self) -> Vec<TrayAction> {
            Vec::new()
        }
        pub fn sync(&self, _: Language, _: Option<bool>) {}
    }
}

pub use win_tray::FugueTray;
