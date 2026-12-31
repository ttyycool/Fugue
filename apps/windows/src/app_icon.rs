//! The same source artwork is used for Settings, Alt+Tab and the window icon.
#[cfg(windows)]
pub(crate) mod badge;
use serde::{Deserialize, Serialize};
use std::sync::{Arc, LazyLock};

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Choice {
    #[default]
    Dynamic,
    Bright,
    Twilight,
}
impl Choice {
    pub const ALL: [Self; 3] = [Self::Dynamic, Self::Bright, Self::Twilight];
    pub const LABELS: [&str; 3] = ["Default — Dynamic", "Bright", "Twilight"];
    pub fn resolve(self, system_dark: bool) -> Self {
        match self {
            Self::Dynamic if system_dark => Self::Twilight,
            Self::Dynamic => Self::Bright,
            _ => self,
        }
    }
    fn source(self) -> &'static [u8] {
        match self {
            Self::Bright if crate::agents_app() => include_bytes!(concat!(env!("OUT_DIR"), "/AgentsBright.png")),
            Self::Twilight if crate::agents_app() => include_bytes!(concat!(env!("OUT_DIR"), "/AgentsTwilight.png")),
            Self::Bright => include_bytes!(concat!(env!("OUT_DIR"), "/Bright.png")),
            Self::Twilight => include_bytes!(concat!(env!("OUT_DIR"), "/Twilight.png")),
            Self::Dynamic => unreachable!("resolve dynamic artwork first"),
        }
    }
}

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Visibility {
    #[default]
    Both,
    Taskbar,
    Tray,
}
impl Visibility {
    pub const ALL: [Self; 3] = [Self::Both, Self::Taskbar, Self::Tray];
    pub const LABELS: [&str; 3] = [
        "Taskbar and system tray",
        "Taskbar only",
        "System tray only",
    ];
}

macro_rules! artwork {
    ($name:literal) => {
        Arc::new(gpui::Image::from_bytes(
            gpui::ImageFormat::Png,
            include_bytes!(concat!(env!("OUT_DIR"), "/", $name, ".png")).to_vec(),
        ))
    };
}
pub fn wallpaper(dark: bool, wide: bool) -> Arc<gpui::Image> {
    static ART: LazyLock<[Arc<gpui::Image>; 4]> = LazyLock::new(|| {
        [
            artwork!("card-light-108"),
            artwork!("card-light-216"),
            artwork!("card-dark-108"),
            artwork!("card-dark-216"),
        ]
    });
    ART[2 * dark as usize + wide as usize].clone()
}
/// The About panel displays the default bundle artwork, independent of tray overrides.
pub fn about() -> Arc<gpui::Image> {
    static ICON: LazyLock<Arc<gpui::Image>> = LazyLock::new(|| artwork!("Bright"));
    ICON.clone()
}
pub fn preview(index: usize) -> Arc<gpui::Image> {
    static PREVIEWS: LazyLock<[Arc<gpui::Image>; 3]> = LazyLock::new(|| {
        [
            artwork!("Bright-preview"),
            artwork!("Twilight-preview"),
            artwork!("Tinted-preview"),
        ]
    });
    PREVIEWS[index].clone()
}

#[derive(Default)]
pub struct WindowIcon(Option<(Choice, u32)>);
impl WindowIcon {
    pub fn sync(&mut self, choice: Choice, win: &gpui::Window, cx: &mut gpui::App) {
        #[cfg(windows)]
        {
            let resolved = choice.resolve(crate::config::system_dark(win));
            let size = (32. * win.scale_factor()).round() as u32;
            if self.0 == Some((resolved, size)) {
                return;
            }
            self.0 = Some((resolved, size));
            let handle = win.window_handle();
            // WM_SETICON sends synchronous non-client messages back to this window.
            cx.spawn(async move |cx| {
                if let Ok(Some(hwnd)) = handle.update(cx, |_, win, _| native::hwnd(win)) {
                    native::install(hwnd, resolved, size);
                }
            })
            .detach();
        }
    }
}

#[cfg(windows)]
pub mod native {
    use super::*;
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::UI::WindowsAndMessaging::*;

    pub fn hwnd(win: &gpui::Window) -> Option<isize> {
        let RawWindowHandle::Win32(raw) = HasWindowHandle::window_handle(win).ok()?.as_raw() else {
            return None;
        };
        Some(raw.hwnd.get())
    }
    struct Icon(HICON);
    impl Drop for Icon {
        fn drop(&mut self) {
            unsafe {
                DestroyIcon(self.0);
            }
        }
    }
    // WM_SETICON borrows both handles. Keep them alive across workspace and
    // settings window destruction, sharing one per artwork and DPI on the UI thread.
    fn icon(choice: Choice, size: u32) -> HICON {
        thread_local! { static ICONS:std::cell::RefCell<std::collections::BTreeMap<(usize,u32),Icon>>=Default::default(); }
        ICONS.with(|cache| {
            let mut icons = cache.borrow_mut();
            icons
                .entry((choice as usize, size))
                .or_insert_with(|| {
                    let png = choice.source();
                    let h = unsafe {
                        CreateIconFromResourceEx(
                            png.as_ptr(),
                            png.len() as _,
                            1,
                            0x30000,
                            size as _,
                            size as _,
                            LR_DEFAULTCOLOR,
                        )
                    };
                    if h.is_null() {
                        tracing::warn!(
                            "Could not load app icon: {}",
                            std::io::Error::last_os_error()
                        );
                    }
                    Icon(h)
                })
                .0
        })
    }
    pub(super) fn install(hwnd: isize, choice: Choice, size: u32) {
        for (kind, edge) in [(ICON_BIG, size), (ICON_SMALL, size / 2)] {
            let image = icon(choice, edge);
            if !image.is_null() {
                unsafe {
                    SendMessageW(hwnd as _, WM_SETICON, kind as _, image as _);
                }
            }
        }
    }
    #[cfg(all(debug_assertions, feature = "visual-tests"))]
    pub fn matches(win: &gpui::Window, choice: Choice) -> bool {
        let size = (32. * win.scale_factor()).round() as u32;
        let choice = choice.resolve(crate::config::system_dark(win));
        [(ICON_BIG, size), (ICON_SMALL, size / 2)]
            .iter()
            .all(|&(kind, edge)| {
                let value =
                    unsafe { SendMessageW(hwnd(win).unwrap() as _, WM_GETICON, kind as _, 0) };
                value != 0 && value == icon(choice, edge) as isize
            })
    }
}

#[test]
fn dynamic_follows_system_and_fixed_icons_survive_reload() {
    use crate::config::FuguePreferences;
    let mut p: FuguePreferences = serde_json::from_str("{}").unwrap();
    assert_eq!(p.app_icon.resolve(false), Choice::Bright);
    assert_eq!(p.app_icon.resolve(true), Choice::Twilight);
    assert_eq!(p.app_icon_visibility, Visibility::Both);
    for fixed in [Choice::Bright, Choice::Twilight] {
        p.app_icon = fixed;
        for v in Visibility::ALL {
            p.app_icon_visibility = v;
            let loaded: FuguePreferences =
                serde_json::from_slice(&serde_json::to_vec(&p).unwrap()).unwrap();
            assert_eq!(loaded.app_icon_visibility, v);
            for dark in [true, false] {
                assert_eq!(loaded.app_icon.resolve(dark), fixed);
            }
        }
    }
}
