pub(crate) mod toolbar;
pub(crate) mod tab_selection;
mod frame;
#[cfg(windows)]
mod light_capture;
#[cfg(windows)]
mod terminal_capture;
#[cfg(windows)]
pub(crate) use terminal_capture::watch as capture_buttons;
#[cfg(windows)]
pub(crate) use light_capture::capture_drag;
#[cfg(windows)]
pub(crate) use frame::clicks as caption_clicks;
pub(crate) use frame::{settings_highlight, wheel_input, WheelGesture, WindowFrame};
#[cfg(windows)]
mod corners;
mod fullscreen;
mod light_art;
mod tiles;
use crate::theme::ThemeColors;
use gpui::prelude::*;
use gpui::rgb;
use gpui::{
    div, px, FontWeight, Hsla, MouseButton, Window, WindowControlArea,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppMenuCategory {
    Fugue,
    File,
    Edit,
    Find,
    View,
    Pane,
    Customize,
    Scheme,
    Tabs,
    Panes,
    Interface,
    Window,
    Help,
}

impl AppMenuCategory {
    pub const ALL: [AppMenuCategory; 6] = [
        AppMenuCategory::Fugue,
        AppMenuCategory::File,
        AppMenuCategory::Edit,
        AppMenuCategory::View,
        AppMenuCategory::Window,
        AppMenuCategory::Help,
    ];

    pub fn parent(self) -> Option<Self> {
        match self {
            Self::Find => Some(Self::Edit),
            Self::Pane | Self::Customize => Some(Self::View),
            Self::Scheme | Self::Tabs | Self::Panes | Self::Interface => Some(Self::Customize),
            _ => None,
        }
    }

    pub fn adjacent(self, forward: bool) -> Self {
        if let Some(parent) = self.parent() {
            return parent;
        }
        let count = Self::ALL.len();
        let i = Self::ALL.iter().position(|cat| *cat == self).unwrap();
        Self::ALL[(i + if forward { 1 } else { count - 1 }) % count]
    }

    pub fn label(self) -> &'static str {
        match self {
            AppMenuCategory::Fugue => "Fugue",
            AppMenuCategory::File => "File",
            AppMenuCategory::Edit => "Edit",
            AppMenuCategory::Find => "Find",
            AppMenuCategory::View => "View",
            AppMenuCategory::Pane => "Pane",
            AppMenuCategory::Customize => "Customize View",
            AppMenuCategory::Scheme => "Color Scheme",
            AppMenuCategory::Tabs => "Tab Style",
            AppMenuCategory::Panes => "Pane Style",
            AppMenuCategory::Interface => "Interface Style",
            AppMenuCategory::Window => "Window",
            AppMenuCategory::Help => "Help",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WebCommand {
    Copy,
    CopyTab,
    Browser,
    Settings,
    Rotate,
    SetEnabled(bool),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppCommand {
    WebShell(WebCommand),
    AboutFugue,
    CheckForUpdates,
    UpdateServer,
    ToggleVisibility,
    ToggleFullScreen,
    MinimizeWindow,
    BringAllToFront,
    ActivateWindow(gpui::WindowId),
    ZoomWindow,
    NewWindow,
    CopyVersionInfo,
    CopyDebugInfo,
    InstallUpdate,
    RelaunchUpdateWhenIdle,
    CopyPaneID,
    DismissNotice,
    CopyConfigurationPath,
    ReloadConfiguration,
    ChangeShortcut,
    ToggleActivity,
    ShowActivityBySession,
    ShowActivityByPriority,
    ToggleTabStyle,
    FocusTabFilter,
    CollapseSession(bool),
    CollapseOtherSessions,
    MoveTab(i8),
    FocusPreviousPane,
    FindStep(i8),
    EditFind(&'static str),
    OpenSettings,
    OpenDiagnostics,
    OpenAgents,
    OpenOnboarding,
    ShowHelp,
    GrantPermissions,
    InstallAgents,
    QuitFugue,
    RenameSession,
    RenamePane,
    AgentRelay,
    RenameTab,
    SetFontSize,
    Preference(crate::palette_options::Setting),
    TogglePreference(crate::palette_options::Switch),
    Find,
    ChangeTheme,
    ImportThemeFile,
    MigrateGhosttyTheme,
    SetColorScheme(Option<bool>),
    SetInterfaceStyle(bool),
    ChangeThemeFor(bool),
    ServerSettings,
    ManageRemoteHosts,
    ChangeStatus(crate::notifications::Status),
    GoToDirectory,
    InsertPath,
    ToggleRecentPaths,
    ToggleRestoreSessions,
    CursorBlink,
    NewSession,
    NewSessionOnHost,
    NewLocalSession,
    EditRemoteHost,
    MoveTabTo,
    MovePaneToTab,
    MovePaneToNewTab,
    AddRemoteHost,
    NewTab,
    ClosePane,
    ClosePaneOnly,
    CloseTab,
    CloseOtherTabs,
    CloseOtherPanes,
    CloseSession,
    CloseWindow,
    MoveTabToWindow,
    CopySelection,
    SelectAll,
    ToggleCopyAnimation,
    PasteClipboard,
    ClearTerminal,
    ResetTerminal,
    OpenCommandPalette,
    OpenSessionSwitcher,
    RefreshSessions,
    ToggleSidebar,
    TabStyleLeft,
    TabStyleRight,
    TabStyleAbove,
    ToggleColorScheme,
    TogglePaneHeaders,
    TogglePreserveWidth,
    ToggleTrackpadGestures,
    ToggleSmoothScrolling,
    ToggleSmoothResizing,
    ToggleKeyHints,
    ToggleGeneratedTitles,
    ScrollPage(bool),
    ScrollEdge(bool),
    JumpPrompt(bool),
    ToggleShowWindowOnLaunch,
    ToggleKeepRunning,
    ToggleMatchBackgrounds,
    TogglePaneBorder,
    ToggleFocusFollowsMouse,
    ToggleAutobalance,
    ToggleCursorShaders,
    ToggleTextContrast,
    ComfortablePanes,
    CompactPanes,
    FontLarger,
    FontSmaller,
    FontReset,
    SplitLeft,
    SplitUp,
    SplitBestFit,
    FocusPane(crate::model::Direction),
    MovePane(crate::model::Direction),
    SplitColumns,
    SplitRows,
    ZoomPane,
    ToggleFloating,
    NewFloatingPane,
    MinimizeFloating,
    MinimizeAllFloating,
    BalanceSplits,
    FocusNextPane,
    PreviousTab,
    NextTab,
    ChooseTab(i32),
    PreviousSession,
    NextSession,
}

#[derive(Clone, Copy)]
pub struct AppMenuItemSpec {
    pub title: &'static str,
    pub shortcut: &'static str,
    pub checked: bool,
    pub command: Option<AppCommand>,
    pub submenu: Option<AppMenuCategory>,
    pub enabled: bool,
}

impl AppMenuItemSpec {
    // AppMenuController.buildFileMenu: Option replaces New Session in place.
    // Hidden commands remain available through their other entry points.
    pub fn file(alt: bool, directory_enabled: bool) -> Vec<Self> {
        use AppCommand::*;
        let mut directory = Self::action("Go to Directory…", "Ctrl+Shift+G", GoToDirectory);
        directory.enabled = directory_enabled;
        vec![
            Self::action("New Window", "Ctrl+N", NewWindow),
            if alt {
                Self::action("New Session on Host…", "Ctrl+Alt+Shift+N", NewSessionOnHost)
            } else {
                Self::action("New Session", "Ctrl+Shift+N", NewSession)
            },
            Self::action("Add Remote Host…", "", AddRemoteHost),
            Self::action("New Tab", "Ctrl+T", NewTab),
            directory,
            Self::sep(),
            Self::action("Close", "Ctrl+W", ClosePane),
            Self::action("Close Tab", "Ctrl+Alt+W", CloseTab),
            Self::action("Close Session", "", CloseSession),
            Self::action("Close Window", "Ctrl+Shift+W", CloseWindow),
        ]
    }

    pub fn navigate(items: &[Self], current: Option<usize>, forward: bool) -> Option<usize> {
        let n = items.len();
        if n == 0 {
            return None;
        }
        let start = current.unwrap_or(if forward { n - 1 } else { 0 });
        (1..=n)
            .map(|step| (start + if forward { step } else { n - step }) % n)
            .find(|&row| items[row].enabled)
    }

    pub fn branch(category: AppMenuCategory) -> Self {
        Self {
            title: category.label(),
            submenu: Some(category),
            enabled: true,
            ..Self::sep()
        }
    }

    pub fn action(title: &'static str, shortcut: &'static str, command: AppCommand) -> Self {
        Self {
            title,
            shortcut,
            checked: false,
            submenu: None,
            command: Some(command),
            enabled: true,
        }
    }

    pub fn check(
        title: &'static str,
        shortcut: &'static str,
        checked: bool,
        command: AppCommand,
    ) -> Self {
        Self {
            title,
            shortcut,
            checked,
            submenu: None,
            command: Some(command),
            enabled: true,
        }
    }

    pub fn unavailable(title: &'static str, shortcut: &'static str) -> Self {
        Self {
            title,
            shortcut,
            ..Self::sep()
        }
    }

    pub fn sep() -> Self {
        Self {
            title: "",
            shortcut: "",
            checked: false,
            command: None,
            submenu: None,
            enabled: false,
        }
    }
}

// AppKit owns the green-button menu and the title strip revealed in
// full screen. Follow light/dark appearance without inheriting the
// foreground, selection or inactive surface of a terminal color scheme.
#[derive(Clone, Copy)]
struct WindowPalette {
    surface: Hsla,
    ink: Hsla,
    secondary: Hsla,
    accent: Hsla,
    pressed: Hsla,
    border: Hsla,
}

impl WindowPalette {
    fn new(dark: bool) -> Self {
        let color = |day, night| Hsla::from(rgb(if dark { night } else { day }));
        Self {
            surface: color(0xf5f5f7, 0x2b2b2e),
            ink: color(0x1d1d1f, 0xf5f5f7),
            secondary: color(0x636366, 0xbebec2),
            accent: color(0x007aff, 0x0a84ff),
            pressed: color(0x005ec4, 0x0068cf),
            border: gpui::hsla(0., 0., if dark { 1. } else { 0. }, 0.14),
        }
    }
}

const LIGHT_DIAMETER: f32 = 14.;
const LIGHT_GAP: f32 = 9.;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum Light {
    Close,
    Minimize,
    EnterFullscreen,
    ExitFullscreen,
    Zoom,
}

impl Light {
    fn green(fullscreen: bool, alt: bool) -> Self {
        match (fullscreen, alt) {
            (true, _) => Self::ExitFullscreen,
            (false, true) => Self::Zoom,
            (false, false) => Self::EnterFullscreen,
        }
    }
}

#[test]
fn file_menu_matches_visible_mac_rows_and_swaps_only_the_session_action() {
    use AppCommand::*;
    for alt in [false, true] {
        let items = AppMenuItemSpec::file(alt, true);
        let session = if alt { NewSessionOnHost } else { NewSession };
        assert_eq!(items.iter().map(|item| item.command).collect::<Vec<_>>(), [
            Some(NewWindow), Some(session), Some(AddRemoteHost), Some(NewTab),
            Some(GoToDirectory), None, Some(ClosePane), Some(CloseTab),
            Some(CloseSession), Some(CloseWindow),
        ]);
        assert_eq!(items[1].shortcut, if alt { "Ctrl+Alt+Shift+N" } else { "Ctrl+Shift+N" });
        assert_eq!(AppMenuItemSpec::navigate(&items, Some(3), true), Some(4));
        let remote = AppMenuItemSpec::file(alt, false);
        assert_eq!(AppMenuItemSpec::navigate(&remote, Some(3), true), Some(6));
    }
}

#[test]
fn green_light_follows_option_and_fullscreen() {
    assert_eq!(Light::green(false, false), Light::EnterFullscreen);
    assert_eq!(Light::green(false, true), Light::Zoom);
    assert_eq!(Light::green(true, false), Light::ExitFullscreen);
    assert_eq!(Light::green(true, true), Light::ExitFullscreen);
}

/// Both events of a quick click can arrive before GPUI paints another frame.
/// Register mouse-up immediately, including release outside the cluster.
#[derive(Default)]
pub struct TrafficLights {
    frame: WindowFrame,
    origin: Option<(f32, f32)>,
    bar: std::rc::Rc<std::cell::Cell<fullscreen::Bar>>,
    pub(crate) tiles: tiles::Menu,
    hovered: std::rc::Rc<std::cell::Cell<bool>>,
    // GPUI does not own all drags (for example, terminal selections).
    // Keep their button through repaints until the matching release.
    foreign_drag: std::rc::Rc<std::cell::Cell<Option<MouseButton>>>,
    pressed: std::rc::Rc<std::cell::Cell<Option<&'static str>>>,
}

impl TrafficLights {
    pub(crate) fn key(&self, event: &gpui::KeyDownEvent, w: &mut Window, cx: &mut gpui::App) -> bool {
        // A menu key or Escape cancels the source button too. Otherwise
        // releasing green after dismissing its menu enters full screen.
        if self.tiles.showing() {
            self.pressed.set(None);
            return self.tiles.key(event, w, cx);
        }
        if self.interrupt_for_input(w) && event.keystroke.key == "escape" {
            w.prevent_default();
            cx.stop_propagation();
            return true;
        }
        false
    }

    // Windows can deliver an IME composition or a direct text commit without
    // a key-down. Neither may leave a delayed menu or a window action armed.
    pub(crate) fn interrupt_for_input(&self, w: &mut Window) -> bool {
        let pressed = self.pressed.take().is_some();
        if self.tiles.interrupt_for_input() || pressed {
            w.refresh();
        }
        pressed
    }

    fn align(&mut self, origin: (f32, f32)) {
        // Compact and regular layouts partly overlap. A press in the old
        // frame cannot belong to a newly positioned close or zoom button.
        if self.origin.replace(origin).is_some_and(|old| old != origin) {
            self.reset();
        }
    }

    pub(crate) fn hovered(&self) -> bool {
        self.hovered.get()
    }

    // GPUI's on_hover only reports transitions on mouse moves. A focus
    // change, re-layout or WM_MOUSELEAVE can also change the current hit.
    // Paint this hitbox first so all three discs use the same frame.
    fn hover_region(&self) -> impl IntoElement {
        let hovered = self.hovered.clone();
        let pressed = self.pressed.clone();
        let drag = self.foreign_drag.clone();
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |_, hit, w, cx| {
                let over = move |w: &Window, cx: &gpui::App, dragging: bool| {
                    !dragging
                        && (!cfg!(windows) || w.is_window_hovered())
                        && hit.is_hovered(w)
                        && !cx.has_active_drag()
                };
                hovered.set(over(w, cx, drag.get().is_some()));
                let release = drag.clone();
                w.on_mouse_event(move |e: &gpui::MouseUpEvent, phase, w, _| {
                    if phase.capture() && release.get() == Some(e.button) {
                        release.set(None);
                        w.refresh();
                    }
                });
                w.on_mouse_event(move |e: &gpui::MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() {
                        return;
                    }
                    let button = e.pressed_button.filter(|_| pressed.get().is_none());
                    let was_dragging = drag.replace(button).is_some();
                    #[cfg(windows)]
                    if !was_dragging && button.is_some() {
                        light_capture::watch_rollover(&drag, w, cx);
                    }
                    if hovered.get() != over(w, cx, button.is_some())
                        || (was_dragging && button.is_none() && w.is_fullscreen())
                    {
                        w.refresh();
                    }
                });
            },
        )
        .absolute()
        .top_0()
        .left_0()
        .size_full()
    }

    pub(crate) fn reset(&mut self) {
        self.hovered.set(false);
        self.foreign_drag.set(None);
        self.pressed.set(None);
        self.tiles.reset();
        self.bar = Default::default();
    }

    fn cancel_press(&self) -> impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static {
        let pressed = self.pressed.clone();
        move |_, window, _| {
            if pressed.take().is_some() {
                window.refresh();
            }
        }
    }
}

#[test]
fn moving_the_lights_cancels_even_an_overlapping_press() {
    let mut lights = TrafficLights::default();
    lights.align(light_origin(true, false));
    lights.pressed.set(Some("close"));
    lights.align(light_origin(true, false));
    assert_eq!(lights.pressed.get(), Some("close"));
    lights.align(light_origin(true, true));
    assert_eq!(lights.pressed.get(), None);
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum WindowControls {
    Standard,
    Settings,
    SheetParent,
    StandardSheetParent,
    CloseOnly,
}

impl WindowControls {
    fn blocked(self) -> bool {
        matches!(self, Self::SheetParent | Self::StandardSheetParent)
    }
}

/// The same cluster is overlaid once, independently of tab placement.
pub fn render_traffic_lights(
    window: &Window,
    lights: &TrafficLights,
    controls: WindowControls,
    theme: &ThemeColors,
    on_close: impl Fn(&gpui::MouseUpEvent, &mut Window, &mut gpui::App) + 'static,
) -> impl IntoElement {
    if controls == WindowControls::CloseOnly {
        lights.frame.sync(window, theme.dark);
    }
    let active = window.is_window_active();
    let fullscreen = window.is_fullscreen();
    let green = Light::green(fullscreen, window.modifiers().alt);
    // The macOS captures are tagged with the display profile. These values
    // are the corresponding sRGB colors used by the Windows compositor.
    let muted = if theme.dark { 0x30343a } else { 0xd3d1d8 };
    let on_close = std::rc::Rc::new(on_close);
    let disabled = || {
        div()
            .size(px(LIGHT_DIAMETER))
            .child(light_art::disc(move |_| (muted, muted, None)))
    };
    let light = |id: &'static str, fill, border, pressed, ink, symbol: Light| {
        let hovered = lights.hovered.clone();
        let down = lights.pressed.clone();
        let drag = lights.foreign_drag.clone();
        let up = lights.pressed.clone();
        #[cfg(windows)]
        let held_menu = lights.tiles.clone();
        let close = on_close.clone();
        let tiles = lights.tiles.clone();
        div()
            .id(id)
            .size(px(LIGHT_DIAMETER))
            .text_color(rgb(fill))
            .when(lights.pressed.get() == Some(id), |d| {
                d.hover(|style| style.text_color(rgb(pressed)))
            })
            .child(light_art::disc(move |face| {
                if hovered.get() {
                    (face, border, Some((symbol, ink)))
                } else if active {
                    (fill, border, None)
                } else {
                    (muted, muted, None)
                }
            }))
            .on_mouse_down(MouseButton::Left, move |_, window, _cx| {
                drag.set(None);
                down.set(Some(id));
                #[cfg(windows)]
                light_capture::track(Some(&down), &held_menu, window, _cx);
                window.refresh();
            })
            // GPUI's on_click also completes a pending primary press on
            // secondary or middle mouse-up. Match both the button and the
            // original target, even if the window re-rendered while held.
            .on_mouse_up(MouseButton::Left, move |event, window, cx| {
                if up.get() != Some(id) {
                    return;
                }
                up.set(None);
                window.refresh();
                match symbol {
                    Light::Close => close(event, window, cx),
                    Light::Minimize => window.minimize_window(),
                    _ => tiles.release_green(event, window),
                }
            })
    };
    div()
        .id("traffic-lights")
        // The draggable native caption underneath must not receive WM_NCHITTEST
        // for the lights, including their disabled states.
        .occlude()
        .flex()
        .items_center()
        .gap(px(if fullscreen { 6. } else { LIGHT_GAP }))
        .child(lights.hover_region())
        .on_mouse_up(MouseButton::Left, lights.cancel_press())
        .on_mouse_up_out(MouseButton::Left, lights.cancel_press())
        .when_else(
            controls.blocked(),
            |d| d.child(disabled()),
            |d| d.child(light(
                "close",
                0xff5c60,
                if theme.dark { 0xf0001a } else { 0xfb1627 },
                0xd43639,
                0x5f0000,
                Light::Close,
            )),
        )
        .when_else(
            controls == WindowControls::Standard && !fullscreen,
            |d| {
                d.child(
                    light(
                        "minimize",
                        0xfac800,
                        if theme.dark { 0xeead00 } else { 0xf8b600 },
                        0xd79500,
                        0x774200,
                        Light::Minimize,
                    ),
                )
            },
            |d| d.child(disabled()),
        )
        .when_else(
            matches!(controls, WindowControls::Standard | WindowControls::Settings),
            |d| {
                d.child(
                    lights
                        .tiles
                        .green(light("zoom", 0x35c759, if theme.dark { 0x00ab00 } else { 0x00b513 }, 0x00a72f, 0x004f00, green)),
                )
            },
            |d| d.child(disabled()),
        )
}

// A client press belongs to the frame geometry at mouse-down. Once the
// window moves independently, a queued client release is in a different
// coordinate system. Only drop capture owned by this pending caption.
#[cfg(windows)]
unsafe fn cancel_caption_press(hwnd: windows_sys::Win32::Foundation::HWND) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{GetCapture, ReleaseCapture},
        Shell::{GetWindowSubclass, RemoveWindowSubclass},
    };
    // The HWND also owns capture for selections, scrollbars and traffic
    // lights. A sheet can open during any of those unrelated gestures.
    let mut origin = 0;
    if GetWindowSubclass(hwnd, Some(caption_press), 1, &mut origin) != 0
        && RemoveWindowSubclass(hwnd, Some(caption_press), 1) != 0
    {
        frame::clicks::cancel(hwnd);
        if GetCapture() == hwnd {
            ReleaseCapture();
        }
    }
}

#[cfg(windows)]
unsafe fn capture_header_press(hwnd: windows_sys::Win32::Foundation::HWND, point: (i32, i32)) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{GetCapture, SetCapture},
        Shell::SetWindowSubclass,
    };
    let origin = ((point.1 as u16 as usize) << 16) | point.0 as u16 as usize;
    if !GetCapture().is_null() && GetCapture() != hwnd {
        frame::clicks::cancel(hwnd);
        return;
    }
    if SetWindowSubclass(hwnd, Some(caption_press), 1, origin) == 0 {
        frame::clicks::cancel(hwnd);
        return;
    }
    SetCapture(hwnd);
    if GetCapture() != hwnd {
        cancel_caption_press(hwnd);
    }
}

#[cfg(windows)]
unsafe extern "system" fn caption_press(
    hwnd: windows_sys::Win32::Foundation::HWND,
    msg: u32,
    w: usize,
    l: isize,
    id: usize,
    origin: usize,
) -> isize {
    use windows_sys::Win32::UI::{Input::KeyboardAndMouse::*, Shell::*, WindowsAndMessaging::*};
    match msg {
        // Keep the entire chord on the caption while the primary is
        // down. GPUI releases capture on *any* button-up, and a second
        // down here would open a toolbar menu in the middle of a drag.
        WM_RBUTTONDOWN | WM_RBUTTONUP | WM_MBUTTONDOWN | WM_MBUTTONUP
        | WM_XBUTTONDOWN | WM_XBUTTONUP if w & 1 != 0 && GetCapture() == hwnd => {
            return isize::from(matches!(msg, WM_XBUTTONDOWN | WM_XBUTTONUP));
        }
        WM_KEYDOWN | WM_SYSKEYDOWN if w == VK_ESCAPE as usize => {
            cancel_caption_press(hwnd);
            return 0;
        }
        WM_MOVE | WM_SIZE | WM_DPICHANGED | WM_SHOWWINDOW | WM_CANCELMODE | WM_KILLFOCUS => {
            cancel_caption_press(hwnd);
        }
        WM_MOUSEMOVE | WM_LBUTTONUP
            if (msg == WM_LBUTTONUP || w & 1 != 0) && GetCapture() == hwnd
                && !frame::caption_blocked(hwnd) =>
        {
            // Coordinates are relative to the *current* client origin. Moving
            // by their difference keeps the grab point fixed, even on monitors
            // with negative screen coordinates. Never enter a nested move loop
            // on a release already queued behind this move.
            let x = (l as i16) as i32;
            let y = ((l >> 16) as i16) as i32;
            let dx = x - origin as i16 as i32;
            let dy = y - (origin >> 16) as i16 as i32;
            let dpi = windows_sys::Win32::UI::HiDpi::GetDpiForWindow(hwnd);
            let released = msg == WM_LBUTTONUP;
            if !frame::drag_started(dx, dy, dpi) {
                if !released { return 0; }
                RemoveWindowSubclass(hwnd, Some(caption_press), id);
                let zoom = frame::clicks::finish(hwnd);
                let result = DefSubclassProc(hwnd, msg, w, l);
                if zoom && frame::can_zoom(hwnd) && !frame::caption_blocked(hwnd) {
                    let command = if IsZoomed(hwnd) != 0 { SC_RESTORE } else { SC_MAXIMIZE };
                    PostMessageW(hwnd, WM_SYSCOMMAND, command as usize, 0);
                }
                return result;
            }
            // A moved second press or a retired header owns no window action.
            if !frame::clicks::begin_drag(hwnd) {
                cancel_caption_press(hwnd);
                return if released { DefSubclassProc(hwnd, msg, w, l) } else { 0 };
            }
            // If the physical release overtook this move, leave the window
            // where it is until WM_LBUTTONUP gives us the final displacement.
            // All queued positions then share the same client origin.
            if !released && !frame::primary_held() { return 0; }
            frame::clicks::cancel(hwnd);
            RemoveWindowSubclass(hwnd, Some(caption_press), id);
            let maximized = IsZoomed(hwnd) != 0;
            let grab = (x - dx, y - dy);
            // SC_MOVE can be ignored on a maximized window. Restore and
            // place the original grab under this move before handing off to
            // Windows, just as for a fast drag ending in a queued release.
            let pointer = frame::move_caption(hwnd, grab, (x, y), maximized);
            if let Some(p) = pointer.filter(|_| !released && frame::primary_held()) {
                if GetCapture() == hwnd {
                    ReleaseCapture();
                }
                // Restore, DPI changes and capture release can dispatch
                // messages synchronously. Do not steal a new owner's drag.
                if GetCapture().is_null() && GetForegroundWindow() == hwnd
                    && !frame::caption_blocked(hwnd) && frame::primary_held()
                {
                    let screen = ((p.y as u16 as isize) << 16) | p.x as u16 as isize;
                    return SendMessageW(hwnd, WM_SYSCOMMAND, (SC_MOVE | HTCAPTION) as usize, screen);
                }
            }
            // GPUI must still receive the up to release client capture.
            if !released { return 0; }
        }
        WM_LBUTTONDOWN | WM_LBUTTONUP | WM_CAPTURECHANGED | WM_NCDESTROY => {
            frame::clicks::cancel(hwnd);
            RemoveWindowSubclass(hwnd, Some(caption_press), id);
        }
        _ => {}
    }
    DefSubclassProc(hwnd, msg, w, l)
}

/// WM_NCHITTEST precedes WM_MOUSEMOVE. GPUI 0.2 uses the previous move's
/// hitboxes, but MouseDown has the current position. A client press has
/// GPUI mouse capture. Non-client presses still go to DefWindowProc.
pub(crate) fn draggable(area: gpui::Div) -> gpui::Div {
    let area = area.window_control_area(WindowControlArea::Drag);
    #[cfg(windows)]
    let area = area.on_mouse_down(MouseButton::Left, caption_mouse_down);
    area
}

#[cfg(windows)]
pub(crate) fn caption_mouse_down(event: &gpui::MouseDownEvent, window: &mut Window, cx: &mut gpui::App) {
    use windows_sys::Win32::UI::{
        Input::KeyboardAndMouse::{GetCapture, ReleaseCapture},
        Shell::SetWindowSubclass, WindowsAndMessaging::*,
    };
    if window.is_fullscreen() {
        return;
    }
    let Some(hwnd) = crate::app_icon::native::hwnd(window) else { return };
    let hwnd = hwnd as windows_sys::Win32::Foundation::HWND;
    let word = |p: gpui::Pixels| (f32::from(p) * window.scale_factor()).round() as i32 as u16 as usize;
    let origin = (word(event.position.y) << 16) | word(event.position.x);
    unsafe {
        if GetCapture() != hwnd || frame::caption_blocked(hwnd) { return; }
        let point = (origin as i16 as i32, (origin >> 16) as i16 as i32);
        if event.modifiers != gpui::Modifiers::default() && !frame::clicks::move_handle(hwnd, point) {
            return;
        }
        if frame::clicks::double_click(hwnd, point) && !frame::clicks::waiting_for_zoom(hwnd) {
            let command = if IsZoomed(hwnd) != 0 { SC_RESTORE } else { SC_MAXIMIZE };
            ReleaseCapture();
            if frame::can_zoom(hwnd) {
                PostMessageW(hwnd, WM_SYSCOMMAND, command as usize, 0);
            }
            cx.stop_propagation();
        } else if SetWindowSubclass(hwnd, Some(caption_press), 1, origin) != 0 {
            cx.stop_propagation();
        } else {
            frame::clicks::cancel(hwnd);
        }
    }
}

/// Draggable titlebar spacer that delegates to native Windows `HTCAPTION` (Aero Snap + Drag + Double-click zoom).
pub fn titlebar_drag_spacer() -> impl IntoElement {
    div()
        .flex_1()
        .h_full()
        .map(draggable)
}

/// Positions are logical pixels. Sidebar controls sit in the first pane's
/// header when the sidebar is hidden or docked on the right.
pub fn light_origin(above: bool, compact: bool) -> (f32, f32) {
    match (above, compact) {
        (_, true) => (12., 12.),
        (true, false) => (16., 16.),
        (false, false) => (18., 18.),
    }
}

pub fn tab_width(viewport: f32, count: usize, fill: bool) -> f32 {
    if count == 0 {
        return 0.;
    }
    ((viewport - 6. + (count - 1) as f32) / count as f32)
        .clamp(66., if fill { f32::MAX } else { 242. })
}

/// Match PaneHeader's live inset even when the sidebar only covers part
/// of the window controls. All positions are in logical window points.
pub fn header_leading(top: f32, x: f32, side: crate::config::TabStyle, compact: bool, sidebar_width: f32) -> f32 {
    use crate::config::TabStyle;
    let visible = side.is_sidebar() && sidebar_width > 0.5;
    let base: f32 = if !compact { 8. } else if !visible && x <= 0. { 9. } else { 10. };
    if !side.is_sidebar() || top.abs() >= 16. {
        return base;
    }
    let left = side == TabStyle::Left;
    let origin = if visible && left { sidebar_width } else { 0. };
    let inset = match (compact, visible, left) {
        (true, true, _) => -1.,
        (true, false, _) | (false, true, true) => 0.,
        _ => 8.,
    };
    let controls = if compact { 83. } else { 90. } + if left { 40. } else { 0. };
    // The handle starts 2pt before the padded caption and the icon is 4pt inside it.
    base.max(controls - (origin + inset + x) + 2.)
}

#[test]
fn header_tracks_the_live_sidebar_and_respects_other_rows() {
    use crate::config::TabStyle::*;
    for (compact, limit, collapsed, right) in [(false, 134., 124., 84.), (true, 127., 125., 85.)] {
        assert_eq!(header_leading(0., 0., Left, compact, 0.), collapsed);
        assert_eq!(header_leading(0., 0., Right, compact, 0.), right);
        for width in [0.6, 1., 12., 60., 96., 114.] {
            let x = if compact { width - 1. } else { width };
            assert!((x + header_leading(0., 0., Left, compact, width) + 2. - limit).abs() < 0.01);
        }
        let normal = if compact { 10. } else { 8. };
        assert_eq!(header_leading(0., 0., Left, compact, 145.), normal);
        assert_eq!(header_leading(0., 425., Right, compact, 0.), normal);
        assert_eq!(header_leading(45., 8., Left, compact, 0.), normal);
        assert_eq!(header_leading(0., 0., Above, compact, 0.), if compact { 9. } else { 8. });
    }
}

/// ChromeTitlebarMetrics.liveTrailingInset, in tiled canvas coordinates.
/// Reserve only the part of a top-row header inside the toggle's 40pt band.
pub fn right_toggle_clearance(top: f32, trailing: f32, sidebar_width: f32) -> f32 {
    if top.abs() >= 16. {
        return 0.;
    }
    (40. - trailing - sidebar_width).clamp(0., 34.)
}

#[test]
fn right_toggle_clears_only_the_upper_right_header() {
    assert_eq!(right_toggle_clearance(0., 0., 240.), 0.);
    assert_eq!(right_toggle_clearance(0., 0., 18.), 22.);
    assert_eq!(right_toggle_clearance(0., 0., 0.), 34.);
    assert_eq!(right_toggle_clearance(0., 470., 0.), 0.);
    assert_eq!(right_toggle_clearance(180., 0., 0.), 0.);
}

#[test]
fn mac_toolbar_geometry() {
    assert_eq!(light_origin(true, false), (16., 16.));
    assert_eq!(light_origin(false, false), (18., 18.));
    assert_eq!(light_origin(true, true), (12., 12.));
    assert_eq!(tab_width(840., 1, true), 834.);
    assert_eq!(tab_width(840., 3, false), 242.);
    assert_eq!(tab_width(405., 2, false), 200.);
    assert_eq!(tab_width(100., 10, false), 66.);
    assert_eq!(tab_width(100., 0, false), 0.);
}

/// Draw navigation and stepper glyphs independently of the fallback font.
pub fn chevron(direction: &'static str, span: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let c = bounds.center();
            let r = span / 2.;
            let mut path = gpui::PathBuilder::stroke(px(if span >= 10. { 1.65 } else { 1.35 }));
            let vertex = |x: f32, y: f32| {
                let (u, v) = match direction {
                    "left" => (y, x),
                    "right" => (-y, x),
                    "down" => (x, -y),
                    _ => (x, y),
                };
                c + gpui::point(px(u * r), px(v * r))
            };
            path.move_to(vertex(-1., 0.5));
            path.line_to(vertex(0., -0.5));
            path.line_to(vertex(1., 0.5));
            if let Ok(path) = path.build() {
                window.paint_path(path, window.text_style().color);
            }
        },
    )
    .size(px(span + 2.))
    .flex_shrink_0()
}

/// Draw at logical scale so the toolbar doesn't depend on Windows font fallback.
pub fn symbol(kind: &'static str, ink: Hsla) -> impl IntoElement {
    if matches!(kind, "session-plus" | "globe-plus") {
        return toolbar::glyph(kind, ink, true).into_any_element();
    }
    header_symbol(kind, ink, 1.).into_any_element()
}

pub fn pane_symbol(kind: &'static str, ink: Hsla) -> impl IntoElement {
    if matches!(kind, "session-plus" | "globe-plus") {
        return toolbar::sized_glyph(kind, ink, true, 15.).into_any_element();
    }
    // Optically centre the smaller action glyph between logical pixels.
    scaled_symbol(kind, ink, 0.82, 8.5).into_any_element()
}

pub(crate) fn header_symbol(kind: &'static str, ink: Hsla, scale: f32) -> impl IntoElement {
    scaled_symbol(kind, ink, scale, 9.)
}

fn scaled_symbol(kind: &'static str, ink: Hsla, scale: f32, center_y: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let p = |x: f32, y: f32| {
                bounds.origin + gpui::point(px(9. + scale * (x - 9.)), px(center_y + scale * (y - 9.)))
            };
            let weight = match kind {
                "▤" => 1.0,
                _ => 1.3,
            };
            let mut path = gpui::PathBuilder::stroke(px(weight * scale));
            let rounded = |path:&mut gpui::PathBuilder,x:f32,y:f32,w:f32,h:f32| {
                let r=1.65;
                path.move_to(p(x+r,y));
                path.line_to(p(x+w-r,y));
                path.curve_to(p(x+w,y+r),p(x+w,y));
                path.line_to(p(x+w,y+h-r));
                path.curve_to(p(x+w-r,y+h),p(x+w,y+h));
                path.line_to(p(x+r,y+h));
                path.curve_to(p(x,y+h-r),p(x,y+h));
                path.line_to(p(x,y+r));
                path.curve_to(p(x+r,y),p(x,y));
                path.close();
            };
            let line = |path: &mut gpui::PathBuilder, a, b, c, d| {
                path.move_to(p(a, b));
                path.line_to(p(c, d));
            };
            match kind {
                "reconnect" => {
                    path.move_to(p(14.3, 11.9));
                    path.curve_to(p(9., 15.), p(12.7, 15.));
                    path.curve_to(p(3., 9.), p(3., 15.));
                    path.curve_to(p(9., 3.), p(3., 3.));
                    path.curve_to(p(14.6, 7.), p(13., 3.));
                    path.line_to(p(14.6, 2.5));
                    line(&mut path, 14.6, 7., 10.1, 7.);
                }
                "move-pane" => {
                    for (dx, dy) in [(1., 0.), (-1., 0.), (0., 1.), (0., -1.)] {
                        let x = 9. + dx * 7.;
                        let y = 9. + dy * 7.;
                        line(&mut path, 9., 9., x, y);
                        for sign in [1., -1.] {
                            line(
                                &mut path,
                                x,
                                y,
                                x - 2.8 * dx + sign * dy * 2.8,
                                y - 2.8 * dy + sign * dx * 2.8,
                            );
                        }
                    }
                }
                "app-link" => {
                    line(&mut path, 6., 12., 12., 6.);
                    for sign in [1., -1.] {
                        let q = |x: f32, y: f32| p(9. + sign * x, 9. + sign * y);
                        path.move_to(q(-1., -4.));
                        path.line_to(q(1., -6.));
                        path.curve_to(q(6., -6.), q(3.5, -8.5));
                        path.curve_to(q(6., -1.), q(8.5, -3.5));
                        path.line_to(q(4., 1.));
                    }
                }
                "computer" => {
                    rounded(&mut path,2.5,3.5,13.,9.);
                    line(&mut path,0.5,14.5,17.5,14.5);
                }
                "all-hosts" => {
                    // Three stacked cards, viewed from above.
                    path.move_to(p(1.5,6.));
                    path.line_to(p(9.,2.));
                    path.line_to(p(16.5,6.));
                    path.line_to(p(9.,10.));
                    path.close();
                    for y in [9.,12.] {
                        path.move_to(p(1.5,y));
                        path.line_to(p(9.,y+4.));
                        path.line_to(p(16.5,y));
                    }
                }
                "online-hosts" => {
                    path.move_to(p(9.,1.5));
                    for i in 1..=36 {
                        let a=std::f32::consts::TAU*i as f32/36.;
                        path.line_to(p(9.+7.5*a.sin(),9.-7.5*a.cos()));
                    }
                    path.close();
                    path.move_to(p(4.,10.));
                    path.line_to(p(10.,6.5));
                    path.line_to(p(8.,11.5));
                    path.line_to(p(14.,8.));
                }
                "browser-lock" => {
                    rounded(&mut path, 4.4, 7.6, 9.2, 7.5);
                    path.move_to(p(6., 7.5));
                    path.line_to(p(6., 5.6));
                    path.curve_to(p(9., 2.5), p(6., 2.5));
                    path.curve_to(p(12., 5.6), p(12., 2.5));
                    path.line_to(p(12., 7.5));
                    line(&mut path, 9., 10.6, 9., 12.);
                }
                "browser-compass" => {
                    path.move_to(p(9., 2.));
                    for step in 1..=36 {
                        let a = std::f32::consts::TAU * step as f32 / 36.;
                        path.line_to(p(9. + 7. * a.sin(), 9. - 7. * a.cos()));
                    }
                    path.move_to(p(5.4, 12.6));
                    path.line_to(p(8., 8.));
                    path.line_to(p(12.6, 5.4));
                    path.line_to(p(10., 10.));
                    path.close();
                }
                "globe" => {
                    for radius in [6., 2.6] {
                        path.move_to(p(9., 3.));
                        for step in 1..=32 {
                            let a = std::f32::consts::TAU * step as f32 / 32.;
                            path.line_to(p(9. + radius * a.sin(), 9. - 6. * a.cos()));
                        }
                    }
                    for y in [7., 11.] {
                        line(&mut path, 3.5, y, 14.5, y);
                    }
                }
                "branch" => {
                    line(&mut path, 5., 5., 5., 13.);
                    path.move_to(p(5., 12.));
                    path.curve_to(p(9., 9.), p(5., 9.));
                    path.curve_to(p(13., 5.), p(13., 9.));
                    for (x, y) in [(5., 4.), (13., 4.), (5., 14.)] {
                        path.move_to(p(x - 1.6, y));
                        for (dx, dy, a, b) in [
                            (0., -1., -1., -1.),
                            (1., 0., 1., -1.),
                            (0., 1., 1., 1.),
                            (-1., 0., -1., 1.),
                        ] {
                            path.curve_to(
                                p(x + 1.6 * dx, y + 1.6 * dy),
                                p(x + 1.6 * a, y + 1.6 * b),
                            );
                        }
                    }
                }
                "⌕" => {
                    path.move_to(p(3., 7.5));
                    for (x, y, a, b) in [
                        (7.5, 3., 3., 3.),
                        (12., 7.5, 12., 3.),
                        (7.5, 12., 12., 12.),
                        (3., 7.5, 3., 12.),
                    ] {
                        path.curve_to(p(x, y), p(a, b));
                    }
                    line(&mut path, 10.8, 10.8, 15., 15.);
                }
                "float" => {
                    // The foreground window overlaps the lower right of the rear window.
                    path.move_to(p(4.5, 11.5));
                    path.line_to(p(2.75, 11.5));
                    path.curve_to(p(1.25, 10.), p(1.25, 11.5));
                    path.line_to(p(1.25, 4.25));
                    path.curve_to(p(2.75, 2.75), p(1.25, 2.75));
                    path.line_to(p(11.25, 2.75));
                    path.curve_to(p(12.75, 4.25), p(12.75, 2.75));
                    path.line_to(p(12.75, 6.));
                    rounded(&mut path, 4.5, 6., 12., 9.);
                }
                "minimize" => {
                    rounded(&mut path, 2., 3.5, 14., 11.);
                    line(&mut path, 5., 11.5, 13., 11.5);
                }
                "◉" => {
                    path.move_to(p(1., 9.));
                    for (x, y, a, b) in [
                        (9., 4., 4., 4.),
                        (17., 9., 14., 4.),
                        (9., 14., 14., 14.),
                        (1., 9., 4., 14.),
                    ] {
                        path.curve_to(p(x, y), p(a, b));
                    }
                    for r in [1., 2.5] {
                        path.move_to(p(9. - r, 9.));
                        for (x, y, a, b) in [
                            (0., -1., -1., -1.),
                            (1., 0., 1., -1.),
                            (0., 1., 1., 1.),
                            (-1., 0., -1., 1.),
                        ] {
                            path.curve_to(p(9. + r * x, 9. + r * y), p(9. + r * a, 9. + r * b));
                        }
                    }
                }
                "+" => {
                    line(&mut path, 4., 9., 14., 9.);
                    line(&mut path, 9., 4., 9., 14.);
                }
                "⌘" => {
                    path.move_to(p(6., 6.));
                    for (x, y, dx, dy) in [
                        (6., 6., -1., -1.),
                        (12., 6., 1., -1.),
                        (12., 12., 1., 1.),
                        (6., 12., -1., 1.),
                    ] {
                        path.line_to(p(x, y));
                        path.line_to(p(x + 2. * dx, y));
                        path.curve_to(p(x + 4. * dx, y + 2. * dy), p(x + 4. * dx, y));
                        path.curve_to(p(x + 2. * dx, y + 4. * dy), p(x + 4. * dx, y + 4. * dy));
                        path.curve_to(p(x, y + 2. * dy), p(x, y + 4. * dy));
                        path.line_to(p(x, y));
                    }
                    path.line_to(p(6., 6.));
                }
                ">_" => {
                    path.move_to(p(3., 4.));
                    path.line_to(p(8., 9.));
                    path.line_to(p(3., 14.));
                    line(&mut path, 9., 14., 15., 14.);
                }
                "▤" => {
                    line(&mut path, 4.5, 2.5, 13.5, 2.5);
                    line(&mut path, 3.5, 4.5, 14.5, 4.5);
                    rounded(&mut path, 3., 6.5, 12., 9.);
                }
                "◧" | "◨" | "◫" | "⬓" => {
                    rounded(&mut path, 2., 3.6, 14., 10.8);
                    if kind == "⬓" {
                        line(&mut path, 2., 9., 16., 9.);
                    } else {
                        let x = match kind { "◧" => 7., "◨" => 11., _ => 9. };
                        line(&mut path, x, 3.6, x, 14.4);
                    }
                }
                _ => return,
            }
            if let Ok(path) = path.build() {
                window.paint_path(path, ink);
            }
        },
    )
    .size(px(18.))
    .flex_shrink_0()
}

/// GPUI 0.2 on Windows implements zoom() as SW_MAXIMIZE only.
pub fn toggle_zoom(window: &Window) {
    #[cfg(windows)]
    if window.is_maximized() {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindowAsync, SW_RESTORE};
        if let Ok(handle) = HasWindowHandle::window_handle(window) {
            if let RawWindowHandle::Win32(win) = handle.as_raw() {
                // The borrowed handle belongs to this live GPUI window.
                unsafe {
                    ShowWindowAsync(win.hwnd.get() as *mut _, SW_RESTORE);
                }
            }
        }
        return;
    }
    window.zoom_window();
}

// Same 900 ms cycle and 120-degree spacing as WorkspaceView.WorkingDots.
fn dot_opacity(i: usize, phase: f32) -> f32 {
    0.3 + 0.7
        * ((phase - i as f32 / 3.) * std::f32::consts::TAU)
            .cos()
            .max(0.)
}

// WorkingDotsView uses 36 linear keyframes per 900 ms. Keep the clock
// shared across windows, including when a tab reappears after hover.
const DOT_STEP: u128 = 25_000_000;
fn working_opacity(index: usize, nanos: u128) -> f32 {
    let position = (nanos % (36 * DOT_STEP)) as f32 / DOT_STEP as f32;
    let i = position.floor();
    let a = dot_opacity(index, i / 36.);
    a + (dot_opacity(index, (i + 1.) / 36.) - a) * (position - i)
}

#[cfg(all(windows, feature = "visual-tests"))]
thread_local! {
    pub(crate) static DOT_SAMPLE: std::cell::Cell<Option<u128>> = const { std::cell::Cell::new(None) };
}

// DeckWorkingDotsNSView keeps animating behind another window. Sample
// once per sidebar paint, including pinned copies. Clipped rows never
// request a frame and all visible rows share one background wake-up.
#[derive(Clone, Default)]
pub(crate) struct DeckDots {
    sample: std::rc::Rc<std::cell::OnceCell<u128>>,
    pending: std::rc::Rc<std::cell::Cell<bool>>,
}

impl DeckDots {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(crate) fn last_sample(&self) -> Option<u128> {
        self.sample.get().copied()
    }

    pub(crate) fn begin_frame(&mut self) {
        self.sample = Default::default();
    }

    pub(crate) fn render(&self, ink: Hsla, paused: bool) -> impl IntoElement {
        dots(ink, paused, Some(self.clone()))
    }

    fn time(&self, window: &Window, cx: &mut gpui::App) -> u128 {
        *self.sample.get_or_init(|| {
            #[cfg(windows)]
            if !crate::app_icon::native::hwnd(window)
                .is_some_and(crate::workspace_view::terminal_window_visible)
            {
                return 0;
            }
            let now = dot_time();
            if window.is_window_active() {
                window.request_animation_frame();
            } else if !self.pending.replace(true) {
                // Wake at the next of the 36 keyframes in the 900 ms cycle.
                let delay = std::time::Duration::from_nanos((DOT_STEP - now % DOT_STEP) as u64);
                let pending = self.pending.clone();
                let view = window.current_view();
                window.spawn(cx, async move |cx| {
                    cx.background_executor().timer(delay).await;
                    pending.set(false);
                    let _ = cx.update(|w, cx| {
                        if !w.is_window_active() {
                            cx.notify(view);
                        }
                    });
                }).detach();
            }
            now
        })
    }
}

fn dot_time() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

pub fn working_dots(ink: Hsla, paused: bool) -> impl IntoElement {
    dots(ink, paused, None)
}

fn dots(ink: Hsla, paused: bool, deck: Option<DeckDots>) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, cx| {
            if !window.content_mask().bounds.intersects(&bounds) {
                return;
            }
            let sample = (paused || (deck.is_none() && !window.is_window_active()) || crate::config::reduce_motion())
                .then_some(0);
            #[cfg(all(windows, feature = "visual-tests"))]
            let sample = sample.or_else(|| DOT_SAMPLE.get());
            let time = sample.unwrap_or_else(|| match &deck {
                Some(clock) => clock.time(window, cx),
                None => {
                    window.request_animation_frame();
                    dot_time()
                }
            });
            for index in 0..3 {
                let mut color = ink;
                color.a *= working_opacity(index, time);
                let rect = gpui::Bounds::new(
                    bounds.origin + gpui::point(px(index as f32 * 5.5), px(3.5)),
                    gpui::size(px(3.), px(3.)),
                );
                window.paint_quad(gpui::fill(rect, color).corner_radii(px(1.5)));
            }
        },
    )
    .w(px(14.))
    .h(px(10.))
    .flex_shrink_0()
}

#[test]
fn mac_working_dots_have_three_staggered_peaks() {
    for i in 0..3 {
        let phase = i as f32 / 3.;
        assert_eq!(dot_opacity(i, phase), 1.);
        assert_eq!(dot_opacity((i + 1) % 3, phase), 0.3);
        assert!((dot_opacity(i, phase + 1.) - dot_opacity(i, phase)).abs() < 0.0001);
    }
}

#[test]
fn working_dots_share_the_mac_keyframes_after_suspending() {
    let epoch = 977_616_000_000_000_000u128;
    for i in 0..3 {
        let peak = i as u128 * 300_000_000;
        assert_eq!(working_opacity(i, epoch + peak), 1.);
        let a = working_opacity(i, peak);
        let b = working_opacity(i, peak + 25_000_000);
        let mid = working_opacity(i, peak + 12_500_000);
        assert!((mid - (a + b) / 2.).abs() < 0.00001);
        assert_eq!(working_opacity(i, peak + 900_000_000), a);
    }
}

#[test]
fn menu_navigation_skips_separators_and_disabled_actions() {
    use AppMenuCategory::*;
    use AppMenuItemSpec as Item;
    assert_eq!(Edit.adjacent(true), View);
    assert_eq!(View.adjacent(true), Window);
    assert_eq!(Pane.parent(), Some(View));
    for child in [Scheme, Tabs, Panes, Interface] {
        assert_eq!(child.parent(), Some(Customize));
        assert_eq!(child.parent().and_then(AppMenuCategory::parent), Some(View));
        assert!(!AppMenuCategory::ALL.contains(&child));
    }
    assert_eq!(Find.adjacent(false), Edit);
    assert!(!AppMenuCategory::ALL.contains(&Find));
    let editing = [
        Item::unavailable("Undo", "Ctrl+Z"),
        Item::sep(),
        Item::branch(Find),
    ];
    assert_eq!(Item::navigate(&editing, None, true), Some(2));
    assert_eq!(Item::navigate(&editing, Some(2), false), Some(2));
    assert_eq!(Window.adjacent(true), Help);
    assert_eq!(Help.adjacent(true), Fugue);
    assert_eq!(Fugue.adjacent(false), Help);
    assert_eq!(Help.adjacent(false), Window);
    let mut disabled = Item::action("Minimize", "", AppCommand::MinimizeWindow);
    disabled.enabled = false;
    let items = [
        disabled,
        Item::action("Zoom", "", AppCommand::ZoomWindow),
        Item::sep(),
        Item::action("Settings", "", AppCommand::OpenSettings),
    ];
    assert_eq!(Item::navigate(&items, None, true), Some(1));
    assert_eq!(Item::navigate(&items, Some(1), true), Some(3));
    assert_eq!(Item::navigate(&items, Some(3), true), Some(1));
    assert_eq!(Item::navigate(&items, Some(1), false), Some(3));
    assert_eq!(Item::navigate(&items[..1], Some(0), false), None);
    assert_eq!(Item::navigate(&[], None, false), None);
}
