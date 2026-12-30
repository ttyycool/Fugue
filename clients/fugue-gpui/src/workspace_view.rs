mod about;
mod help;
mod tab_attention;
mod tab_icons;
mod tab_drag;
mod tab_motion;
mod tab_launch;
mod tab_input;
mod tab_preview;
mod tab_menu;
mod session_header;
mod sidebar_activity;
mod sidebar_footer;
mod sidebar_hosts;
mod sidebar_resize;
mod window_size;
mod tearoff;
mod divider;
mod activity_panel;
mod activity_badge;
use tab_menu::toolbar;
mod palette_results;
mod pane_actions;
mod pane_behavior;
mod pane_border;
mod pane_motion;
mod pane_drag;
mod pane_header;
mod pane_material;
mod shortcut_tip;
use shortcut_tip::ChromeControl;
mod update_notice;
mod command_notice;
mod window_menu;
use crate::model::Direction;
use pane_actions::PaneActions;
mod choices;
mod value_page;
mod close_prompt;
use close_prompt::{Scope as CloseScope,quit_alert};
mod font_ui;
mod host_palette;
mod link_ui;
#[cfg(all(test, windows))]
pub(crate) use host_palette::probe_server_move;
#[cfg(all(test, windows))]
pub(crate) use session_switcher::probe_named_session;
pub(crate) mod desktop;
mod shared_preferences;
mod developer_ui;
mod diagnostics;
mod agents_settings;
use agents_settings::{ReturnAction, SendShortcut};
mod deck;
pub(crate) use diagnostics::ProcessLog;
mod find;
mod gestures;
mod history;
mod host_registry;
mod hotkey;
mod interface_ui;
mod notification_ui;
mod terminal_notice;
mod ui_requests;
mod session_sync;
mod session_launch;
mod menu_motion;
mod pane_menu;
mod pane_transfer;
mod paste_ui;
mod path_browser;
mod path_catalog;
#[cfg(windows)]
mod reconnect_events;
mod local_reconnect;
mod relay_ui;
mod selection_ui;
mod sequence_ui;
mod server_ui;
pub(crate) mod server_window;
mod session_directory;
mod session_switcher;
mod settings_art;
mod settings_input;
mod settings_line;
mod settings_search;
mod settings_split;
mod settings_picker;
mod settings_switch;
mod keymap;
mod shortcut_ui;
mod onboarding;
mod permissions;
mod terminal_mouse;
mod theme_ui;
mod theme_import;
use crate::notifications::{Channel, Status, Tone};
mod caption;
mod floating_ui;
mod mirrors;
mod presentation;
mod restore;
use crate::chrome::{
    render_traffic_lights, symbol, titlebar_drag_spacer,
    AppCommand, AppMenuCategory, AppMenuItemSpec, TrafficLights,
};
use crate::config::Motion;
use crate::config::{
    CursorStyle, FuguePreferences, PaneStyle, RemoteHostKind, RemoteHostRecord, TabStyle,
};
use crate::floating::{LayerCorners, Rect};
use crate::language::Language;
use crate::model::{PaneLayout, RemoteHostRuntime, RemoteHostStatus, SessionModel, SplitAxis};
use crate::remote::{ClientNotification, FugueClient, ParsedRemoteAddress, ServerInfoSummary};
use crate::terminal::{TerminalCanvasElement, TerminalCanvasMetrics, TerminalPane};
use crate::theme::FugueTheme;
use crate::tray::{FugueTray, TrayAction};
use fugue_protocol::{BlockActivity, Phase, SessionSnapshot};
use gpui::prelude::*;
use gpui::{
    div, hsla, px, rgb, ClipboardItem, Context, ElementInputHandler, EntityInputHandler,
    FocusHandle, Focusable, FontWeight, Hsla, KeyDownEvent, MouseButton, MouseDownEvent,
    MouseMoveEvent, MouseUpEvent, Pixels, Point, ScrollDelta, ScrollWheelEvent, SharedString,
    UTF16Selection, Window,
};
use std::collections::HashMap;
use std::ops::Range;
use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;
use uuid::Uuid;

// WorkspaceView overlays RightClickMenuCatcher on the entire title and
// pane header. Capture before a child can arm a button or a native drag.
fn header_context_click(e: &MouseDownEvent) -> bool {
    e.button == MouseButton::Right || (e.button == MouseButton::Left && e.modifiers.control)
}

// NSMenu tracks the button that opened the menu, even after Control is
// released. A later primary press inside the menu starts a new gesture.
#[derive(Clone, Default, PartialEq, Eq)]
enum MenuPress {
    #[default]
    Idle,
    Context(MouseButton, Option<std::rc::Rc<std::cell::Cell<bool>>>),
    Primary,
}

impl MenuPress {
    fn workspace_context(
        button: MouseButton,
        window: &Window,
        cx: &mut Context<FugueWorkspace>,
    ) -> Self {
        #[cfg(windows)]
        if let Some(hwnd) = crate::app_icon::native::hwnd(window) {
            let mut live = None;
            if let Some(cancelled) = crate::chrome::capture_buttons(hwnd, button, &mut live) {
                cx.spawn(async move |owner, cx| {
                    if cancelled.await.is_ok() {
                        let _ = owner.update(cx, |v, cx| {
                            // A key, a new row press or another menu may now own input.
                            let interrupted = match &v.overlay {
                                ActiveOverlay::TabMenu(m) => m.press.interrupted(),
                                ActiveOverlay::PaneMenu(m) => m.press.interrupted(),
                                _ => false,
                            };
                            if interrupted {
                                v.dismiss_app_menu(true);
                                cx.notify();
                            }
                        });
                    }
                }).detach();
            }
            return Self::Context(button, live);
        }
        #[cfg(not(windows))]
        let _ = (window, cx);
        Self::Context(button, None)
    }

    fn interrupted(&self) -> bool {
        matches!(self, Self::Context(_, Some(live)) if !live.get())
    }

    fn finish(&mut self, button: MouseButton) -> Self {
        let expected = match *self {
            Self::Idle => return Self::Idle,
            Self::Primary => MouseButton::Left,
            // A queued up can arrive before the cancellation task. Leave
            // the interrupted press in place for that task to dismiss.
            Self::Context(..) if self.interrupted() => return Self::Idle,
            Self::Context(button, _) => button,
        };
        if button == expected { std::mem::take(self) } else { Self::Idle }
    }

    fn release(&mut self, button: MouseButton, position: Point<Pixels>, anchor: Point<Pixels>) -> bool {
        match self.finish(button) {
            Self::Idle => false,
            Self::Primary => true,
            Self::Context(..) => {
                // A menu clamped against a window edge can open under the cursor.
                let delta = position - anchor;
                f32::from(delta.x).hypot(f32::from(delta.y)) > 4.
            }
        }
    }
}

// Only matching primary down/up events activate these controls. GPUI's
// generic click can otherwise complete a left press on a middle release.
trait PrimaryAction {
    fn primary_action(
        self,
        control: ChromeControl,
        cx: &Context<FugueWorkspace>,
        activate: impl Fn(&mut FugueWorkspace, &mut Window, &mut Context<FugueWorkspace>) + 'static,
    ) -> Self where Self: Sized {
        self.primary_action_if(control, cx, |_| true, activate)
    }

    fn primary_action_if(
        self,
        control: ChromeControl,
        cx: &Context<FugueWorkspace>,
        inside: impl Fn(gpui::Point<Pixels>) -> bool + Clone + 'static,
        activate: impl Fn(&mut FugueWorkspace, &mut Window, &mut Context<FugueWorkspace>) + 'static,
    ) -> Self;
}

impl PrimaryAction for gpui::Stateful<gpui::Div> {
    fn primary_action_if(
        self,
        control: ChromeControl,
        cx: &Context<FugueWorkspace>,
        inside: impl Fn(gpui::Point<Pixels>) -> bool + Clone + 'static,
        activate: impl Fn(&mut FugueWorkspace, &mut Window, &mut Context<FugueWorkspace>) + 'static,
    ) -> Self {
        let start = inside.clone();
        self.on_mouse_down(MouseButton::Left, cx.listener(move |v, e: &gpui::MouseDownEvent, _w, cx| {
            v.chrome_press = start(e.position).then_some(control);
            #[cfg(windows)]
            if v.chrome_press.is_some() {
                v.watch_control_press(_w, cx);
            }
            if control.shows_press() {
                cx.notify();
            }
            cx.stop_propagation();
        }))
        .on_mouse_up(MouseButton::Left, cx.listener(move |v, e: &gpui::MouseUpEvent, w, cx| {
            #[cfg(windows)]
            v.finish_control_capture(cx);
            let held = v.chrome_press.take();
            if held.is_some_and(ChromeControl::shows_press) {
                cx.notify();
            }
            if held == Some(control) && inside(e.position) {
                cx.stop_propagation();
                if let ChromeControl::Find(id, action) = control {
                    if !v.current_find_control(id, action) {
                        return;
                    }
                }
                activate(v, w, cx);
            }
        }))
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SettingsTab {
    AgentsGeneral,
    Server,
    Search,
    PaneBehavior,
    Interface,
    Themes,
    Terminal,
    AdvancedFont,
    RemoteHosts,
    Integrations,
    AgentCommands,
    Schedules,
    Shortcuts,
    Developer,
    Notifications,
    Activity(Status),
}

impl SettingsTab {
    const ALL: [SettingsTab; 9] = [
        SettingsTab::Interface,
        SettingsTab::Themes,
        SettingsTab::Terminal,
        SettingsTab::Shortcuts,
        SettingsTab::Integrations,
        SettingsTab::Schedules,
        SettingsTab::RemoteHosts,
        SettingsTab::Notifications,
        SettingsTab::Developer,
    ];

    fn server_page(self) -> bool {
        matches!(self, Self::Server | Self::Integrations | Self::AgentCommands | Self::Schedules | Self::RemoteHosts)
    }

    fn label(self) -> &'static str {
        match self {
            SettingsTab::AgentsGeneral => "General",
            SettingsTab::Server => "Server",
            SettingsTab::Search => "Search",
            SettingsTab::PaneBehavior => "Pane Behavior",
            SettingsTab::Interface => "Interface",
            SettingsTab::Themes => "Themes",
            SettingsTab::Terminal => "Terminal",
            SettingsTab::AdvancedFont => "Advanced Font Settings",
            SettingsTab::RemoteHosts => "Remote Hosts",
            SettingsTab::Integrations => "Integrations",
            SettingsTab::AgentCommands => "Agent Commands",
            SettingsTab::Schedules => "Scheduled Tasks",
            SettingsTab::Shortcuts => "Shortcuts",
            SettingsTab::Notifications => "Notifications",
            SettingsTab::Activity(s) => s.name(),
            SettingsTab::Developer => "Developer",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ValuePage {
    Theme(bool),
    Preference(crate::palette_options::Setting),
    Blink,
    Pane(Uuid),
    Tab(Uuid),
    Session,
    FontSize,
}

impl ValuePage {
    fn title(self) -> &'static str {
        match self {
            Self::Preference(s) => s.chip(),
            Self::Theme(_) => "Theme",
            Self::Blink => "Cursor Blink Interval",
            Self::Pane(_) => "Rename Pane",
            Self::Tab(_) => "Rename Tab",
            Self::Session => "Rename Session",
            Self::FontSize => "Terminal Font Size",
        }
    }

    fn font_size(value: &str) -> Option<f32> {
        let text = value.trim().to_ascii_lowercase();
        let number = text.strip_suffix("pt").unwrap_or(&text).trim_end();
        if !number.bytes().all(|b| b.is_ascii_digit() || b == b'.') {
            return None;
        }
        number.parse::<f32>().ok().filter(|n| (8.0..=64.0).contains(n))
    }
}

const BLINK_PRESETS: [(&str, u16); 4] = [("Off", 0), ("Fast", 250), ("Normal", 500), ("Slow", 750)];

fn blink_interval(query: &str) -> Option<u16> {
    let input = query.trim().to_ascii_lowercase();
    let body = input.strip_suffix("ms").unwrap_or(&input).trim_end();
    if !body.bytes().all(|c| c.is_ascii_digit() || c == b'.' || c == b'-') {
        return None;
    }
    let n = body.parse::<f64>().ok()?;
    (n.fract() == 0. && (0.0..=2000.).contains(&n)).then_some(n as u16)
}

enum ActiveOverlay {
    InlineSession { id: Uuid, text: String },
    Relay(relay_ui::Page),
    PaneMenu(pane_menu::Menu),
    TabMenu(tab_menu::Menu),
    Shortcuts,
    Choices(choices::Choices),
    Find {
        query: String,
        pane: Uuid,
    },
    Value {
        page: ValuePage,
        text: String,
        selected: usize,
    },
    None,
    AppMenu(AppMenuCategory, Option<usize>),
    CommandPalette {
        query: String,
        selected: usize,
    },
    SessionSwitcher {
        query: String,
        pressed: Option<session_switcher::Button>,
        selected: Option<usize>,
        anchor: Option<(f32, f32)>,
    },
    Hosts(host_palette::Page),
    // None brings the settings window forward without changing its route.
    Settings(Option<SettingsTab>),
    EditHost(Uuid),
}

impl ActiveOverlay {
    fn input_query<'a>(&'a self, shortcuts: &'a shortcut_ui::Editor) -> Option<&'a str> {
        if matches!(self, Self::Shortcuts) {
            return (!shortcuts.busy()).then_some(&shortcuts.filter);
        }
        self.query_line()
    }

    fn query_line(&self) -> Option<&str> {
        match self {
            Self::Relay(page) => Some(&page.query),
            Self::Choices(c) => Some(&c.query),
            Self::Hosts(page) => Some(&page.query),
            Self::Find { query, .. }
            | Self::InlineSession { text:query, .. }
            | Self::Value { text:query, .. }
            | Self::CommandPalette { query, .. }
            | Self::SessionSwitcher { query, .. } => Some(query),
            _ => None,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HostOrigin {
    Saved,
    Editor,
    Add,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HostSession {
    Attach,
    OpenFirst,
    Create,
}

enum AsyncEvent {
    Structure(session_sync::Change),
    TerminalNotice(Option<Uuid>,String,crate::terminal::notices::Notice),
    RelayChanged,
    SessionOrder(Option<Uuid>, Vec<String>),
    TabOrder(Option<Uuid>, String, Vec<String>),
    TabUpdate(crate::model::TabUpdate),
    SessionStart(crate::session_clear::SessionStart),
    SessionEditFailed(session_header::Rejected, String),
    SessionLabel(Option<Uuid>, String, String),
    RegistryChanged,
    SettingsChanged(String),
    RegistryResult(std::sync::Weak<FugueClient>, anyhow::Result<crate::remote::RegistrySnapshot>),
    Activity {
        host: Option<Uuid>,
        block: String,
        update: Box<BlockActivity>,
    },
    RemoteSessions {
        id: Uuid,
        request: Uuid,
        sessions: anyhow::Result<Vec<String>>,
    },
    RemoteConnected {
        attempt: Uuid,
        origin: HostOrigin,
        selection: session_launch::Selection,
        record: RemoteHostRecord,
        client: Arc<FugueClient>,
        info: ServerInfoSummary,
        sessions: Vec<SessionSnapshot>,
        notif_rx: tokio::sync::mpsc::UnboundedReceiver<ClientNotification>,
        requested: HostSession,
    },
    RemoteConnectFailed {
        attempt: Uuid,
        host_id: Uuid,
        error: String,
    },
    RemoteDisconnected {
        source: std::sync::Weak<FugueClient>,
        host_id: Uuid,
        reason: String,
    },
}

#[derive(Debug, Clone, Default)]
pub struct LaunchArgs {
    pub connect_address: Option<String>,
    pub connect_token: Option<String>,
    pub force_light: Option<bool>,
    pub open_app_menu: bool,
    pub open_add_remote: bool,
    pub open_settings: bool,
    pub server_settings: bool,
    pub show_window: bool,
    pub server_jump: Option<server_window::Jump>,
    pub new_session: bool,
}

// A release build on Windows must never turn a persistent terminal into
// a child of this GUI. The macOS debug build keeps the direct PTY fallback.
fn allows_direct_pty() -> bool {
    !cfg!(windows) || cfg!(debug_assertions)
}

fn local_pty_forced() -> bool {
    cfg!(windows) && cfg!(debug_assertions)
        && std::env::var_os("FUGUE_USE_LOCAL_PTY").is_some_and(|s| s == "1")
}

impl LaunchArgs {
    // Showing the app should reuse an existing session. The tray's New
    // commands request exactly one fresh session, even on the first window.
    fn attach_sessions(
        &self,
        client: &Arc<FugueClient>,
        sessions: &mut Vec<SessionModel>,
        restoring: bool,
    ) -> anyhow::Result<Option<Uuid>> {
        let mut created_session = None;
        // A failed enumeration cannot establish that a saved session has ended.
        let state = client.fetch_state()?;
        for snap in &state.sessions {
            match SessionModel::from_server_snapshot(snap, client.clone()) {
                Ok(sess) => sessions.push(sess),
                Err(error) if restoring => return Err(error),
                Err(error) => tracing::warn!("Unable to attach terminal: {error}"),
            }
        }
        if !restoring && (sessions.is_empty() || self.new_session) {
            let name = sessions.is_empty().then_some("Local");
            let created = client.create_session(name, None, 100, 30)?;
            let sess = SessionModel::from_server_snapshot(&created, client.clone())?;
            created_session = Some(sess.id);
            sessions.push(sess);
        }
        Ok(created_session)
    }
}

#[cfg(all(test, windows))]
pub(crate) fn probe_tray_sessions(client: &Arc<FugueClient>) {
    let show = LaunchArgs::default();
    let mut sessions = Vec::new();
    let original = show
        .attach_sessions(client, &mut sessions, false)
        .unwrap()
        .unwrap();
    assert_eq!(sessions.len(), 1);
    sessions.clear();
    assert_eq!(
        show.attach_sessions(client, &mut sessions, false).unwrap(),
        None
    );
    assert_eq!(sessions.len(), 1);
    assert_eq!(sessions[0].id, original);
    sessions.clear();
    let create = LaunchArgs {
        new_session: true,
        ..Default::default()
    };
    let active = create
        .attach_sessions(client, &mut sessions, false)
        .unwrap()
        .unwrap();
    assert_ne!(active, original);
    assert_eq!(sessions.len(), 2);
    assert_eq!(sessions[1].id, active);
    for session in sessions {
        client.destroy_session(&format!("session:{}", session.id));
    }
}

#[derive(Clone, Copy)]
enum ResizeDrag {
    Layer(floating_ui::Drag),
    Sidebar(sidebar_resize::Drag),
    Split(divider::Drag),
}

use mirrors::TabDrag;

// Like paneGeometryRevision on macOS, a press belongs to the arrangement
// under the pointer at mouse-down, including changes from another window.
#[derive(Clone, Copy, PartialEq)]
struct HeaderLayout {
    style: (bool, PaneStyle, TabStyle),
    sidebar: Option<(f32, sidebar_activity::Mode)>,
    hidden_tabs: u16,
    hidden_panes: u16,
}

impl HeaderLayout {
    fn new(prefs: &FuguePreferences, mode: sidebar_activity::Mode) -> Self {
        Self {
            style: (prefs.show_pane_headers, prefs.pane_style, prefs.tab_style),
            sidebar: (prefs.tab_style.is_sidebar() && prefs.sidebar_visible)
                .then_some((prefs.sidebar_width, mode)),
            // Compare sets, without copying the preference vectors on every frame.
            hidden_tabs: prefs.hidden_tab_buttons.iter().fold(0, |mask, b| mask | (1 << *b as u8)),
            hidden_panes: prefs.hidden_pane_buttons.iter().fold(0, |mask, b| mask | (1 << *b as u8)),
        }
    }
}

pub struct FugueWorkspace {
    prefs: FuguePreferences,
    sessions: Vec<SessionModel>,
    active_session: Uuid,
    local_server: Option<Arc<FugueClient>>,
    guides: HashMap<Uuid, onboarding::Guide>,
    guide_skill: onboarding::Skill,
    permission_source: Option<gpui::WeakEntity<permissions::Monitor>>,
    guide_permissions: Option<gpui::Entity<permissions::Monitor>>,
    local_server_info: Option<ServerInfoSummary>,
    server_update: Option<diagnostics::Update>,
    remote_hosts: Vec<RemoteHostRuntime>,
    registry: std::rc::Rc<std::cell::RefCell<host_registry::Registry>>,
    overlay: ActiveOverlay,
    filter_focused: bool,
    filter_query: String,
    footer: sidebar_footer::State,
    toolbar: toolbar::State,
    tips: shortcut_tip::Tips,
    chrome_press: Option<ChromeControl>,
    #[cfg(windows)]
    control_capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
    session_headers: session_header::State,
    activity_panel: activity_panel::State,
    activity_sidebar: sidebar_activity::State,
    host_sections: sidebar_hosts::State,
    tab_attention: tab_attention::Timeline,
    tab_preview: tab_preview::Preview,
    lights: TrafficLights,
    gesture: gestures::Gesture,
    #[cfg(windows)]
    size_limit: window_size::native::State,
    scroller: history::Scroller,
    sidebar_motion: Option<(std::time::Instant, f32)>,
    sidebar_fraction: f32,
    resizing: Option<ResizeDrag>,
    hovered_tab: Option<Uuid>,
    settings_window: Option<gpui::WindowHandle<SettingsWindow>>,
    settings_page: SettingsTab,
    settings_split: settings_split::Split,
    developer: developer_ui::Page,
    settings_back: Vec<SettingsTab>,
    settings_forward: Vec<SettingsTab>,
    settings_pressed: Option<bool>,
    settings_category_press: Option<SettingsTab>,
    search: settings_search::Search,
    window_active: bool,
    terminal_focus: crate::terminal::TerminalFocus,
    presented_grids: crate::terminal::PresentedGrids,
    switches: settings_switch::Controls,
    themes: theme_ui::Picker,
    imports: theme_import::Imports,
    app_icon: crate::app_icon::WindowIcon,
    interface: interface_ui::State,
    font_ui: font_ui::State,
    services: server_ui::State,
    // Workspace sheets live independently of the optional Settings window.
    workspace_host: Option<Box<server_ui::State>>,
    host_buttons: settings_switch::Buttons,
    path_panel: Option<gpui::WindowHandle<path_browser::Panel>>,
    sequence: Option<sequence_ui::Pending>,
    keymap:keymap::State,
    settings_editor: shortcut_ui::Editor,
    palette_editor: shortcut_ui::Editor,
    relay_history: Vec<(Uuid, Uuid)>,
    palette_return: Option<(String, usize)>,
    menu_scroll: gpui::ScrollHandle,
    pane_menu_scroll: gpui::ScrollHandle,
    find_bars: HashMap<Uuid, find::Bar>,
    palette_query: settings_line::Line,
    palette_blink: settings_line::CaretTimer,
    palette_mouse: Option<Point<Pixels>>,
    menu_mouse: Option<Point<Pixels>>,
    menu_keys: settings_picker::Tracking,
    menu_motion: menu_motion::State,
    native_title: String,
    menu_windows: Vec<window_menu::Entry>,
    menu_find: Option<(Uuid, String)>,
    palette_material: crate::palette_material::Material,
    palette_transition: host_palette::Transition,
    pane_border: pane_border::Ring,
    pane_drag: pane_drag::State,
    header_layout: Option<HeaderLayout>,
    pane_motion: pane_motion::State,
    floating_bar: floating_ui::Taskbar,
    float_motion: Option<floating_ui::Lift>,
    blink: crate::terminal::cursor::Blink,
    cursor_overlay: crate::cursor_effect::Overlay,
    focus_handle: FocusHandle,
    pane_metrics: HashMap<Uuid, Arc<Mutex<TerminalCanvasMetrics>>>,
    selection_drag: Option<selection_ui::Drag>,
    reported_left: Option<crate::terminal::MousePress>,
    auxiliary: terminal_mouse::Auxiliary,
    copy_shine: HashMap<Uuid, selection_ui::Shine>,
    #[cfg(feature = "visual-tests")]
    fixture_copy: Option<String>,
    #[cfg(feature = "visual-tests")]
    fixture_copy_progress: Option<f32>,
    ime_preedit: Option<crate::terminal::ime::Preedit>,
    last_rendered_revs: HashMap<Uuid, u64>,
    async_tx: mpsc::Sender<AsyncEvent>,
    async_rx: std::rc::Rc<mpsc::Receiver<AsyncEvent>>,
    structures: session_sync::Updates,
    tab_launches: tab_launch::Pending,
    session_launches: session_launch::Pending,
    mirrors: mirrors::Group,
    tab_drag: tab_drag::State,
    retiring_tab: Option<tearoff::Retiring>,
    tab_strip: tab_motion::Strip,
    sidebar_strips: HashMap<Uuid, tab_motion::Strip>,
    tab_input: tab_input::State,
    tab_press: std::rc::Rc<std::cell::Cell<gpui::Point<Pixels>>>,
    content_reveal_started: Option<std::time::Instant>,
    links: link_ui::Links,
    window_id: gpui::WindowId,
    restore_frame: restore::Frame,
    restore_entity: gpui::EntityId,
    close_prompt: Option<close_prompt::Request>,
    closing_prompt: Option<close_prompt::Dismissal>,
    #[cfg(windows)]
    native_drop: paste_ui::drop_target::Site,
    paste_prompt: Option<paste_ui::Request>,
    closing_paste: Option<paste_ui::Dismissal>,
    close_anchors: close_prompt::Anchors,
    close_controls: close_prompt::Anchors,
    update_notice: update_notice::Transition,
    command_notice: command_notice::Notice,
    recovery: restore::restart::Notice,
    status_toast: Option<(String, std::time::Instant)>,
}

impl Focusable for FugueWorkspace {
    fn focus_handle(&self, _cx: &gpui::App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl EntityInputHandler for FugueWorkspace {
    fn text_for_range(
        &mut self,
        range: Range<usize>,
        adjusted_range: &mut Option<Range<usize>>,
        _window: &mut Window,
        _cx: &mut Context<Self>,
    ) -> Option<String> {
        if self.imports.alert(false) { return None; }
        if self.workspace_host.is_some() {
            let (line, value, secret) = self.workspace_host_line()?;
            return (!secret).then(|| line.substring(value, range, adjusted_range));
        }
        if let Some(query) = self.text_query() {
            return Some(self.input_line().substring(query, range, adjusted_range));
        }
        Some(self.ime_preedit.as_ref()?.substring(range, adjusted_range))
    }

    fn selected_text_range(
        &mut self,
        _ignore_disabled_input: bool,
        _window: &mut Window,
        _cx: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        if self.imports.alert(false) { return None; }
        if let Some(query) = self.text_query() {
            return Some(self.input_line().platform_selection(query));
        }
        if self.workspace_host.is_some() { return None; }
        Some(UTF16Selection {
            range: self.ime_preedit.as_ref().map_or(0..0, |mark| mark.selection.clone()),
            reversed: false,
        })
    }

    fn marked_text_range(
        &self,
        _window: &mut Window,
        _cx: &mut Context<Self>,
    ) -> Option<Range<usize>> {
        if self.imports.alert(false) { return None; }
        #[cfg(windows)]
        if crate::terminal::ime::ended(_window) { return None; }
        if let Some(query) = self.text_query() {
            return self.input_line().marked(query);
        }
        if self.workspace_host.is_some() { return None; }
        let mark = self.ime_preedit.as_ref()?;
        Some(0..mark.text.encode_utf16().count())
    }

    fn unmark_text(&mut self, _window: &mut Window, cx: &mut Context<Self>) {
        #[cfg(windows)]
        crate::terminal::ime::disarm(_window);
        if let Some(form) = &mut self.workspace_host {
            if let Some((line, _, _)) = form.active_line() {
                line.blur();
                cx.notify();
            }
            return;
        }
        if self.filter_editing() {
            self.footer.line.blur();
            cx.notify();
            return;
        }
        if self.text_query().is_some() {
            self.palette_query.blur();
            cx.notify();
        }
        if self.ime_preedit.take().is_some() {
            self.blink.restart(std::time::Instant::now());
            cx.notify();
        }
    }

    fn replace_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        {
            if self.cancel_orphaned_preedit(_window, cx) {
                return;
            }
            crate::terminal::ime::disarm(_window);
        }
        if self.close_prompt.is_some() || self.paste_prompt.is_some() || self.imports.alert(false) {
            return;
        }
        if text.is_empty() && range.is_none() {
            self.unmark_text(_window, cx);
            return;
        }
        self.lights.interrupt_for_input(_window);
        if self.tracking_menu() {
            if workspace_active(_window) {
                self.select_menu_text(text, _window, cx);
            }
            return;
        }
        if let Some(form) = &mut self.workspace_host {
            if workspace_active(_window) && !form.blocks_text_input() && form.commit_line(range, text) {
                cx.notify();
            }
            return;
        }
        if let Some(mark) = self.ime_preedit.take() {
            cx.notify();
            if !self.focused_pane().is_some_and(|pane| {
                self.terminal_focus.owns(&pane) && pane.id == mark.owner
            }) {
                return;
            }
        }
        if self.footer.popup.is_some() {return;}
        if self.filter_editing() {
            self.footer.line.commit(&mut self.filter_query, range, text, false);
            self.tab_preview.clear();
            cx.notify();
            return;
        }
        if self.panel_open() {
            if self.activity_panel.menu.is_none() && self.close_prompt.is_none() {
                self.activity_panel.filter_focused = true;
                self.palette_query.commit(&mut self.activity_panel.query, range, text, false);
                self.tab_preview.clear();
                cx.notify();
            }
            return;
        }
        if matches!(self.overlay, ActiveOverlay::Shortcuts) {
            self.commit_shortcut_query(range, text);
            cx.notify();
            return;
        }
        if let ActiveOverlay::Hosts(page) = &mut self.overlay {
            self.palette_transition.cancel_press();
            page.commit(&mut self.palette_query,range,text);
            self.menu_scroll.scroll_to_item(0);
            cx.notify();
            return;
        }
        if let ActiveOverlay::Find { query, .. }
        | ActiveOverlay::InlineSession { text:query, .. }
        | ActiveOverlay::Relay(relay_ui::Page { query, .. })
        | ActiveOverlay::Choices(choices::Choices { query, .. })
        | ActiveOverlay::Value { text:query, .. }
        | ActiveOverlay::CommandPalette { query, .. }
        | ActiveOverlay::SessionSwitcher { query, .. } = &mut self.overlay
        {
            self.palette_query.commit(query, range, text, false);
            self.query_changed();
            cx.notify();
            return;
        }
        if !text.is_empty() && self.prepare_terminal_input(_window, cx) {
            self.insert_committed_text(text);
            cx.notify();
        }
    }

    fn replace_and_mark_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        new_text: &str,
        new_selected_range: Option<Range<usize>>,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        if self.cancel_orphaned_preedit(_window, cx) {
            return;
        }
        if !new_text.is_empty() {
            if !workspace_active(_window) {
                return;
            }
            self.lights.interrupt_for_input(_window);
        }
        #[cfg(windows)]
        if new_text.is_empty() {
            crate::terminal::ime::disarm(_window);
        } else {
            crate::terminal::ime::watch_end(_window, cx);
        }
        if self.close_prompt.is_some() || self.paste_prompt.is_some() || self.imports.alert(false) {
            return;
        }
        if let Some(form) = &mut self.workspace_host {
            if !form.blocks_text_input() {
                if !new_text.is_empty() {
                    form.host_preedit_started();
                }
                if let Some((line, value, _)) = form.active_line() {
                    line.mark(value, range, new_text, new_selected_range);
                    #[cfg(windows)]
                    self.bind_field_preedit(_window);
                    cx.notify();
                }
            }
            return;
        }
        if matches!(self.overlay, ActiveOverlay::Shortcuts) && self.palette_editor.busy() {
            return;
        }
        if self.footer.popup.is_some() {return;}
        if self.filter_editing() {
            self.footer.line.mark(&self.filter_query, range, new_text, new_selected_range);
            #[cfg(windows)]
            self.bind_field_preedit(_window);
            cx.notify();
            return;
        }
        if self.panel_open() {
            if self.activity_panel.menu.is_some() { return; }
            self.activity_panel.filter_focused = true;
            self.tab_preview.clear();
        }
        self.cancel_switcher_press();
        self.palette_transition.cancel_press();
        if let ActiveOverlay::Find { pane, .. } = self.overlay {
            find::cancel_result_press(&mut self.chrome_press, pane);
        }
        let panel = self.panel_open().then_some(self.activity_panel.query.as_str());
        if let Some(query) = self.overlay.input_query(&self.palette_editor).or(panel) {
            self.palette_query
                .mark(query, range, new_text, new_selected_range);
            #[cfg(windows)]
            self.bind_field_preedit(_window);
            cx.notify();
            return;
        }
        if !self.prepare_terminal_input(_window, cx) {
            return;
        }
        if new_text.is_empty() && self.ime_preedit.is_some() {
            self.blink.restart(std::time::Instant::now());
        }
        self.ime_preedit = self.focused_pane()
            .and_then(|pane| {
                if !new_text.is_empty() && self.ime_preedit.as_ref().is_none_or(|mark| mark.owner != pane.id) {
                    self.retain_local_drag(None);
                    self.copy_shine.remove(&pane.id);
                    // VK_PROCESSKEY can start a composition without a
                    // terminal key-down, even during the dark blink phase.
                    self.blink.park();
                    pane.begin_preedit();
                }
                #[cfg(windows)]
                if !new_text.is_empty() {
                    use crate::terminal::ime::{bind_owner, Owner};
                    bind_owner(_window, Owner::Terminal(pane.id));
                }
                crate::terminal::ime::Preedit::new(pane.id, new_text, new_selected_range)
            });
        cx.notify();
    }

    fn bounds_for_range(
        &mut self,
        range_utf16: Range<usize>,
        _element_bounds: gpui::Bounds<Pixels>,
        _window: &mut Window,
        _cx: &mut Context<Self>,
    ) -> Option<gpui::Bounds<Pixels>> {
        if self.imports.alert(false) { return None; }
        if let Some(query) = self.text_query() {
            return self.input_line().platform_bounds(query, range_utf16);
        }
        if self.workspace_host.is_some() { return None; }
        let range = match &self.ime_preedit {
            Some(mark) if range_utf16.start == usize::MAX => mark.selection.clone(),
            _ => range_utf16,
        };
        Some(self.terminal_ime_layout(_window)?.first_rect(range))
    }

    fn character_index_for_point(
        &mut self,
        point: Point<Pixels>,
        _window: &mut Window,
        _cx: &mut Context<Self>,
    ) -> Option<usize> {
        if self.imports.alert(false) { return None; }
        if let Some(query) = self.text_query() {
            return self.input_line().platform_hit(query, point);
        }
        if self.workspace_host.is_some() { return None; }
        Some(self.terminal_ime_layout(_window)?.hit(point))
    }
}

impl FugueWorkspace {
    fn terminal_ime_layout(&self, window: &Window) -> Option<crate::terminal::ime::Layout> {
        let pane = self.focused_pane().filter(|pane| self.terminal_focus.owns(pane))?;
        let grid = *self.pane_metrics.get(&pane.id)?.lock().ok()?;
        let mark = self.ime_preedit.as_ref().filter(|mark| mark.owner == pane.id);
        let font = self.prefs.typography.font(&self.prefs.font_family);
        crate::terminal::ime::Layout::measure(pane.ime_grid(grid), mark, &font, window)
    }

    fn new_view(
        window: &mut Window,
        launch: LaunchArgs,
        seed: Option<mirrors::Seed>,
        adopted: Option<SessionModel>,
        mut restoring: Option<restore::Snapshot>,
        cx: &mut Context<Self>,
    ) -> Self {
        let pane_drag = pane_drag::State::default();
        #[cfg(windows)]
        if !launch.server_settings {
            Self::watch_caption_clicks(window, cx, pane_drag.captions.clone());
            let view = cx.weak_entity();
            window.on_window_should_close(cx, move |win, cx| {
                let _ = view.update(cx, |this, cx| {
                    this.request_close(CloseScope::WindowClose, win, cx)
                });
                false
            });
        }
        let is_mirror = seed.is_some();
        let mut guides=HashMap::new();
        let mut prefs = FuguePreferences::load();
        let saved_sidebar = (prefs.sidebar_width, prefs.sidebar_visible);
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            assert!(
                std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some(),
                "capture requires a scratch directory"
            );
            prefs = FuguePreferences::default();
            // Match the macOS screenshot fixture. Cursor timing has a separate live probe.
            prefs.blink_ms = 0;
        }
        if let Some(light) = launch.force_light {
            prefs.follow_system = false;
            prefs.dark_mode = !light;
        } else if prefs.follow_system {
            prefs.dark_mode = crate::config::system_dark(window);
        }
        let (mut async_tx, receiver) = mpsc::channel();
        let mut async_rx = std::rc::Rc::new(receiver);
        let mut mirrors = mirrors::Group::default();
        let mut structures = session_sync::Updates::default();

        // Reuse the local server before restoring sessions. A settings-only
        // process, a mirror and a reveal must not create another terminal.
        let mut local_server = None;
        let mut local_server_info = None;
        let mut sessions = Vec::new();

        let isolated = cfg!(debug_assertions) && std::env::var_os("FUGUE_GPUI_DEV_DIR").is_some();
        let mut created_session = None;
        let mut launch_error = None;
        let mut server_error = None;
        let use_server = !isolated && !local_pty_forced();
        if let Some(session) = adopted {
            // A tray-only reveal already has a live session. Do not enumerate
            // unrelated sessions or create another shell on this path.
            if let Some(client) = session.client.as_ref() {
                forward_events(None, client.subscribe_events(), async_tx.clone(), Arc::downgrade(client));
                local_server = Some(client.clone());
            }
            sessions.push(session);
        } else if let Some(client) = (use_server && !is_mirror && !launch.server_settings)
            .then(diagnostics::connect_for_launch)
            .and_then(|result| result.map_err(|e| server_error = Some(e)).ok())
        {
            let events = client.subscribe_events();
            if let Ok(info) = client.fetch_info() {
                local_server_info = Some(info);
            }
            match launch.attach_sessions(&client, &mut sessions, restoring.is_some()) {
                Ok(selected) => created_session = selected,
                Err(error) => {
                    server_error = Some(error);
                    if let Some(saved) = restoring.take() {
                        restore::defer_startup(saved, cx);
                    }
                }
            }
            forward_events(None, events, async_tx.clone(), Arc::downgrade(&client));
            ui_requests::attach(&client, cx);
            local_server = Some(client);
        }

        if local_server.is_none() && !allows_direct_pty() {
            if let Some(saved) = restoring.take() {
                restore::defer_startup(saved, cx);
            }
        }
        if let Some(snapshot) = restoring.as_mut() {
            if snapshot.recover(&mut sessions, local_server.as_ref()) > 0 {
                restore::opened(snapshot.clone(), cx);
            } else {
                restoring = None;
            }
        }
        if sessions.is_empty() && !is_mirror && !launch.server_settings && allows_direct_pty() {
            let host_name = std::env::var("COMPUTERNAME")
                .or_else(|_| std::env::var("USER"))
                .or_else(|_| std::env::var("USERNAME"))
                .unwrap_or_else(|_| "Local".to_string());
            match SessionModel::new_local(host_name, None) {
                Ok(session) => sessions.push(session),
                Err(err) => launch_error = Some(err),
            }
        }

        let mut active_session = created_session
            .or_else(|| sessions.first().map(|s| s.id))
            .unwrap_or_else(Uuid::new_v4);

        let mut registry = Default::default();
        let mut remote_hosts: Vec<RemoteHostRuntime> = prefs
            .remote_hosts
            .iter()
            .cloned()
            .map(|record| RemoteHostRuntime {
                record,
                status: RemoteHostStatus::Disconnected(String::new()),
                client: None,
            })
            .collect();

        let mut find_bars = HashMap::new();
        let keymap = seed.as_ref().map(|s| s.keymap.mirror()).unwrap_or_default();
        if let Some(seed) = seed {
            guides=seed.guides;
            find_bars = seed.moved_find.take();
            prefs = seed.prefs;
            // A fresh workspace gets the most recently saved sidebar, even
            // when it was opened from a window with older local geometry.
            if seed.group.borrow().is_empty() {
                (prefs.sidebar_width, prefs.sidebar_visible) = saved_sidebar;
            }
            sessions = seed.sessions;
            active_session = seed.active_session;
            local_server = seed.local_server;
            local_server_info = seed.local_server_info;
            remote_hosts = seed.remote_hosts;
            registry = seed.registry;
            async_tx = seed.async_tx;
            async_rx = seed.async_rx;
            mirrors = seed.group;
            structures = seed.structures;
        }
        let focus_handle = cx.focus_handle();
        focus_handle.focus(window);

        let initial_overlay = if launch.open_app_menu {
            ActiveOverlay::AppMenu(AppMenuCategory::Fugue, None)
        } else if launch.open_add_remote {
            ActiveOverlay::Hosts(host_palette::Page::new(host_palette::Kind::Add))
        } else if launch.open_settings {
            ActiveOverlay::Settings(None)
        } else {
            ActiveOverlay::None
        };

        // Windows also sends a bounds notification on focus changes, including
        // when the path panel itself becomes active.
        let mut geometry = (window.bounds(), window.scale_factor());
        cx.observe_window_bounds(window, move |this, window, cx| {
            let next = (window.bounds(), window.scale_factor());
            if geometry != next {
                geometry = next;
                // NativeTabStripView aborts its hover on move and resize.
                // Only the Activity panel card follows its moving owner.
                if this.tab_preview.interrupt_strip() {
                    cx.notify();
                }
                #[cfg(windows)]
                if this.tips.has_frame() || this.panel_open() {
                    cx.notify();
                }
                this.pane_drag.reset();
                #[cfg(windows)]
                this.pane_drag.popup.close(cx);
                this.session_headers.reset();
                // The measured tab slots and the preview's physical origin
                // both belong to the window geometry at mouse-down.
                this.tab_input.cancel_middle();
                if this.tab_input.pending() || this.tab_drag.owns_preview() {
                    this.abort_tab_gesture(window, cx);
                }
                if let Some(frame) = restore::Frame::read(window) {
                    this.restore_frame = frame;
                }
                this.dismiss_path_panel(cx);
            }
        })
        .detach();
        cx.observe_window_appearance(window, |this, window, cx| {
            if this.prefs.follow_system {
                this.prefs.dark_mode = crate::config::system_dark(window);
                cx.notify();
            }
        })
        .detach();
        // Release the input stream while the workspace still owns its panes.
        cx.on_release(|this, _cx| {
            #[cfg(windows)]
            {
                this.tips.close_popup(_cx);
                this.tab_preview.popup.close(_cx);
                this.pane_drag.popup.close(_cx);
            }
            this.update_terminal_focus(None);
        }).detach();
        cx.observe_window_activation(window, |this, window, cx| {
            if !window.is_window_active() {
                this.presented_grids.hide();
                this.dismiss_activity_panel();
                this.closing_prompt = None;
                if let Some(req) = &this.close_prompt {
                    req.cancel_press();
                    if req.scope != CloseScope::Quit {
                        this.close_prompt = None;
                    }
                }
                for guide in this.guides.values() { guide.buttons.cancel(); }
                this.host_buttons.cancel();
                if let Some(form) = &mut this.workspace_host {
                    form.deactivate();
                }
                this.update_terminal_focus(None);
                this.ime_preedit = None;
                if let Some(request) = &mut this.paste_prompt {
                    request.release();
                }
                this.footer.dismiss();
                this.toolbar.cancel();
                this.chrome_press = None;
                #[cfg(windows)]
                { this.control_capture = None; }
                this.session_headers.reset();
                this.host_sections.hover = None;
                this.activity_sidebar.hot = None;
                this.abort_tab_gesture(window, cx);
                this.palette_transition.cancel_press();
                this.tab_input = Default::default();
                this.complete_session_name(true);
                this.pane_drag.reset();
                #[cfg(windows)]
                this.pane_drag.popup.close(cx);
                this.dismiss_link();
                this.scroller = Default::default();
                this.finish_binding(true);
                this.palette_blink.stop();
                this.palette_query.blur();
                if matches!(this.overlay, ActiveOverlay::AppMenu(..) | ActiveOverlay::TabMenu(_) | ActiveOverlay::PaneMenu(_)) {
                    this.dismiss_app_menu(true);
                } else if matches!(this.overlay, ActiveOverlay::SessionSwitcher { .. }) {
                    this.overlay = ActiveOverlay::None;
                }
                this.menu_motion = Default::default();
                this.menu_find = None;
                this.lights.reset();
                this.sequence = None;
                this.keymap.hint = None;
                this.end_resize(cx);
                this.hovered_tab = None;
                this.tab_preview.clear();
                this.tips.interrupt(None);
                #[cfg(windows)]
                {
                    this.tips.close_popup(cx);
                    this.tab_preview.popup.close(cx);
                }
            } else if workspace_active(window) {
                if this.text_query().is_some() {
                    this.input_line().restart_blink();
                }
                if !this.search.server_only { this.check_remote_hosts(true); }
                if let Some(session) = this.active_session() {
                    if let Some(tab) = session.active_tab() {
                        for id in tab.pane_ids() {
                            if let Some(pane) = session.panes.get(&id) {
                                pane.claim_server_grid();
                            }
                        }
                    }
                }
            }
            cx.notify();
        })
        .detach();
        if !launch.server_settings {
            update_notice::observe(cx);
            restore::restart::observe(cx);
        }
        let mut ws = Self {
            prefs,
            sessions,
            active_session,
            local_server,
            guides,
            guide_skill: Default::default(),
            permission_source:None,
            guide_permissions:None,
            local_server_info,
            server_update: None,
            remote_hosts,
            registry,
            overlay: initial_overlay,
            filter_focused: false,
            filter_query: String::new(),
            footer: Default::default(),
            toolbar: Default::default(),
            tips: Default::default(),
            chrome_press: None,
            #[cfg(windows)]
            control_capture: None,
            session_headers: Default::default(),
            activity_panel: Default::default(),
            activity_sidebar: Default::default(),
            host_sections: Default::default(),
            tab_attention: Default::default(),
            tab_preview: Default::default(),
            lights: Default::default(),
            sidebar_motion: None,
            gesture: Default::default(),
            #[cfg(windows)]
            size_limit: Default::default(),
            scroller: Default::default(),
            sidebar_fraction: 1.,
            resizing: None,
            hovered_tab: None,
            settings_window: None,
            settings_page: SettingsTab::Interface,
            settings_split: Default::default(),
            developer: Default::default(),
            settings_back: vec![],
            settings_forward: vec![],
            settings_pressed: None,
            settings_category_press: None,
            search: Default::default(),
            window_active: true,
            terminal_focus: Default::default(),
            presented_grids: Default::default(),
            switches: Default::default(),
            themes: Default::default(),
            imports: Default::default(),
            app_icon: Default::default(),
            interface: Default::default(),
            font_ui: Default::default(),
            services: Default::default(),
            workspace_host: None,
            host_buttons: Default::default(),
            path_panel: None,
            sequence: None,
            keymap,
            settings_editor: Default::default(),
            palette_editor: Default::default(),
            relay_history: vec![],
            palette_return: None,
            menu_scroll: gpui::ScrollHandle::new(),
            pane_menu_scroll: gpui::ScrollHandle::new(),
            palette_mouse: None,
            find_bars,
            palette_query: Default::default(),
            palette_blink: Default::default(),
            menu_mouse: None,
            menu_keys: Default::default(),
            menu_motion: Default::default(),
            native_title: String::new(),
            menu_windows: Vec::new(),
            menu_find: None,
            palette_material: Default::default(),
            palette_transition: Default::default(),
            pane_border: Default::default(),
            pane_drag,
            header_layout: None,
            pane_motion: Default::default(),
            floating_bar: Default::default(),
            float_motion: None,
            blink: Default::default(),
            cursor_overlay: Default::default(),
            focus_handle,
            pane_metrics: HashMap::new(),
            selection_drag: None,
            reported_left: None,
            auxiliary: Default::default(),
            copy_shine: HashMap::new(),
            #[cfg(feature = "visual-tests")]
            fixture_copy: None,
            #[cfg(feature = "visual-tests")]
            fixture_copy_progress: None,
            ime_preedit: None,
            last_rendered_revs: HashMap::new(),
            async_tx,
            async_rx,
            structures,
            tab_launches: Default::default(),
            session_launches: Default::default(),
            mirrors,
            tab_press: Default::default(),
            tab_drag: Default::default(),
            retiring_tab: None,
            tab_strip: Default::default(),
            sidebar_strips: Default::default(),
            tab_input: Default::default(),
            // Windows fades the HWND, including its background. Applying
            // another opacity to the root would dim the terminal twice.
            content_reveal_started: (is_mirror && !cfg!(windows)).then(std::time::Instant::now),
            links: Default::default(),
            window_id: window.window_handle().window_id(),
            restore_frame: restore::Frame::read(window).unwrap_or_default(),
            restore_entity: cx.entity_id(),
            close_prompt: None,
            closing_prompt: None,
            #[cfg(windows)]
            native_drop: Default::default(),
            paste_prompt: None,
            closing_paste: None,
            close_anchors: Default::default(),
            close_controls: Default::default(),
            update_notice: Default::default(),
            command_notice: Default::default(),
            recovery: Default::default(),
            status_toast: None,
        };

        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if isolated && !is_mirror && !launch.server_settings && std::env::var_os("FUGUE_GPUI_CAPTURE").is_some() {
            visual_tests::run(window, cx);
        }

        if launch.server_settings {
            // The companion only manages the server's registry, never legacy
            // records from Terminal's private preferences.
            ws.remote_hosts.clear();
            ws.search.server_only = true;
            // Start directly on the requested page. Server must not appear
            // in Back history unless the user actually visited it.
            let (page, target) = launch.server_jump.unwrap_or(server_window::Jump::Server).route();
            ws.settings_page = page;
            ws.search.target.set(target);
            ws.focus_search(false);
            if launch.server_jump.is_some() { ws.search.blur(); }
            server_window::observe(&mut ws, window, isolated, cx);
            return ws;
        }
        if !is_mirror {
            ws.reload_keymap(cx);
            ws.init_registry()
        }
        // Auto-connect any saved remote hosts in the background
        let saved: Vec<RemoteHostRecord> =
            ws.remote_hosts.iter().map(|h| h.record.clone()).collect();
        if !is_mirror {
            if let Err(message) = hotkey::sync(&ws.prefs.shortcuts, cx) {
                ws.status_toast = Some((message.to_string(), std::time::Instant::now()));
            }
        }
        if let Some(error) = server_error {
            tracing::warn!("Local server launch failed: {error:#}");
            if !allows_direct_pty() || !ws.sessions.is_empty() && ws.local_server.is_some() {
                ws.server_launch_error();
            }
        }
        if let Some(err) = launch_error {
            ws.terminal_launch_error(err);
            ws.overlay = ActiveOverlay::Settings(Some(SettingsTab::Terminal));
        }
        // Attach a transferred Find editor before the first frame or key.
        if !ws.find_bars.is_empty() {
            ws.follow_pane_change(None);
        }
        shared_preferences::observe(&mut ws, cx);
        // Commit local focus changes before cloning shared state to mirrors.
        // Layout previews operate on detached tab copies and never send RPCs.
        cx.observe_self(|this, _| {
            for session in &mut this.sessions {
                session.publish_focus();
            }
        }).detach();
        ws.join_mirrors(cx);
        if cfg!(windows) && !isolated && !launch.server_settings {
            diagnostics::observe_updates(window, cx);
        }
        if use_server && ws.mirrors.borrow().len() == 1 {
            local_reconnect::observe(
                &ws, cx, |requested| {
                    if requested {
                        diagnostics::connect_for_launch()
                    } else {
                        FugueClient::connect_local().map(|(client, _)| client)
                    }
                },
                diagnostics::start_after_loss,
            );
        }
        if let Some(snapshot) = restoring {
            snapshot.apply(&mut ws, window, cx);
        }
        // An explicit --connect supersedes auto-attach for the same host.
        let mut explicit_host = None;
        if let Some(addr) = launch.connect_address {
            if let Ok(parsed) = ParsedRemoteAddress::parse(&addr) {
                let token = launch
                    .connect_token
                    .filter(|t| !t.trim().is_empty())
                    .or(parsed.extracted_token);
                let existing_id = ws
                    .remote_hosts
                    .iter()
                    .find(|h| {
                        h.record
                            .address
                            .eq_ignore_ascii_case(&parsed.normalized_address)
                    })
                    .map(|h| h.record.id)
                    .unwrap_or_else(Uuid::new_v4);
                let rec = RemoteHostRecord {
                    id: existing_id,
                    label: String::new(),
                    address: parsed.normalized_address,
                    kind: parsed.kind,
                    token,
                };
                explicit_host = Some(existing_id);
                ws.spawn_remote_connect(rec, true);
            }
        }
        for host in saved.into_iter().filter(|h| !is_mirror && Some(h.id) != explicit_host) {
            ws.spawn_remote_connect(host, false);
        }

        #[cfg(windows)]
        if let Err(error) = ws.native_drop.install(window, cx) {
            tracing::warn!("Terminal drag and drop unavailable: {error}");
        }
        #[cfg(windows)]
        let _ = crate::terminal::ime::install(window);
        // GPUI suspends frame requests when minimized. A hidden HWND can
        // remain active in its input queue, so activation alone isn't enough.
        #[cfg(windows)]
        let hwnd = crate::app_icon::native::hwnd(window);
        // Check terminal revisions and connection events while the window is alive.
        cx.spawn(async move |this, cx| {
            let mut delay = Duration::from_millis(16);
            loop {
                cx.background_executor().timer(delay).await;
                let keep_going = this.update(cx, |view, cx| {
                    let mut changed = view.poll_async_events(cx);
                    changed |= view.finish_session_launches(cx);
                    changed |= view.sync_structure(cx);
                    #[cfg(windows)]
                    if view.window_active && hwnd.is_some_and(|hwnd| !terminal_window_visible(hwnd)) {
                        view.update_terminal_focus(None);
                        view.presented_grids.hide();
                        view.palette_blink.stop();
                        view.ime_preedit = None;
                        view.window_active = false;
                        changed = true;
                    }
                    view.check_remote_hosts(false);
                    changed |= view.tick_handle(cx);
                    changed |= view.session_headers.tick();
                    changed |= view.panel_open() && view.activity_panel.due();
                    changed |= view.activity_sidebar.shown && view.prefs.sidebar_visible && view.prefs.tab_style.is_sidebar() && view.activity_sidebar.age_due();
                    changed |= view.tick_tab_drag(cx);
                    changed |= view.tab_attention.due();
                    changed |= view.tab_input.tick(std::time::Instant::now());
                    changed |= view.tick_toolbar(std::time::Instant::now());
                    changed |= view.tips.tick(std::time::Instant::now());
                    changed |= view.tab_preview.tick(std::time::Instant::now());
                    if let ActiveOverlay::TabMenu(m) = &mut view.overlay {
                        changed |= m.tick(std::time::Instant::now());
                    }
                    if view
                        .status_toast
                        .as_ref()
                        .is_some_and(|(_, time)| time.elapsed() >= Duration::from_secs(3))
                    {
                        view.status_toast = None;
                        changed = true;
                    }
                    let now = std::time::Instant::now();
                    changed |= view.blink.tick(now);
                    delay = view.blink.poll_delay(now);
                    changed |= view.check_terminal_dirty(cx);
                    if changed {
                        cx.notify();
                    }
                });
                if keep_going.is_err() {
                    break;
                }
            }
        })
        .detach();

        ws
    }

    fn input_line(&self) -> &settings_line::Line {
        if let Some((line, _, _)) = self.workspace_host_line() { return line; }
        if self.filter_editing() { &self.footer.line } else { &self.palette_query }
    }

    // Fields embedded in the workspace must keep their original drag even
    // when the pointer enters a different row, panel backdrop or terminal.
    fn dragging_workspace_field(&mut self) -> Option<(&mut settings_line::Line, &str)> {
        if self.workspace_host.is_some() {
            let (line, value, _) = self.workspace_host.as_mut()?.active_line()?;
            return line.dragging().then_some((line, value.as_str()));
        }
        if self.footer.line.dragging() {
            return Some((&mut self.footer.line, &self.filter_query));
        }
        if !self.palette_query.dragging() {
            return None;
        }
        let text = match &self.overlay {
            ActiveOverlay::Find { query, .. } | ActiveOverlay::InlineSession { text: query, .. } => query,
            ActiveOverlay::None if self.panel_open() => &self.activity_panel.query,
            _ => return None,
        };
        Some((&mut self.palette_query, text))
    }

    fn text_query(&self) -> Option<&str> {
        if self.workspace_host.is_some() {
            return self.workspace_host_line().map(|(_, text, _)| text);
        }
        if self.filter_editing() { return Some(&self.filter_query); }
        self.overlay.input_query(&self.palette_editor)
            .or(self.panel_open().then_some(&self.activity_panel.query))
    }

    fn tr(&self, label: &'static str) -> &'static str {
        self.prefs.language.text(label)
    }

    fn selected_theme(&self) -> FugueTheme {
        self.prefs.selected_theme(self.prefs.dark_mode)
    }
    fn theme(&self) -> crate::theme::ThemeColors {
        self.interface_colors()
    }

    fn active_session(&self) -> Option<&SessionModel> {
        self.sessions
            .iter()
            .find(|s| s.id == self.active_session)
            .or_else(|| self.sessions.first())
    }

    fn active_session_mut(&mut self) -> Option<&mut SessionModel> {
        let id = self.active_session;
        if let Some(idx) = self.sessions.iter().position(|s| s.id == id) {
            return self.sessions.get_mut(idx);
        }
        self.sessions.first_mut()
    }

    fn focused_pane(&self) -> Option<Arc<TerminalPane>> {
        if self.imports.alert(false) { return None; }
        self.pane_behind_alert()
    }

    // A theme import can fail after the user started editing Find. The sheet
    // blocks input without changing which pane owns that editor.
    fn pane_behind_alert(&self) -> Option<Arc<TerminalPane>> {
        if self.guide_tab().is_some() { return None; }
        self.active_session()?.focused_pane()
    }

    fn check_terminal_dirty(&mut self, cx: &mut Context<Self>) -> bool {
        let now = std::time::Instant::now();
        let mut changed = false;
        for session in &mut self.sessions {
            for tab in &mut session.tabs {
                let Some(id) = tab.clearing_pane() else { continue };
                if let Some(pane) = session.panes.get(&id) {
                    changed |= tab.check_clear(pane, &session.name, &self.prefs.clear_tab_template, now);
                } else {
                    tab.clear = None;
                }
            }
        }
        for sess in &self.sessions {
            for (pid, pane) in &sess.panes {
                if let Some(local) = pane.local_status.as_ref().filter(|s| s.active()) {
                    let muted = pane.exit.finished()
                        || !sess.tabs.iter().any(|tab| !tab.muted && tab.pane_ids().contains(pid));
                    for alert in local.drain(pane, now, muted, &self.prefs.notifications) {
                        if let Some(notice) = alert.notice {
                            terminal_notice::submit(pane, notice, self.window_id, cx);
                        }
                        if let Some(tone) = alert.tone {
                            crate::notifications::play(tone);
                        }
                    }
                }
                let due = pane.alerts.take_due(now);
                let notices = pane.notices.take();
                if (due.is_some() || !notices.is_empty())
                    && !pane.exit.finished()
                    && sess.tabs.iter().any(|tab| !tab.muted && tab.pane_ids().contains(pid))
                {
                    let prefs = &self.prefs.notifications;
                    if prefs.terminal_notifications {
                        for notice in notices {
                            terminal_notice::submit(pane, notice, self.window_id, cx);
                        }
                    }
                    if let Some(alert) = due.and_then(|key| {
                        let reports = pane.reports.lock().unwrap();
                        let current = pane.activity.lock().unwrap();
                        crate::terminal::alerts::delivery(key, current.as_ref(), reports.as_ref(), prefs)
                    }) {
                        if let Some(notice) = alert.notice {
                            terminal_notice::submit(pane, notice, self.window_id, cx);
                        }
                        if let Some(tone) = alert.tone {
                            crate::notifications::play(tone);
                        }
                    }
                }
                let rev = pane.refresh_revision(now);
                let prev = self.last_rendered_revs.get(pid).copied().unwrap_or(0);
                if rev != prev {
                    self.last_rendered_revs.insert(*pid, rev);
                    changed = true;
                }
            }
        }
        changed
    }

    fn poll_async_events(&mut self, cx: &mut Context<Self>) -> bool {
        let mut changed = false;
        while let Ok(ev) = self.async_rx.try_recv() {
            changed = true;
            match ev {
                AsyncEvent::RelayChanged => {},
                AsyncEvent::Structure(change) => self.structures.note(change, &self.sessions),
                AsyncEvent::TerminalNotice(host, block, notice) => {
                    if let Some(pane) = self.sessions.iter().filter(|s| s.remote_host_id == host)
                        .flat_map(|s|s.panes.values()).find(|p|p.block_id.as_ref()==Some(&block)) {
                        pane.notices.push(notice);
                    }
                }
                AsyncEvent::TabOrder(host, session, ids) => {
                    self.structures.metadata(host, &session);
                    if let Some(s) = self.sessions.iter_mut().find(|s| s.remote_host_id == host
                        && s.server_session_id.as_ref() == Some(&session)) {
                        s.apply_tab_order(&ids);
                    }
                }
                AsyncEvent::SessionStart(start) => start.apply(&mut self.sessions, &self.prefs),
                AsyncEvent::TabUpdate(update) => {
                    let (host, session) = update.session();
                    self.structures.metadata(host, session);
                    update.apply(&mut self.sessions);
                }
                AsyncEvent::SessionEditFailed(edit, error) => self.reject_session_edit(edit, error),
                AsyncEvent::SessionOrder(host, ids) => self.server_order(host, &ids),
                AsyncEvent::SessionLabel(host, id, name) => {
                    self.structures.metadata(host, &id);
                    if let Some(s) = self.sessions.iter_mut().find(|s| s.remote_host_id == host
                        && s.server_session_id.as_deref().is_some_and(|key| key.trim_start_matches("session:") == id.trim_start_matches("session:"))) {
                        s.name = if name.trim().is_empty() { "Session".into() } else { name.trim().to_string() };
                    }
                }
                AsyncEvent::SettingsChanged(area) => {
                    // Mirrored windows drain one event queue but own independent
                    // settings editors. Share invalidations, never their drafts.
                    self.services.changed(&area);
                    self.guide_skill.changed(&area);
                    // Publish this poll's session changes before observing peers.
                    cx.notify();
                    for peer in self.mirrors.borrow().iter().filter_map(|p| p.upgrade()) {
                        if peer != cx.entity() {
                            peer.update(cx, |other, cx| {
                                other.services.changed(&area);
                                let refresh = other.guide_skill.changed(&area);
                                if refresh || other.settings_window.is_some() { cx.notify(); }
                            });
                        }
                    }
                }
                AsyncEvent::RegistryChanged => {
                    self.request_registry("remote_hosts.list", serde_json::json!({}))
                }
                AsyncEvent::RegistryResult(source, result) => {
                    // Revisions only order replies from the same server connection.
                    if !self.local_server.as_ref().is_some_and(|client| {
                        source.ptr_eq(&Arc::downgrade(client))
                    }) {
                        continue;
                    }
                    self.registry.borrow_mut().sync_failed = result.is_err();
                    match result {
                        Ok(snapshot) => self.accept_registry(snapshot, false),
                        Err(_) if self.search.server_only => {}
                        Err(_) => self.status_toast = Some((
                            self.tr("Could not sync remote hosts with Fugue Server.").into(),
                            std::time::Instant::now(),
                        )),
                    }
                }
                AsyncEvent::RemoteSessions { id, request, sessions } => {
                    self.accept_remote_sessions(id, request, sessions, cx);
                }
                AsyncEvent::RemoteConnected {
                    attempt,
                    origin,
                    selection,
                    mut record,
                    client,
                    info,
                    sessions,
                    notif_rx,
                    requested,
                } => {
                    let Some(action) = self.registry.borrow_mut().accept_connection(
                        record.id, attempt, requested, sessions.is_empty(), self.search.server_only,
                    ) else {
                        client.disconnect();
                        continue;
                    };
                    if let Some(entry) = self
                        .remote_hosts
                        .iter_mut()
                        .find(|h| h.record.id == record.id)
                    {
                        origin.resolve_label(&mut record, &entry.record);
                        entry.record = record.clone();
                        entry.status = RemoteHostStatus::Connected(info);
                        entry.client = Some(client.clone());
                    } else {
                        self.remote_hosts.push(RemoteHostRuntime {
                            record: record.clone(),
                            status: RemoteHostStatus::Connected(info),
                            client: Some(client.clone()),
                        });
                    }
                    if origin == HostOrigin::Add {
                        self.save_host(&record)
                    }

                    // The companion may probe a saved connection, but it must
                    // never subscribe to a PTY or create a shell for the user.
                    if self.search.server_only {
                        forward_events(Some(record.id), notif_rx, self.async_tx.clone(), Arc::downgrade(&client));
                        continue;
                    }
                    let previous = self.focused_pane().map(|pane| pane.id);
                    let mut first_id = None;
                    for snap in &sessions {
                        let sid = snap
                            .session_id
                            .strip_prefix("session:")
                            .and_then(|s| Uuid::parse_str(s).ok());
                        if let Some(existing) =
                            sid.and_then(|u| self.sessions.iter().find(|s| s.id == u))
                        {
                            if existing.remote_host_id == Some(record.id) {
                                first_id.get_or_insert(existing.id);
                            }
                            continue;
                        }
                        if let Ok(sess) = SessionModel::from_server_snapshot(snap, client.clone()) {
                            first_id.get_or_insert(sess.id);
                            self.sessions.push(sess);
                        }
                    }
                    self.sync_host_labels();
                    if action == HostSession::Create && client.is_connected() {
                        // Keep creation on this accepted transport. The common
                        // launch queue deduplicates session.created and its reply.
                        self.queue_session_from(client.clone(), None, None, false, selection);
                    }
                    // AppDelegate.attachRemoteSessions selects the first model in
                    // server order. A background reconnect never moves focus.
                    if action == HostSession::OpenFirst && selection.unchanged(self) {
                        if let Some(id) = first_id {
                            self.active_session = id;
                            self.tab_preview.clear();
                            if let Some(source) = selection.source {
                                source.present(self, id, cx);
                            }
                        }
                    }
                    self.follow_pane_change(previous);
                    // The sidebar and settings reflect current connectivity. A delayed
                    // success toast could outlive the connection it describes.
                    forward_events(Some(record.id), notif_rx, self.async_tx.clone(), Arc::downgrade(&client));
                }
                AsyncEvent::Activity {
                    host,
                    block,
                    update,
                } => {
                    if let Some(pane) = self
                        .sessions
                        .iter()
                        .filter(|s| s.remote_host_id == host)
                        .flat_map(|s| s.panes.values())
                        .find(|p| p.block_id.as_ref() == Some(&block))
                    {
                        let mut current = pane.activity.lock().unwrap();
                        let enabled = self.prefs.notifications.enabled(update.phase)
                            && self.sessions.iter().any(|s| s.tabs.iter().any(|tab|
                                !tab.muted && tab.pane_ids().contains(&pane.id)));
                        pane.alerts.transition(current.as_ref(), &update, enabled, std::time::Instant::now());
                        apply_activity(&mut current, *update);
                        drop(current);
                        pane.dirty_rev.fetch_add(1, Ordering::Relaxed);
                    }
                }
                AsyncEvent::RemoteConnectFailed {
                    attempt,
                    host_id,
                    error,
                } => {
                    if !self.registry.borrow_mut().finish(host_id, attempt) {
                        continue;
                    }
                    if let Some(entry) = self
                        .remote_hosts
                        .iter_mut()
                        .find(|h| h.record.id == host_id)
                    {
                        if !entry.client.as_ref().is_some_and(|c| c.is_connected()) {
                            entry.status =
                                self.registry
                                    .borrow_mut()
                                    .failed(host_id, error, false);
                            entry.client = None;
                        }
                    }
                }
                AsyncEvent::RemoteDisconnected { source, host_id, reason } => {
                    let Some(entry) = self.remote_hosts.iter_mut().find(|h| {
                        h.record.id == host_id && h.client.as_ref().is_some_and(|c| {
                            source.ptr_eq(&Arc::downgrade(c)) && !c.is_connected()
                        })
                    }) else { continue };
                    entry.status = self.registry.borrow_mut().failed(host_id, reason, true);
                    entry.client = None;
                    self.detach_remote_sessions(host_id);
                }

            }
        }
        changed
    }

    fn detach_remote_sessions(&mut self, host_id: Uuid) {
        // Registry deletions and address changes also arrive in the settings
        // helper. Only a workspace losing its last terminal needs a local PTY.
        if self.search.server_only || !self.sessions.iter().any(|s| s.remote_host_id == Some(host_id)) {
            return;
        }
        let previous = self.focused_pane().map(|pane| pane.id);
        let mut kept = Vec::new();
        for mut sess in self.sessions.drain(..) {
            if sess.remote_host_id == Some(host_id) {
                sess.detach_all();
            } else {
                kept.push(sess);
            }
        }
        self.sessions = kept;
        self.last_rendered_revs
            .retain(|id, _| self.sessions.iter().any(|s| s.panes.contains_key(id)));
        if !self.sessions.iter().any(|s| s.id == self.active_session) {
            self.tab_preview.clear();
            if let Some(next) = self.sessions.first() {
                self.active_session = next.id;
            } else {
                // The previous ID may reappear during automatic reconnect.
                // Do not mistake that for an explicit user selection.
                self.active_session = Uuid::nil();
                self.recover_after_remote_detach();
            }
        }
        self.follow_pane_change(previous);
    }

    fn detach_all_for_shutdown(&mut self) {
        for sess in &mut self.sessions {
            sess.detach_all();
        }
        // A moved tab keeps the original transport. FugueClient::drop
        // disconnects when the last workspace and stream release it.
        for host in &mut self.remote_hosts {
            host.client = None;
        }
        self.local_server = None;
    }

    fn persist_remote_hosts(&mut self) {
        self.prefs.remote_hosts = self
            .remote_hosts
            .iter()
            .filter(|h| !self.registry.borrow().shared(h.record.id))
            .map(|h| h.record.clone())
            .collect();
        self.prefs.save();
    }

    fn spawn_remote_connect(&mut self, record: RemoteHostRecord, select_first: bool) {
        let requested = if select_first { HostSession::OpenFirst } else { HostSession::Attach };
        self.connect_host(record, requested, false, None);
    }
    fn connect_host(
        &mut self,
        record: RemoteHostRecord,
        requested: HostSession,
        retrying: bool,
        settings_source: Option<session_launch::SettingsSource>,
    ) {
        let attempt = self.registry.borrow_mut().begin(record.id);
        let save = !self.remote_hosts.iter().any(|h| h.record.id == record.id);
        if let Some(entry) = self
            .remote_hosts
            .iter_mut()
            .find(|h| h.record.id == record.id)
        {
            if !retrying
                && !matches!(
                    entry.status,
                    RemoteHostStatus::Reconnecting(_) | RemoteHostStatus::Connected(_)
                )
            {
                entry.status = RemoteHostStatus::Connecting;
            }
        } else {
            self.remote_hosts.push(RemoteHostRuntime {
                record: record.clone(),
                status: RemoteHostStatus::Connecting,
                client: None,
            });
        }
        let tx = self.async_tx.clone();
        let settings_only = self.search.server_only;
        let selection = session_launch::Selection::capture(self, settings_source);
        let host_id = record.id;
        let thread = std::thread::Builder::new()
            .name("fugue-remote-connect".into())
            .spawn(move || {
                match FugueClient::connect_remote(&record).and_then(|(client, notif_rx)| {
                    let info = client.fetch_info()?;
                    let sessions = if settings_only { Vec::new() } else { client.fetch_state()?.sessions };
                    Ok((client, notif_rx, info, sessions))
                }) {
                    Ok((client, notif_rx, info, sessions)) => {
                        let _ = tx.send(AsyncEvent::RemoteConnected {
                            attempt,
                            origin: if save { HostOrigin::Add } else { HostOrigin::Saved },
                            selection,
                            record,
                            client,
                            info,
                            sessions,
                            notif_rx,
                            requested,
                        });
                    }
                    Err(err) => {
                        let _ = tx.send(AsyncEvent::RemoteConnectFailed {
                            attempt,
                            host_id: record.id,
                            error: crate::remote::connection_problem(record.kind, &err).into(),
                        });
                    }
                }
            });
        if thread.is_err() {
            // A worker that cannot start must not leave the host in Connecting.
            let _ = self.async_tx.send(AsyncEvent::RemoteConnectFailed {
                attempt,
                host_id,
                error: "Connection failed".into(),
            });
        }
    }

    fn create_session_on_remote_host(&mut self, host_id: Uuid) {
        self.request_remote_session(host_id, None);
    }

    fn request_remote_session(
        &mut self, host_id: Uuid,
        source: Option<session_launch::SettingsSource>,
    ) {
        let Some(host) = self.remote_hosts.iter().find(|h| h.record.id == host_id) else {
            return;
        };
        let Some(client) = host.client.clone().filter(|c| c.is_connected()) else {
            self.connect_host(host.record.clone(), HostSession::Create, false, source);
            return;
        };
        self.queue_session(client, None, None, false, source);
    }

    fn disconnect_remote_host(&mut self, host_id: Uuid) {
        self.registry.borrow_mut().cancel(host_id);
        if let Some(entry) = self
            .remote_hosts
            .iter_mut()
            .find(|h| h.record.id == host_id)
        {
            if let Some(c) = entry.client.take() {
                c.disconnect();
            }
            entry.status = RemoteHostStatus::Disconnected("Disconnected".to_string());
        }
        self.detach_remote_sessions(host_id);
    }

    fn remove_remote_host(&mut self, host_id: Uuid) {
        if self.search.server_only || self.registry.borrow().shared(host_id) {
            self.request_registry("remote_hosts.remove", serde_json::json!({"id":host_id}));
            return;
        }
        self.disconnect_remote_host(host_id);
        self.remote_hosts.retain(|h| h.record.id != host_id);
        self.persist_remote_hosts();
    }

    fn create_new_session(&mut self) {
        if let Some(remote_id) = self.active_session().and_then(|s| s.remote_host_id) {
            self.create_session_on_remote_host(remote_id);
            return;
        }
        self.create_local_session(false);
    }

    fn server_launch_error(&mut self) {
        self.status_toast = Some((
            self.tr("Could not open a terminal in Fugue Server. Check the server in Diagnostics.").into(),
            std::time::Instant::now(),
        ));
    }

    fn terminal_launch_error(&mut self, err: anyhow::Error) {
        let text = err.to_string();
        let message = crate::terminal::launch::parse(&self.prefs.startup_command)
            .err()
            .map(|reason| self.tr(reason).to_owned())
            .unwrap_or_else(|| format!("{} {}", self.tr("Could not start terminal."), text));
        self.status_toast = Some((message, std::time::Instant::now()));
    }
    fn create_local_session(&mut self, new_window: bool) {
        self.start_local_session(None, new_window);
    }

    // WorkspaceSessionPopup's named row and the titlebar's New Session
    // use the local session factory, even while a remote tab is active.
    // Only a local pane can supply a working directory for a Windows shell.
    fn start_local_session(&mut self, name: Option<String>, new_window: bool) {
        let idx = self.sessions.len() + 1;
        let source = self.active_session().filter(|s| !new_window && s.remote_host_id.is_none());
        let cwd = source.and_then(session_launch::directory);
        if let Some(client) = source.and_then(|s| s.client.clone())
            .filter(|c| c.is_connected())
            .or_else(|| self.local_server.clone().filter(|c| c.is_connected()))
        {
            self.queue_session(client, name, cwd, new_window, None);
            return;
        }
        if !allows_direct_pty() {
            self.wait_for_local_session(name, cwd, new_window);
            return;
        }
        let name = name.unwrap_or_else(|| format!("Session {idx}"));
        match SessionModel::new_local(name, cwd) {
            Ok(sess) => {
                self.active_session = sess.id;
                self.sessions.push(sess);
            }
            Err(e) => self.terminal_launch_error(e),
        }
    }

    fn execute_command(&mut self, cmd: AppCommand, window: &mut Window, cx: &mut Context<Self>) {
        if self.workspace_host.is_some() {
            match cmd {
                AppCommand::CloseWindow => self.dismiss_workspace_host(cx),
                AppCommand::QuitFugue => self.request_close(CloseScope::Quit, window, cx),
                _ => {}
            }
            return;
        }
        // This action belongs to a sidebar. An assigned shortcut must not
        // silently change the user's tab placement or dismiss another editor.
        if cmd == AppCommand::FocusTabFilter
            && (!self.prefs.tab_style.is_sidebar() || self.settings_sheet_visible()
                || self.close_prompt.is_some() || self.paste_prompt.is_some())
        {
            return;
        }
        if cmd == AppCommand::GoToDirectory {
            if !self.can_open_directory() {
                return;
            }
            self.dismiss_path_panel(cx);
            self.palette_mouse = Some(window.mouse_position());
            if self.directory_open() {
                // Reset the directory and invalidate the old listing, retaining
                // the query and selection of the palette we came from.
                self.palette_transition.cancel_press();
                self.open_directory();
                cx.notify();
                return;
            }
        }
        if cmd != AppCommand::ToggleActivity {
            self.dismiss_activity_panel();
        }
        if matches!(self.overlay, ActiveOverlay::SessionSwitcher { .. }) {
            self.overlay = ActiveOverlay::None;
            if cmd == AppCommand::OpenSessionSwitcher {
                self.focus_navigation_target(window);
                cx.notify();
                return;
            }
        }
        if matches!(
            cmd,
            AppCommand::OpenCommandPalette | AppCommand::OpenSessionSwitcher
        ) {
            self.menu_scroll = gpui::ScrollHandle::new();
        }
        self.palette_return = match &self.overlay {
            ActiveOverlay::CommandPalette { query, selected }
                if cmd != AppCommand::OpenCommandPalette =>
            {
                Some((query.clone(), *selected))
            }
            _ => None,
        };
        if matches!(self.overlay, ActiveOverlay::AppMenu(..)) {
            self.dismiss_app_menu(matches!(
                cmd,
                AppCommand::EditFind(_) | AppCommand::FindStep(_) | AppCommand::Find
                    | AppCommand::FocusTabFilter | AppCommand::ToggleActivity
                    | AppCommand::ClosePane | AppCommand::ClosePaneOnly | AppCommand::CloseOtherPanes
                    | AppCommand::CloseTab | AppCommand::CloseOtherTabs | AppCommand::CloseSession
                    | AppCommand::CloseWindow | AppCommand::QuitFugue
            ));
        }
        if matches!(
            self.overlay,
            ActiveOverlay::CommandPalette { .. } | ActiveOverlay::Hosts(_) | ActiveOverlay::Value { .. } | ActiveOverlay::Choices(_) | ActiveOverlay::Relay(_)
        ) {
            self.palette_query.blur();
            self.overlay = ActiveOverlay::None;
        }
        if self.guide_tab().is_some() && matches!(cmd, AppCommand::SplitColumns | AppCommand::SplitRows
            | AppCommand::SplitLeft | AppCommand::SplitUp | AppCommand::SplitBestFit
            | AppCommand::NewFloatingPane | AppCommand::ToggleFloating) {
            cx.notify();
            return;
        }
        match cmd {
            AppCommand::TogglePreference(setting) => {
                setting.toggle(&mut self.prefs);
                self.prefs.save();
            }
            AppCommand::Preference(setting) => self.open_value(ValuePage::Preference(setting), window),
            AppCommand::AgentRelay => self.open_relay(window),
            AppCommand::CopyConfigurationPath => self.copy_config_path(cx),
            AppCommand::ReloadConfiguration => self.reload_keymap(cx),
            AppCommand::ChangeShortcut => {
                self.filter_focused = false;
                self.palette_editor = Default::default();
                self.palette_query.start_edit("");
                self.menu_scroll = gpui::ScrollHandle::new();
                self.palette_mouse = Some(window.mouse_position());
                self.overlay = ActiveOverlay::Shortcuts;
            }
            AppCommand::ToggleFullScreen => window.toggle_fullscreen(),
            AppCommand::MinimizeWindow => window.minimize_window(),
            AppCommand::BringAllToFront => window_menu::bring_all(window, cx),
            AppCommand::ActivateWindow(id) => window_menu::activate(id, window, cx),
            AppCommand::ZoomWindow => crate::chrome::toggle_zoom(window),
            AppCommand::ToggleVisibility => hotkey::toggle(window, cx),
            AppCommand::ToggleActivity => self.show_activity(None, window, cx),
            AppCommand::ShowActivityBySession => self.show_activity(Some(sidebar_activity::Mode::Session),window,cx),
            AppCommand::ShowActivityByPriority => self.show_activity(Some(sidebar_activity::Mode::Priority),window,cx),
            AppCommand::DismissNotice => {
                if !self.cancel_link() && !self.dismiss_command_notice() && !update_notice::dismiss(cx) && !self.dismiss_recovery(cx) {
                    self.status_toast = None;
                }
                self.focus_handle.focus(window);
            }
            AppCommand::NewWindow => {
                let previous = self.active_session;
                self.create_local_session(true);
                if self.active_session != previous {
                    let created = self.active_session;
                    self.active_session = previous;
                    self.present_session(created, window, cx);
                }
            }
            AppCommand::CopyVersionInfo | AppCommand::CopyDebugInfo => {
                let info = if cmd == AppCommand::CopyDebugInfo {
                    about::debug_info(self)
                } else {
                    about::version()
                };
                cx.write_to_clipboard(ClipboardItem::new_string(info));
            }
            AppCommand::CopyPaneID => {
                if let Some(pane) = self.focused_pane() {
                    cx.write_to_clipboard(ClipboardItem::new_string(
                        pane.block_id.clone().unwrap_or_else(|| pane.id.to_string()),
                    ));
                }
            }
            AppCommand::CollapseSession(collapsed) => {
                if let Some(s) = self.active_session_mut() {
                    s.collapsed = collapsed;
                }
            }
            AppCommand::CollapseOtherSessions => {
                for s in &mut self.sessions {
                    s.collapsed = s.id != self.active_session;
                }
            }
            AppCommand::MoveTab(direction) => {
                if let Some(s) = self.active_session() {
                    self.shift_tab(s.id, s.selected_tab, direction as isize);
                }
            }
            AppCommand::EditFind(stroke) => {
                if let ActiveOverlay::Find { query, .. } = &mut self.overlay {
                    let key = gpui::Keystroke::parse(stroke).expect("built-in edit command");
                    if self.palette_query.key(query, &key, false, cx) == Some(true) {
                        self.query_changed();
                    }
                }
            }
            AppCommand::FindStep(step) => {
                // Dismissing the palette restores the input target before the next key.
                // A direct terminal shortcut should leave focus in the terminal.
                if self.palette_return.take().is_some() {
                    self.focus_navigation_target(window);
                }
                if let Some(pane) = self.focused_pane() {
                    self.find_step(pane.id, step);
                }
            }
            AppCommand::ToggleTabStyle => {
                self.execute_command(
                    if self.prefs.tab_style.is_sidebar() {
                        AppCommand::TabStyleAbove
                    } else if self.prefs.last_sidebar_style == TabStyle::Right {
                        AppCommand::TabStyleRight
                    } else {
                        AppCommand::TabStyleLeft
                    },
                    window,
                    cx,
                );
            }
            AppCommand::FocusTabFilter => {
                self.complete_session_name(true);
                self.dismiss_path_panel(cx);
                if !self.prefs.sidebar_visible {
                    // focusSidebarFilter reveals the column inside the current
                    // window. Only an explicit sidebar toggle resizes the HWND.
                    self.sidebar_motion = Some((std::time::Instant::now(), self.sidebar_fraction));
                    self.prefs.sidebar_visible = true;
                    self.prefs.save_sidebar_visibility();
                }
                self.start_filter(window);
            }
            AppCommand::MoveTabToWindow => {
                if let Some(s) = self.active_session() {
                    self.present_tab(s.selected_tab, window, cx);
                }
            }
            AppCommand::AboutFugue => {
                self.overlay = ActiveOverlay::None;
                about::show(cx.entity(), window, cx);
            }
            AppCommand::OpenOnboarding => self.open_guide(),
            AppCommand::ShowHelp => self.open_help(cx),
            AppCommand::InstallAgents if self.settings_sheet_visible() => {
                self.overlay = ActiveOverlay::Settings(None);
            }
            AppCommand::InstallAgents => {
                if !self.search.query.is_empty() {
                    self.clear_search();
                }
                self.open_settings_page(SettingsTab::Integrations);
                self.services.request_agent_install();
                self.overlay = ActiveOverlay::Settings(None);
            }
            AppCommand::WebShell(action) => self.run_web_command(action, window, cx),
            AppCommand::GrantPermissions => self.show_permissions(window,cx),
            // No signed feed in this build, so a queued Lua action cannot install or restart.
            AppCommand::InstallUpdate | AppCommand::RelaunchUpdateWhenIdle => return,
            AppCommand::CheckForUpdates => {
                update_notice::check(cx);
            }
            AppCommand::UpdateServer => {
                if let Some(update) = self.server_update_offer().cloned() {
                    self.overlay = ActiveOverlay::None;
                    diagnostics::show_server(cx.entity(), Some(update), window, cx);
                }
            }
            AppCommand::OpenSettings => {
                self.overlay = ActiveOverlay::Settings(None);
            }
            AppCommand::OpenAgents => {
                self.overlay = ActiveOverlay::None;
                deck::show(window, cx);
            }
            AppCommand::OpenDiagnostics => {
                self.overlay = ActiveOverlay::None;
                diagnostics::show(cx.entity(), window, cx);
            }
            AppCommand::QuitFugue => self.request_close(CloseScope::Quit, window, cx),
            AppCommand::ChangeStatus(status) => self.open_status(status, false),
            AppCommand::InsertPath => self.insert_path(window, cx),
            AppCommand::ToggleRestoreSessions => {
                self.prefs.restore_sessions_on_launch ^= true;
                self.prefs.save();
                if !self.prefs.restore_sessions_on_launch {
                    restore::forget(cx);
                }
            }
            AppCommand::ToggleRecentPaths => {
                self.prefs.show_recent_paths ^= true;
                self.prefs.save();
            }
            AppCommand::GoToDirectory => self.open_directory(),
            AppCommand::CursorBlink => self.open_value(ValuePage::Blink, window),
            AppCommand::Find => {
                if let Some(pane) = self.focused_pane() {
                    self.invoke_find(&pane, window);
                }
            }
            AppCommand::ServerSettings => server_window::launch(),
            AppCommand::ManageRemoteHosts => {
                self.overlay = ActiveOverlay::Settings(Some(SettingsTab::RemoteHosts));
            }
            AppCommand::ChangeTheme | AppCommand::ChangeThemeFor(_) => {
                let dark = match cmd {
                    AppCommand::ChangeThemeFor(dark) => dark,
                    _ => self.prefs.dark_mode,
                };
                self.open_value(ValuePage::Theme(dark), window);
            }
            AppCommand::RenamePane
            | AppCommand::RenameSession
            | AppCommand::RenameTab
            | AppCommand::SetFontSize => {
                let page = match cmd {
                    AppCommand::RenamePane => {
                        let Some(pane) = self.focused_pane() else { return };
                        ValuePage::Pane(pane.id)
                    },
                    AppCommand::RenameTab => {
                        let Some(s) = self.active_session() else { return };
                        ValuePage::Tab(s.selected_tab)
                    },
                    AppCommand::RenameSession => ValuePage::Session,
                    _ => ValuePage::FontSize,
                };
                self.open_value(page, window);
            }
            AppCommand::NewSession => {
                self.create_new_session();
            }
            AppCommand::NewLocalSession => self.create_local_session(false),
            AppCommand::NewSessionOnHost => self.open_host_page(host_palette::Kind::Session),
            AppCommand::AddRemoteHost => self.open_host_page(host_palette::Kind::Add),
            AppCommand::EditRemoteHost => self.open_host_page(host_palette::Kind::Edit),
            AppCommand::MovePaneToNewTab => {
                if let Some(source) = self
                    .pane_source()
                    .filter(|_| self.pane_actions(window).allowed(cmd))
                {
                    self.move_terminal(source, None, window);
                }
            }
            AppCommand::MovePaneToTab => {
                if let Some(source) = self
                    .pane_source()
                    .filter(|s| self.has_destination(*s, window))
                {
                    self.open_host_page(host_palette::Kind::Transfer(source))
                }
            }
            AppCommand::MoveTabTo => {
                if let Some(s) = self.active_session() {
                    self.open_host_page(host_palette::Kind::Move(s.selected_tab))
                }
            }
            AppCommand::NewTab => {
                if let Some(session) = self.active_session() {
                    self.new_session_tab(session.id, cx);
                }
            }
            AppCommand::ClosePaneOnly => self.close_pane_only(window, cx),
            AppCommand::ClosePane
            | AppCommand::CloseOtherPanes
            | AppCommand::CloseTab
            | AppCommand::CloseOtherTabs => {
                if let Some(tab) = self.active_session().and_then(|s| s.active_tab()) {
                    let scope = match cmd {
                        AppCommand::ClosePane => CloseScope::Pane(tab.focused_pane),
                        AppCommand::CloseOtherPanes => CloseScope::OtherPanes(tab.focused_pane),
                        AppCommand::CloseTab => CloseScope::Tab(tab.id),
                        _ => CloseScope::OtherTabs(tab.id),
                    };
                    self.request_close(scope, window, cx);
                }
            }
            AppCommand::CloseSession => {
                self.request_close(CloseScope::Session(self.active_session), window, cx)
            }
            AppCommand::CloseWindow => self.request_close(CloseScope::WindowClose, window, cx),
            AppCommand::CopySelection => self.copy_from_pane(cx),
            AppCommand::SelectAll => {
                self.retain_local_drag(None);
                if let Some(pane) = self.focused_pane() {
                    self.copy_shine.remove(&pane.id);
                    pane.select_all();
                }
            }
            AppCommand::ToggleCopyAnimation => {
                self.copy_shine.clear();
                self.prefs.terminal_colors.copy_animation ^= true;
                self.prefs.save();
            }
            AppCommand::PasteClipboard => self.paste_clipboard(window, cx),
            AppCommand::ResetTerminal => {
                if let Some(pane) = self.focused_pane() {
                    self.reset_terminal_pane(pane.id);
                }
            }
            AppCommand::ClearTerminal => {
                if let Some(pane) = self.focused_pane() {
                    self.retain_local_drag(None);
                    self.copy_shine.remove(&pane.id);
                    pane.clear_terminal();
                }
            }
            AppCommand::OpenCommandPalette => {
                self.blur_find();
                self.scan_ghostty(window, cx);
                self.scan_web_commands(window, cx);
                self.ime_preedit = None;
                self.palette_query = Default::default();
                self.palette_query.focus("", false);
                self.palette_mouse = Some(window.mouse_position());
                self.filter_focused = false;
                self.overlay = ActiveOverlay::CommandPalette {
                    query: String::new(),
                    selected: 0,
                };
            }
            AppCommand::OpenSessionSwitcher => self.open_session_switcher(window),
            AppCommand::RefreshSessions => self.refresh_remote_sessions(),
            AppCommand::ToggleSidebar => {
                if !self.prefs.tab_style.is_sidebar() {
                    cx.notify();
                    return;
                }
                #[cfg(windows)]
                self.size_limit.toggle_sidebar(&self.prefs, window);
                self.sidebar_motion = Some((std::time::Instant::now(), self.sidebar_fraction));
                self.prefs.sidebar_visible = !self.prefs.sidebar_visible;
                self.prefs.save_sidebar_visibility();
            }
            AppCommand::TabStyleLeft | AppCommand::TabStyleRight | AppCommand::TabStyleAbove => {
                self.change_tab_style(match cmd {
                    AppCommand::TabStyleLeft => TabStyle::Left,
                    AppCommand::TabStyleRight => TabStyle::Right,
                    _ => TabStyle::Above,
                });
                self.prefs.save();
            }
            AppCommand::MigrateGhosttyTheme => self.migrate_ghostty(cx),
            AppCommand::ImportThemeFile => {
                if self.imports.loading_since.is_none() {
                    self.imports.prompt_pending = true;
                    self.overlay = ActiveOverlay::Settings(Some(SettingsTab::Themes));
                }
            }
            AppCommand::SetInterfaceStyle(glass) => {
                self.prefs.glass = glass;
                self.prefs.save();
            }
            AppCommand::SetColorScheme(dark) => {
                self.prefs.follow_system = dark.is_none();
                self.prefs.dark_mode = dark.unwrap_or_else(|| crate::config::system_dark(window));
                self.prefs.save();
            }
            AppCommand::ToggleColorScheme => {
                self.prefs.follow_system = false;
                self.prefs.dark_mode = !self.prefs.dark_mode;
                self.prefs.save();
            }
            AppCommand::ToggleCursorShaders => {
                self.prefs.cursor_shaders ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleAutobalance => {
                self.prefs.behavior.autobalance ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleFocusFollowsMouse => {
                self.prefs.behavior.follow_mouse ^= true;
                self.prefs.save();
            }
            AppCommand::TogglePaneBorder => {
                self.prefs.highlight_active_pane ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleTextContrast => {
                self.prefs.terminal_colors.contrast = !(self.prefs.terminal_colors.force_palette || self.prefs.terminal_colors.contrast);
                self.prefs.save();
            }
            AppCommand::TogglePreserveWidth => {
                self.prefs.preserve_sidebar_width ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleKeepRunning => {
                self.prefs.keep_running_after_last_window_closed ^= true;
                desktop::remember_last_window_policy(
                    self.prefs.keep_running_after_last_window_closed,
                    cx,
                );
                self.prefs.save();
            }
            AppCommand::ToggleShowWindowOnLaunch => {
                self.prefs.show_window_on_launch ^= true;
                self.prefs.save();
            }
            AppCommand::ScrollPage(_) | AppCommand::ScrollEdge(_) | AppCommand::JumpPrompt(_) => self.history_key(cmd),
            AppCommand::ToggleSmoothResizing => {
                self.prefs.smooth_terminal_resizing ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleGeneratedTitles => {
                self.prefs.prefer_generated_titles ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleKeyHints => {
                self.prefs.show_key_sequence_hints ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleSmoothScrolling => {
                self.prefs.smooth_scrolling ^= true;
                self.prefs.save();
            }
            AppCommand::ToggleTrackpadGestures => {
                self.prefs.trackpad_gestures ^= true;
                self.gesture = Default::default();
                self.prefs.save();
            }
            AppCommand::ToggleMatchBackgrounds => {
                self.prefs.match_program_backgrounds ^= true;
                self.prefs.save();
            }
            AppCommand::TogglePaneHeaders => {
                self.prefs.show_pane_headers ^= true;
                self.prefs.save();
            }
            AppCommand::CompactPanes => {
                self.prefs.pane_style = PaneStyle::Compact;
                self.prefs.save();
            }
            AppCommand::ComfortablePanes => {
                self.prefs.pane_style = PaneStyle::Comfortable;
                self.prefs.save();
            }
            AppCommand::FontLarger => {
                self.prefs.font_size = (self.prefs.font_size + 1.0).min(64.0);
                self.prefs.save();
            }
            AppCommand::FontSmaller => {
                self.prefs.font_size = (self.prefs.font_size - 1.0).max(8.0);
                self.prefs.save();
            }
            AppCommand::FontReset => {
                self.prefs.font_size = 12.0;
                self.prefs.save();
            }
            AppCommand::SplitColumns
            | AppCommand::SplitRows
            | AppCommand::SplitLeft
            | AppCommand::SplitUp
            | AppCommand::SplitBestFit => {
                if let Some(direction) = self.pane_actions(window).split(cmd) {
                    self.split_terminal(direction, cx);
                }
            }
            AppCommand::FocusPane(direction) | AppCommand::MovePane(direction) => {
                let moving = matches!(cmd, AppCommand::MovePane(_));
                if let Some(to) = self.pane_actions(window).destination(direction, moving) {
                    if let Some(session) = self.active_session_mut() {
                        if let Err(err) = session.navigate(to, moving) {
                            tracing::warn!("Failed to navigate pane: {err}");
                        } else if !moving {
                            // Find can keep the first responder. Explicit pane
                            // navigation still reclaims the desktop grid.
                            if let Some(pane) = session.panes.get(&to) {
                                pane.claim_server_grid();
                            }
                            self.focus_navigation_target(window);
                        }
                    }
                }
            }
            AppCommand::ToggleFloating
            | AppCommand::NewFloatingPane
            | AppCommand::MinimizeFloating
            | AppCommand::MinimizeAllFloating => {
                self.change_floating(cmd, window, cx);
            }
            AppCommand::ZoomPane => {
                if let Some(sess) = self.active_session_mut() {
                    if let Some(tab) = sess.active_tab() {
                        let expand = tab.zoomed_pane.is_none();
                        if !expand || tab.pane_ids().len() > 1 {
                            sess.set_zoom(tab.focused_pane, expand);
                            self.focus_navigation_target(window);
                        }
                    }
                }
            }
            AppCommand::BalanceSplits => {
                if let Some(sess) = self.active_session_mut() {
                    if let Some(tab) = sess.active_tab_mut() {
                        tab.pinned_dividers.clear();
                        tab.layout = tab.layout.balanced();
                        for layer in &mut tab.floating {
                            layer.layout = layer.layout.balanced();
                        }
                        sess.save_layers();
                    }
                }
            }
            AppCommand::FocusNextPane | AppCommand::FocusPreviousPane => {
                if let Some(sess) = self.active_session_mut() {
                    if let Some(tab) = sess.active_tab_mut() {
                        let ids = tab.visible_ids();
                        if ids.len() > 1 {
                            let idx = ids
                                .iter()
                                .position(|id| *id == tab.focused_pane)
                                .unwrap_or(0);
                            let offset = if cmd == AppCommand::FocusNextPane {
                                1
                            } else {
                                ids.len() - 1
                            };
                            let target = ids[(idx + offset) % ids.len()];
                            if let Err(err) = sess.navigate(target, false) {
                                tracing::warn!("Failed to focus pane: {err}");
                            } else {
                                self.focus_navigation_target(window);
                            }
                        }
                    }
                }
            }
            AppCommand::PreviousTab | AppCommand::NextTab => {
                let direction = if cmd == AppCommand::NextTab { 1 } else { -1 };
                if self.active_session_mut().is_some_and(|s| s.cycle_tab(direction)) {
                    self.tab_preview.clear();
                    self.focus_navigation_target(window);
                }
            }
            AppCommand::ChooseTab(tag) => {
                if self.active_session_mut().is_some_and(|s| s.choose_tab(tag)) {
                    self.tab_preview.clear();
                    self.focus_navigation_target(window);
                }
            }
            AppCommand::PreviousSession | AppCommand::NextSession => {
                self.cycle_session(if cmd == AppCommand::NextSession { 1 } else { -1 });
                self.focus_navigation_target(window);
            }
        }
        cx.notify();
    }

    // WorkspaceModel.closeSession keeps the selected slot, falling back to
    // its predecessor only when the removed session was last. Local closes
    // and session.closed from another client use the same rule.
    fn remove_session_at(&mut self, index: usize) -> SessionModel {
        let removed = self.sessions.remove(index);
        if self.active_session == removed.id && !self.sessions.is_empty() {
            self.active_session = self.sessions[index.min(self.sessions.len() - 1)].id;
        }
        removed
    }

    fn close_session_or_window(&mut self, id:Uuid, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(idx) = self.sessions.iter().position(|s| s.id == id) {
            let mut removed = self.remove_session_at(idx);
            if let (Some(c), Some(sid)) = (&removed.client, &removed.server_session_id) {
                if self.sessions.is_empty() {
                    // The final native window can terminate the process. Drain
                    // earlier block closures before letting the window exit.
                    c.destroy_session(sid);
                } else if !removed.tabs.is_empty() {
                    // Closing the last block or window already removes the session.
                    c.queue_session_edit("session.destroy", serde_json::json!({"session_id":sid}), |error| {
                        tracing::warn!("Failed to close session: {error}");
                    });
                }
                if let Some(RemoteHostRuntime {
                    status: RemoteHostStatus::Connected(info),
                    ..
                }) = self
                    .remote_hosts
                    .iter_mut()
                    .find(|e| Some(e.record.id) == removed.remote_host_id)
                {
                    info.session_count = info.session_count.saturating_sub(1);
                }
            }
            removed.detach_all();
        }
        if self.sessions.is_empty() {
            if self.prefs.restore_sessions_on_launch {
                self.save_before_quit(cx, true);
            } else {
                restore::forget(cx);
            }
            if std::rc::Rc::strong_count(&self.mirrors) > 1 {
                self.close_mirror_group(cx);
            } else {
                close_native(window, cx);
            }
        }
    }

    fn change_tab_style(&mut self, style: TabStyle) {
        if self.prefs.tab_style == style {
            return;
        }
        self.dismiss_activity_panel();
        self.activity_sidebar.cancel_transition();
        self.sidebar_motion = None;
        self.prefs.set_tab_style(style);
    }

    fn reset_terminal_pane(&mut self, id: Uuid) {
        let Some(pane) = self.active_session().and_then(|s| s.panes.get(&id)).cloned()
        else { return };
        if self.focused_pane().is_some_and(|p| p.id == id) {
            self.ime_preedit = None;
            self.retain_local_drag(None);
        }
        self.copy_shine.remove(&id);
        self.close_find(id);
        pane.reset_terminal();
        if self.terminal_focus.owns(&pane) {
            self.blink.restart(std::time::Instant::now());
        }
    }

    fn cycle_session(&mut self, delta: isize) {
        if self.sessions.len() <= 1 {
            return;
        }
        let cur = self
            .sessions
            .iter()
            .position(|s| s.id == self.active_session)
            .unwrap_or(0) as isize;
        let len = self.sessions.len() as isize;
        let next = ((cur + delta) % len + len) % len;
        self.active_session = self.sessions[next as usize].id;
    }

    fn insert_committed_text(&mut self, text: &str) {
        if self.close_prompt.is_some() || self.paste_prompt.is_some() {
            return;
        }
        if self.panel_open() {
            if self.activity_panel.menu.is_some() || self.close_prompt.is_some() { return; }
            self.activity_panel.filter_focused = true;
            self.palette_query.commit(&mut self.activity_panel.query, None, text, false);
            self.tab_preview.clear();
            return;
        }
        if self.filter_editing() {
            self.footer.line.commit(&mut self.filter_query,None,text,false);
            return;
        }
        match &mut self.overlay {
            ActiveOverlay::Shortcuts => self.commit_shortcut_query(None, text),
            ActiveOverlay::Relay(relay_ui::Page { query:value, .. })
            | ActiveOverlay::Choices(choices::Choices { query:value, .. })
            | ActiveOverlay::Value { text: value, .. } => {
                self.palette_query.commit(value, None, text, false);
                self.query_changed();
            }
            ActiveOverlay::Find { query, .. }
            | ActiveOverlay::InlineSession { text:query,.. }
            | ActiveOverlay::CommandPalette { query, .. }
            | ActiveOverlay::SessionSwitcher { query, .. } => {
                self.palette_query.commit(query, None, text, false);
                self.query_changed();
            }
            ActiveOverlay::Hosts(page) => {
                self.palette_transition.cancel_press();
                page.commit(&mut self.palette_query, None, text);
                self.menu_scroll.scroll_to_item(0);
            }
            ActiveOverlay::None => {
                if let Some(pane) = self.focused_pane() {
                    self.retain_local_drag(None);
                    self.copy_shine.remove(&pane.id);
                    // WM_CHAR and IME commits can arrive without a KeyDown.
                    self.blink.restart(std::time::Instant::now());
                    pane.write_input(text.as_bytes());
                }
            }
            _ => {}
        }
    }

    fn return_to_palette(&mut self) {
        self.overlay = if let Some((query, selected)) = self.palette_return.take() {
            self.palette_query.start_edit(&query);
            self.palette_query.focus(&query, false);
            self.menu_scroll = gpui::ScrollHandle::new();
            self.menu_scroll.scroll_to_item(selected);
            ActiveOverlay::CommandPalette { query, selected }
        } else {
            ActiveOverlay::None
        };
    }

    fn forward_terminal_key(&mut self, ev: &KeyDownEvent, binding: Option<&str>, cx: &mut Context<Self>) {
        if self.reveal_recovery(cx) {
            cx.stop_propagation();
            return;
        }
        if let Some(pane) = self.focused_pane().filter(|pane| self.terminal_focus.owns(pane)) {
            let clear = if self.prefs.reset_tab_on_clear && !ev.is_held
                && ev.keystroke.key == "enter" && ev.keystroke.modifiers == gpui::Modifiers::default()
                && binding.is_none() {
                let label = self.active_session().and_then(|s| s.active_tab()).and_then(|t| t.label.clone());
                crate::session_clear::Clear::submitted(&pane, label)
            } else { None };
            // History navigation and workspace shortcuts leave the VT blink
            // phase alone, just as they bypass returnToBottom on macOS.
            let before = pane.input_epoch();
            if pane.key_down(&ev.keystroke, self.prefs.option_key, ev.is_held, binding) {
                if self.blink.hidden() {
                    cx.notify();
                }
                self.blink.restart(std::time::Instant::now());
                if let Some(clear) = clear.filter(|_| pane.input_epoch() != before) {
                    if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
                        tab.begin_clear(clear);
                    }
                }
                cx.stop_propagation();
                self.retain_local_drag(None);
                self.copy_shine.remove(&pane.id);
            }
        }
    }

    fn cursor_effect(&self) -> Option<crate::cursor_effect::Effect> {
        (self.window_active && self.prefs.cursor_shaders
            && self.prefs.motion != Motion::Off && !crate::config::reduce_motion())
            .then_some(self.prefs.cursor_effect)
    }

    fn terminal_is_target(&self, window: &Window) -> bool {
        // Native menus track the pointer without taking the terminal's
        // first responder. Text fields and modal prompts take it instead.
        self.window_active
            && self.focus_handle.is_focused(window)
            && self.workspace_host.is_none()
            && !self.filter_focused
            && self.footer.popup.is_none()
            && !self.panel_open()
            && self.close_prompt.is_none()
            && self.paste_prompt.is_none()
            && match self.overlay {
                ActiveOverlay::None => true,
                ActiveOverlay::AppMenu(..) | ActiveOverlay::TabMenu(_) | ActiveOverlay::PaneMenu(_) => {
                    self.menu_find.is_none()
                }
                _ => false,
            }
    }

    #[cfg(windows)]
    fn bind_field_preedit(&self, window: &Window) {
        use crate::terminal::ime::{bind_owner, Owner};
        if let Some(id) = self.input_line().composition_id() {
            bind_owner(window, Owner::Field(id));
        }
    }

    // A focus change and a late composition message can both arrive before
    // the next paint. Check ownership before routing to any editable field.
    #[cfg(windows)]
    fn cancel_orphaned_preedit(&mut self, window: &Window, cx: &mut Context<Self>) -> bool {
        use crate::terminal::ime::{owner, Owner};
        match owner(window) {
            None => return false,
            Some(Owner::Terminal(id)) => {
                if self.ime_preedit.as_ref().is_some_and(|mark| mark.owner == id)
                    && self.terminal_is_target(window)
                    && self.focused_pane().is_some_and(|p| p.id == id && self.terminal_focus.owns(&p))
                {
                    return false;
                }
                self.ime_preedit = None;
            }
            Some(Owner::Field(id)) => {
                if workspace_active(window) && self.focus_handle.is_focused(window)
                    && self.close_prompt.is_none() && self.paste_prompt.is_none()
                    && self.footer.popup.is_none() && !self.imports.alert(false)
                    && self.text_query().is_some() && self.input_line().composition_id() == Some(id)
                {
                    return false;
                }
                // The original editor may still be parked behind a menu.
                // Discard only its preedit, preserving any new selection.
                if let Some((line, _, _)) = self.workspace_host.as_mut().and_then(|form| form.active_line()) {
                    if line.composition_id() == Some(id) { line.blur(); }
                }
                for line in [&mut self.palette_query, &mut self.footer.line] {
                    if line.composition_id() == Some(id) {
                        line.blur();
                    }
                }
            }
        }
        crate::terminal::ime::cancel(window, cx);
        cx.notify();
        true
    }

    // Dispatch DEC focus reports before the first key or text, including a
    // tab switch and new input delivered between two renders.
    fn sync_terminal_target(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let target = if self.terminal_is_target(window) {
            self.focused_pane().filter(|p| p.accepts_input())
        } else {
            None
        };
        // While Find owns the keyboard, ordinary repaints must not cancel
        // the terminal's independent any-motion mouse tracking.
        let tracking_find = matches!(self.overlay, ActiveOverlay::Find { .. })
            && !self.terminal_focus.active()
            && self.terminal_motion_allowed();
        if !tracking_find && self.update_terminal_focus(target) {
            self.ime_preedit = None;
            self.blink.restart(std::time::Instant::now());
        }
        #[cfg(windows)]
        self.cancel_orphaned_preedit(window, cx);
    }

    fn prepare_terminal_input(&mut self, window: &mut Window, cx: &mut Context<Self>) -> bool {
        self.window_active = workspace_active(window);
        self.sync_terminal_target(window, cx);
        self.terminal_is_target(window)
            && self.focused_pane().is_some_and(|pane| self.terminal_focus.owns(&pane))
    }

    fn terminal_key_up(&mut self, ev: &gpui::KeyUpEvent, window: &mut Window, cx: &mut Context<Self>) {
        if self.ime_preedit.is_none()
            && workspace_active(window)
            && self.terminal_is_target(window)
            && self.focused_pane().is_some_and(|pane| {
                self.terminal_focus.owns(&pane) && pane.key_up(&ev.keystroke, self.prefs.option_key)
            })
        {
            cx.stop_propagation();
        }
    }

    // Moving pane cards have their own occluding hitboxes. Continue active
    // drags there as well as on the stationary workspace background.
    fn workspace_pointer_move(
        &mut self,
        ev: &MouseMoveEvent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.workspace_host.is_some() { return; }
        if self.resizing.is_some() {
            self.update_resize(ev, window, cx);
            return;
        }
        self.cancel_interrupted_terminal();
        if !self.aux_motion(ev)
            && !self.drag_selection(ev, cx)
            && !self.history_drag(ev, cx)
        {
            self.update_resize(ev, window, cx);
        }
    }

    fn handle_key_down(&mut self, ev: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        self.window_active = workspace_active(window);
        if !self.window_active {
            self.sync_terminal_target(window, cx);
            cx.stop_propagation();
            return;
        }
        if matches!(self.overlay, ActiveOverlay::None) {
            self.sync_terminal_target(window, cx);
        } else {
            // Retire the old field before the new editor's first ordinary
            // key generates WM_CHAR, even if the window has not repainted.
            #[cfg(windows)]
            self.cancel_orphaned_preedit(window, cx);
        }
        self.end_history_drag(cx);
        if ev.keystroke.key == "escape" && matches!(self.resizing, Some(ResizeDrag::Sidebar(_))) {
            self.end_resize(cx);
            cx.stop_propagation();
            return;
        }
        if self.import_key(false, ev, cx) { return; }
        if self.workspace_host.is_some() && self.close_prompt.is_none() && self.paste_prompt.is_none() {
            self.workspace_host_key(&ev.keystroke, cx);
            cx.stop_propagation();
            return;
        }
        if self.toolbar.interrupt_press() {
            cx.notify();
            if ev.keystroke.key == "escape" {
                window.prevent_default();
                cx.stop_propagation();
                return;
            }
        }
        if self.tab_input.pending() && ev.keystroke.key == "escape" {
            self.tab_input.cancel_press();
            window.prevent_default();
            cx.stop_propagation();
            return;
        }
        if self.tab_drag.pressed() {
            if ev.keystroke.key=="escape" {
                self.tab_input.cancel_press();
                self.tab_drag.cancel(self.prefs.motion);
                cx.stop_active_drag(window);
                cx.notify();
            }
            cx.stop_propagation();
            return;
        }
        if self.pane_drag.pressed() {
            if ev.keystroke.key == "escape" {
                self.cancel_handle(cx);
            }
            cx.stop_propagation();
            return;
        }
        if self.paste_prompt.is_some() {
            self.paste_key(ev, window, cx);
            cx.stop_propagation();
            return;
        }
        let ks = &ev.keystroke;
        if self.close_prompt.is_some() {
            if quit_alert::bring_forward(cx) {
                cx.stop_propagation();
                return;
            }
            self.close_prompt_key(ev, window, cx);
            cx.stop_propagation();
            return;
        }
        if self.tracking_menu() {
            let text = ks.key_char.as_deref().unwrap_or(&ks.key);
            if !ks.modifiers.control && !ks.modifiers.platform && !ks.modifiers.alt
                && ks.key != "space" && text.chars().count() == 1
                && !text.chars().any(char::is_control)
            {
                self.select_menu_text(text, window, cx);
                cx.stop_propagation();
                return;
            }
            self.menu_keys = Default::default();
        }
        if self.filter_key(ev, window, cx) {return;}
        if self.panel_open() && self.panel_key(ks, window, cx) {
            cx.stop_propagation();
            cx.notify();
            return;
        }
        if let ActiveOverlay::AppMenu(category, selection) = self.overlay {
            if self.app_menu_key(category, selection, ks, window, cx) {
                cx.stop_propagation();
                return;
            }
        }
        // Primary shortcut modifier: Ctrl on Windows/Linux, Cmd (platform) on macOS
        #[cfg(target_os = "macos")]
        let primary = ks.modifiers.platform;
        #[cfg(not(target_os = "macos"))]
        let primary = ks.modifiers.control;

        let shift = ks.modifiers.shift;
        let alt = ks.modifiers.alt;

        // The input method owns navigation, deletion and acceptance until commit.
        if self.ime_preedit.is_some() && !primary && !alt && matches!(self.overlay, ActiveOverlay::None) {
            cx.stop_propagation();
            return;
        }
        if ks.key == "escape" && self.cancel_link() {
            self.focus_handle.focus(window);
            cx.notify();
            return;
        }
        if matches!(self.overlay, ActiveOverlay::InlineSession{..}) {
            self.inline_session_key(ks, window, cx);
            return;
        }
        if ks.key == "escape" && self.session_headers.moving() {
            // SessionDragging keeps the group lifted through Escape until mouse-up.
            return;
        }
        if matches!(self.overlay, ActiveOverlay::TabMenu(_)) {
            self.tab_menu_key(ks, window, cx);
            return;
        }
        if matches!(self.overlay, ActiveOverlay::PaneMenu(_)) {
            self.pane_menu_key(ks, window, cx);
            return;
        }
        if matches!(self.overlay, ActiveOverlay::Shortcuts) {
            self.palette_mouse = Some(window.mouse_position());
            self.shortcut_key(ev, true, cx);
            return;
        }
        if let ActiveOverlay::Find { query, pane } = &mut self.overlay {
            if self.palette_query.marked(query).is_some() {
                if ks.key == "escape" {
                    self.palette_query.blur();
                    cx.notify();
                }
                cx.stop_propagation();
                return;
            }
            let id = *pane;
            match ks.key.as_str() {
                "escape" => self.close_find(id),
                "enter" => self.find_step(id, if shift || alt { -1 } else { 1 }),
                _ => {
                    if let Some(changed) = self.palette_query.key(query, ks, false, cx) {
                        if changed {
                            self.query_changed();
                        }
                        cx.stop_propagation();
                        cx.notify();
                        return;
                    }
                }
            }
            if matches!(ks.key.as_str(), "escape" | "enter") {
                cx.stop_propagation();
                cx.notify();
                return;
            }
        }
        // While the input method owns a candidate list, navigation and
        // confirmation must not select a command or another session.
        if matches!(self.overlay, ActiveOverlay::CommandPalette { .. } | ActiveOverlay::SessionSwitcher { .. } | ActiveOverlay::Relay(_))
            && self.overlay.query_line().is_some_and(|q| self.palette_query.marked(q).is_some())
        {
            if ks.key == "escape" {
                self.palette_query.blur();
                cx.notify();
            }
            cx.stop_propagation();
            return;
        }
        if matches!(self.overlay, ActiveOverlay::SessionSwitcher { .. }) {
            let key = crate::shortcuts::stroke(ks);
            let numbered = primary
                && !shift
                && !alt
                && matches!(
                    ks.key.as_str(),
                    "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9"
                );
            if (matches!(ks.key.as_str(), "up" | "down" | "enter") && !alt && !primary) || numbered
            {
                self.switcher_key(&key, window, cx);
                cx.stop_propagation();
                return;
            }
        }
        if let ActiveOverlay::CommandPalette { query, .. }
        | ActiveOverlay::SessionSwitcher { query, .. } = &mut self.overlay
        {
            let changed = match ks.key.as_str() {
                "up" | "down" | "enter" if !primary && !alt => {
                    self.palette_nav(&ks.key, window, cx);
                    cx.stop_propagation();
                    return;
                }
                "escape" if query.is_empty() => {
                    self.overlay = ActiveOverlay::None;
                    self.palette_return = None;
                    self.focus_navigation_target(window);
                    cx.notify();
                    return;
                }
                "escape" => {
                    self.palette_query.focus(query, true);
                    self.palette_query.commit(query, None, "", false);
                    Some(true)
                }
                _ => self.palette_query.key(query, ks, false, cx),
            };
            if let Some(changed) = changed {
                if changed {
                    self.query_changed();
                }
                self.palette_mouse = Some(window.mouse_position());
                cx.stop_propagation();
                cx.notify();
                return;
            }
        }
        if self.relay_key(ks, window, cx) {
            cx.stop_propagation();
            cx.notify();
            return;
        }
        if let ActiveOverlay::Hosts(page) = &mut self.overlay {
            let marked = self.palette_query.marked(&page.query).is_some();
            if page.pending.is_some() && ks.key != "escape"
                || marked && matches!(ks.key.as_str(), "enter" | "tab" | "up" | "down")
            {
                cx.stop_propagation();
                return;
            }
            if !(ks.key == "backspace" && page.query.is_empty()) {
                if let Some(changed) = self.palette_query.key(&mut page.query, ks, false, cx) {
                    if changed {
                        self.palette_transition.cancel_press();
                        page.edited(&mut self.palette_query);
                        self.menu_scroll.scroll_to_item(0);
                    }
                    self.palette_mouse = Some(window.mouse_position());
                    cx.stop_propagation();
                    cx.notify();
                    return;
                }
            }
        }
        if let ActiveOverlay::Choices(choices::Choices { query, .. }) = &mut self.overlay {
            if !(ks.key == "backspace" && query.is_empty()) {
                if let Some(changed) = self.palette_query.key(query, ks, false, cx) {
                    if changed {
                        self.query_changed();
                    }
                    cx.stop_propagation();
                    cx.notify();
                    return;
                }
            }
        }
        if let ActiveOverlay::Value { text, .. } = &mut self.overlay {
            if ks.key == "enter" && self.palette_query.marked(text).is_some() {
                cx.stop_propagation();
                return;
            }
            if ks.key == "backspace" && text.is_empty() && self.palette_query.marked(text).is_none() {
                self.return_to_palette();
                cx.stop_propagation();
                cx.notify();
                return;
            }
            if let Some(changed) = self.palette_query.key(text, ks, false, cx) {
                if changed {
                    self.query_changed();
                }
                cx.stop_propagation();
                cx.notify();
                return;
            }
        }
        if ks.key == "escape" && !self.filter_focused {
            match &mut self.overlay {
                ActiveOverlay::Value { text, .. } => {
                    if text.is_empty() && self.palette_query.marked(text).is_none() {
                        self.return_to_palette();
                    } else {
                        text.clear();
                        self.palette_query.start_edit("");
                        self.query_changed();
                    }
                    cx.notify();
                    return;
                }
                _ => {}
            }
        }
        let chord = crate::shortcuts::stroke(ks);
        let action = match self.sequence_key(&chord, ev.is_held, window, cx) {
            sequence_ui::Resolution::Wait => {
                cx.stop_propagation();
                return;
            }
            sequence_ui::Resolution::Forward => {
                self.forward_terminal_key(ev, None, cx);
                return;
            }
            sequence_ui::Resolution::Run(action) => Some(action),
            sequence_ui::Resolution::Pass => {
                let finding = chord == "ctrl-shift-g"
                    && self.path_panel.is_none()
                    && !self.panel_open()
                    && matches!(
                        self.overlay,
                        ActiveOverlay::Find { .. } | ActiveOverlay::None
                    )
                    && self
                        .focused_pane()
                        .is_some_and(|pane| self.find_bars.contains_key(&pane.id));
                self.prefs.shortcuts.lookup_workspace(&chord, finding)
            }
        };
        // ActivityKeyboardView leaves unbound modified keys with the
        // popover. Only a workspace command can take over from its filter.
        if self.panel_open() && action.is_none() {
            cx.stop_propagation();
            return;
        }
        if action.is_none()
            && !self.filter_focused
            && self.ime_preedit.is_none()
            && matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. }
            )
        {
            let top = match chord.as_str() {
                "ctrl-home" => Some(true),
                "ctrl-end" => Some(false),
                _ => None,
            };
            if let Some(top) = top {
                self.history_key(AppCommand::ScrollEdge(top));
                cx.stop_propagation();
                cx.notify();
                return;
            }
        }
        if self.panel_open()
            && !action.is_some_and(|a| a.command == AppCommand::ToggleActivity)
        {
            self.dismiss_activity_panel();
            cx.notify();
            if ks.key == "escape" {
                return;
            }
        }
        if chord == "ctrl-v" && !matches!(self.overlay, ActiveOverlay::None) {
            self.insert_committed_text(
                &cx.read_from_clipboard()
                    .and_then(|item| item.text())
                    .unwrap_or_default(),
            );
            cx.notify();
            return;
        }
        if chord == "ctrl-enter" {
            if let ActiveOverlay::CommandPalette { query, selected } = &self.overlay {
                let rows = self.palette_rows(query, window, cx);
                if let Some(target) = rows
                    .get(*selected)
                    .or_else(|| rows.first())
                    .map(|row| row.target)
                {
                    let binding=match target {
                        palette_results::Target::Command(cmd)=>crate::shortcuts::ACTIONS.iter().find(|a|a.command==cmd).copied().map(crate::shortcuts::Recording::from),
                        palette_results::Target::Lua(id,index)=>self.prefs.shortcuts.file.0.as_ref().filter(|p|p.id==id)
                            .and_then(|p|p.configured.iter().position(|c|c.definition==index && c.rule.args.is_null()))
                            .map(|i|crate::shortcuts::Recording::Configured(id,i)),
                        _=>None,
                    };
                    if let Some(binding) = binding {
                        self.execute_command(AppCommand::ChangeShortcut, window, cx);
                        let index = (!binding.keys(&self.prefs.shortcuts).is_empty()).then_some(0);
                        self.begin_binding(true, binding, index);
                        self.palette_editor.from_root = true;
                        cx.notify();
                    }
                }
                return;
            }
        }
        if let Some(action) = action {
            use AppCommand::*;
            let enabled = match action.command {
                ChooseTab(_) => !self.filter_focused
                    && self.ime_preedit.is_none()
                    && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }),
                PreviousTab | NextTab | PreviousSession | NextSession | ToggleActivity
                | FocusPane(_) | FocusNextPane | FocusPreviousPane =>
                    matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }),
                // Keep disabled update shortcuts available to the terminal.
                InstallUpdate | RelaunchUpdateWhenIdle => false,
                ToggleVisibility => false, // Windows delivers the registered chord through WM_HOTKEY.
                ScrollPage(_) | JumpPrompt(_) => {
                    !self.filter_focused
                        && self.ime_preedit.is_none()
                        && matches!(
                            self.overlay,
                            ActiveOverlay::None | ActiveOverlay::Find { .. }
                        )
                }
                FindStep(_) => {
                    self.focused_pane()
                        .is_some_and(|pane| self.find_bars.contains_key(&pane.id))
                        || self.prefs.shortcuts.custom(action)
                }
                InsertPath => {
                    self.can_insert_path()
                        && (self.directory_open() || matches!(
                            self.overlay,
                            ActiveOverlay::None | ActiveOverlay::CommandPalette { .. }
                        ))
                }
                FocusTabFilter => self.prefs.tab_style.is_sidebar() && matches!(
                    self.overlay,
                    ActiveOverlay::None | ActiveOverlay::Find { .. } | ActiveOverlay::CommandPalette { .. }
                ),
                GoToDirectory => self.can_open_directory() && matches!(
                    self.overlay,
                    ActiveOverlay::None | ActiveOverlay::Choices(_) | ActiveOverlay::CommandPalette { .. }
                        | ActiveOverlay::Find { .. }
                ),
                OpenSettings | OpenDiagnostics | OpenAgents | OpenOnboarding | ShowHelp | GrantPermissions | InstallAgents | OpenCommandPalette | OpenSessionSwitcher
                | Find | NewSession | NewSessionOnHost | NewTab | NewWindow | PasteClipboard
                | ToggleSidebar | FontLarger | FontSmaller | FontReset | ImportThemeFile | ChangeShortcut
                | ToggleFullScreen => true,
                _ => matches!(self.overlay, ActiveOverlay::None),
            };
            if enabled {
                if !ev.is_held
                    || matches!(
                        action.command,
                        FontLarger
                            | FontSmaller
                            | ScrollPage(_)
                            | JumpPrompt(_)
                            | FindStep(_)
                            | PreviousTab
                            | NextTab
                            | FocusPane(_)
                            | FocusNextPane
                            | FocusPreviousPane
                    )
                {
                    self.execute_command(action.command, window, cx);
                }
                cx.stop_propagation();
                return;
            }
        }
        if ks.key == "f10"
            && !ks.modifiers.modified()
            && !ev.is_held
            && matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. }
            )
        {
            self.collect_menu_windows(cx);
            self.remember_menu_find();
            self.menu_scroll = gpui::ScrollHandle::new();
            self.menu_mouse = Some(window.mouse_position());
            self.overlay = ActiveOverlay::AppMenu(AppMenuCategory::Fugue, None);
            cx.stop_propagation();
            cx.notify();
            return;
        }

        if self.filter_editing() {
            if let Some(ch) = ks.key_char.as_deref().filter(|ch| !ch.is_empty() && !primary && !alt) {
                self.insert_committed_text(ch);
                cx.notify();
            }
            return;
        }

        match &mut self.overlay {
            ActiveOverlay::Shortcuts | ActiveOverlay::PaneMenu(_) | ActiveOverlay::TabMenu(_)
            | ActiveOverlay::InlineSession { .. } => unreachable!(),
            ActiveOverlay::Choices(_) => self.choices_key(ks, window, cx),
            ActiveOverlay::Value { text, .. } => {
                match ks.key.as_str() {
                    "up" | "down" => self.move_value(ks.key == "up", window),
                    "enter" | "return" => self.submit_value(),
                    _ if !primary && !alt => {
                        if let Some(ch) = &ks.key_char {
                            self.palette_query.commit(text,None,ch,false);
                            self.query_changed();
                            cx.stop_propagation();
                        }
                    }
                    _ => {}
                }
                cx.notify();
            }
            ActiveOverlay::None => {
                // Explicit keymap forwarding above keeps the raw keystroke.
                // Only translate shell editing keys when the terminal owns input.
                if self.ime_preedit.is_some() {
                    cx.stop_propagation();
                    return;
                }
                self.forward_terminal_key(ev, crate::shortcuts::shell_editing_key(&chord), cx);
            }
            ActiveOverlay::AppMenu(..)
            | ActiveOverlay::Settings(_)
            | ActiveOverlay::EditHost(_) => {
                if ks.key == "escape" {
                    self.overlay = ActiveOverlay::None;
                    cx.notify();
                }
            }
            ActiveOverlay::Find { .. }
            | ActiveOverlay::Relay(_)
            | ActiveOverlay::CommandPalette { .. }
            | ActiveOverlay::SessionSwitcher { .. } => {
                if let Some(ch) = ks
                    .key_char
                    .as_deref()
                    .filter(|s| !s.is_empty() && !primary && !alt)
                {
                    self.palette_mouse = Some(window.mouse_position());
                    self.insert_committed_text(ch);
                    cx.notify();
                }
            }
            ActiveOverlay::Hosts(_) => self.host_palette_key(ks, window, cx),
        }
    }

    // Native-style menus borrow keyboard focus without replacing the Find
    // editor. Retain its selection and undo stack across menu navigation.
    fn remember_menu_find(&mut self) {
        self.menu_keys = Default::default();
        match &self.overlay {
            ActiveOverlay::Find { pane, query } => self.menu_find = Some((*pane, query.clone())),
            ActiveOverlay::TabMenu(_) | ActiveOverlay::AppMenu(..) | ActiveOverlay::PaneMenu(_) => {}
            _ => self.menu_find = None,
        }
    }

    fn dismiss_app_menu(&mut self, restore: bool) {
        self.menu_keys = Default::default();
        let old = std::mem::replace(&mut self.overlay, ActiveOverlay::None);
        self.menu_motion.dismiss(old);
        if let Some((pane, query)) = self.menu_find.take() {
            // Return the editor to its pane even when the command is about
            // to move it or replace the active input with a different UI.
            self.overlay = ActiveOverlay::Find { pane, query };
            if !restore || !self.find_bars.contains_key(&pane)
                || self.focused_pane().is_none_or(|p| p.id != pane)
            {
                self.blur_find();
            }
        }
    }

    fn tracking_menu(&self) -> bool {
        matches!(self.overlay, ActiveOverlay::TabMenu(_) | ActiveOverlay::PaneMenu(_) | ActiveOverlay::AppMenu(..))
    }

    // AppKit menus select by the visible, localized title. Keep committed
    // input out of the terminal and leave activation to Return or Space.
    fn select_menu_text(&mut self, text: &str, window: &Window, cx: &mut Context<Self>) {
        match &mut self.overlay {
            ActiveOverlay::TabMenu(m) => m.type_select(&mut self.menu_keys, text, window),
            ActiveOverlay::PaneMenu(m) => m.type_select(&mut self.menu_keys, text, window),
            ActiveOverlay::AppMenu(cat, selected) => {
                let (cat, current) = (*cat, *selected);
                let items = self.menu_items(cat, window);
                let language = self.prefs.language;
                let windows = &self.menu_windows;
                let labels: Vec<_> = items.iter().map(|item| {
                    if !item.enabled {
                        return "";
                    }
                    if let Some(AppCommand::ActivateWindow(id)) = item.command {
                        if let Some(entry) = windows.iter().find(|e| e.id == id) {
                            return entry.title.as_str();
                        }
                    }
                    language.text(item.title)
                }).collect();
                self.menu_mouse = Some(window.mouse_position());
                if let Some(i) = self.menu_keys.select_prefix(text, current, &labels, std::time::Instant::now()) {
                    self.select_app_menu_row(cat, Some(i));
                }
            }
            _ => return,
        }
        cx.notify();
    }

    fn select_app_menu_row(&mut self, cat: AppMenuCategory, row: Option<usize>) {
        if let Some(index) = row {
            if cat == AppMenuCategory::Pane {
                self.pane_menu_scroll.scroll_to_item(index);
            } else if cat.parent().is_none() {
                self.menu_scroll.scroll_to_item(index);
            }
        }
        self.overlay = ActiveOverlay::AppMenu(cat, row);
    }

    fn app_menu_key(
        &mut self,
        cat: AppMenuCategory,
        current: Option<usize>,
        key: &gpui::Keystroke,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let items = self.menu_items(cat, window);
        // Layout, scrolling and localization may put another row beneath a
        // stationary pointer. Keep the keyboard selection until it moves.
        self.menu_mouse = Some(window.mouse_position());
        use AppMenuCategory as Cat;
        let child = current.and_then(|i| items.get(i))
            .filter(|item| item.enabled).and_then(|item| item.submenu);
        match key.key.as_str() {
            "right" | "enter" | "return" | "space" if child.is_some() => {
                let child = child.unwrap();
                let row = AppMenuItemSpec::navigate(&self.menu_items(child, window), None, true);
                if child == Cat::Pane {
                    self.pane_menu_scroll = gpui::ScrollHandle::new();
                }
                self.overlay = ActiveOverlay::AppMenu(child, row);
            }
            "escape" | "left" if cat.parent().is_some() => {
                let parent = cat.parent().unwrap();
                let row = self.menu_items(parent, window)
                    .iter().position(|item| item.submenu == Some(cat));
                self.overlay = ActiveOverlay::AppMenu(parent, row);
            }
            "right" if cat.parent().is_some() => {}
            "escape" | "f10" => self.dismiss_app_menu(true),
            "left" | "right" => {
                let next = cat.adjacent(key.key == "right");
                self.menu_scroll = gpui::ScrollHandle::new();
                let row = AppMenuItemSpec::navigate(&self.menu_items(next, window), None, true);
                self.overlay = ActiveOverlay::AppMenu(next, row);
            }
            "up" | "down" | "home" | "end" => {
                let first = matches!(key.key.as_str(), "home" | "end");
                let forward = matches!(key.key.as_str(), "home" | "down");
                let row =
                    AppMenuItemSpec::navigate(&items, if first { None } else { current }, forward);
                self.select_app_menu_row(cat, row);
            }
            "enter" | "return" | "space" => {
                if let Some(cmd) = current
                    .and_then(|i| items.get(i))
                    .filter(|item| item.enabled)
                    .and_then(|item| item.command)
                {
                    self.execute_command(cmd, window, cx);
                }
            }
            _ => return false,
        }
        cx.notify();
        true
    }

    fn menu_items(&self, cat: AppMenuCategory, window: &Window) -> Vec<AppMenuItemSpec> {
        let mut items = match cat {
            AppMenuCategory::Fugue => vec![
                AppMenuItemSpec::action("About Fugue", "", AppCommand::AboutFugue),
                AppMenuItemSpec::action("Check for Updates...", "", AppCommand::CheckForUpdates),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Settings…", "Ctrl+,", AppCommand::OpenSettings),
                AppMenuItemSpec::action(
                    "Fugue Diagnostics…",
                    "Ctrl+Shift+,",
                    AppCommand::OpenDiagnostics,
                ),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Quit Fugue", "", AppCommand::QuitFugue),
            ],
            AppMenuCategory::File => {
                AppMenuItemSpec::file(window.modifiers().alt, self.can_open_directory())
            }
            AppMenuCategory::Edit if self.menu_find.is_some() => vec![
                AppMenuItemSpec::action("Undo", "Ctrl+Z", AppCommand::EditFind("ctrl-z")),
                AppMenuItemSpec::action(
                    "Redo",
                    "Ctrl+Shift+Z",
                    AppCommand::EditFind("ctrl-shift-z"),
                ),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Cut", "Ctrl+X", AppCommand::EditFind("ctrl-x")),
                AppMenuItemSpec::action("Copy", "Ctrl+C", AppCommand::EditFind("ctrl-c")),
                AppMenuItemSpec::action("Paste", "Ctrl+V", AppCommand::EditFind("ctrl-v")),
                AppMenuItemSpec::action("Delete", "", AppCommand::EditFind("delete")),
                AppMenuItemSpec::action("Select All", "Ctrl+A", AppCommand::EditFind("ctrl-a")),
                AppMenuItemSpec::action("Insert Path…", "Ctrl+Alt+I", AppCommand::InsertPath),
                AppMenuItemSpec::branch(AppMenuCategory::Find),
            ],
            AppMenuCategory::Edit => vec![
                // A terminal selection is read-only. Native editing commands
                // never forward Ctrl+Z, Ctrl+X or Delete to the foreground job.
                AppMenuItemSpec::unavailable("Undo", "Ctrl+Z"),
                AppMenuItemSpec::unavailable("Redo", "Ctrl+Shift+Z"),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::unavailable("Cut", "Ctrl+X"),
                AppMenuItemSpec::action("Copy", "Ctrl+Shift+C", AppCommand::CopySelection),
                AppMenuItemSpec::action("Paste", "Ctrl+Shift+V", AppCommand::PasteClipboard),
                AppMenuItemSpec::unavailable("Delete", ""),
                AppMenuItemSpec::action("Select All", "Ctrl+Shift+A", AppCommand::SelectAll),
                AppMenuItemSpec::action("Insert Path…", "Ctrl+Alt+I", AppCommand::InsertPath),
                AppMenuItemSpec::branch(AppMenuCategory::Find),
            ],
            AppMenuCategory::Find => vec![
                AppMenuItemSpec::action("Find…", "Ctrl+F", AppCommand::Find),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Find Next", "Ctrl+G", AppCommand::FindStep(1)),
                AppMenuItemSpec::action("Find Previous", "", AppCommand::FindStep(-1)),
            ],
            AppMenuCategory::View => vec![
                AppMenuItemSpec::action(
                    "Command Palette…",
                    "Ctrl+Shift+P",
                    AppCommand::OpenCommandPalette,
                ),
                AppMenuItemSpec::action(
                    "Change Session…",
                    "Ctrl+K",
                    AppCommand::OpenSessionSwitcher,
                ),
                AppMenuItemSpec::action("Refresh Sessions", "", AppCommand::RefreshSessions),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::branch(AppMenuCategory::Pane),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::branch(AppMenuCategory::Customize),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Reset Font Size", "Ctrl+0", AppCommand::FontReset),
                AppMenuItemSpec::action("Increase Font Size", "Ctrl++", AppCommand::FontLarger),
                AppMenuItemSpec::action("Decrease Font Size", "Ctrl+-", AppCommand::FontSmaller),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Toggle Sidebar", "Ctrl+/", AppCommand::ToggleSidebar),
                AppMenuItemSpec::action("Show Activity", "Ctrl+.", AppCommand::ToggleActivity),
                AppMenuItemSpec::action("Focus Tab Filter", "", AppCommand::FocusTabFilter),
                AppMenuItemSpec::action(
                    if window.is_fullscreen() {
                        "Exit Full Screen"
                    } else {
                        "Enter Full Screen"
                    },
                    "",
                    AppCommand::ToggleFullScreen,
                ),
            ],
            AppMenuCategory::Customize => vec![
                AppMenuItemSpec::action("Change Theme…", "", AppCommand::ChangeTheme),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::branch(AppMenuCategory::Scheme),
                AppMenuItemSpec::branch(AppMenuCategory::Tabs),
                AppMenuItemSpec::branch(AppMenuCategory::Panes),
                AppMenuItemSpec::branch(AppMenuCategory::Interface),
            ],
            AppMenuCategory::Scheme => {
                let current = (!self.prefs.follow_system).then_some(self.prefs.dark_mode);
                let choice = |title, dark| {
                    AppMenuItemSpec::check(title, "", current == dark, AppCommand::SetColorScheme(dark))
                };
                vec![choice("Auto", None), AppMenuItemSpec::sep(),
                     choice("Light", Some(false)), choice("Dark", Some(true))]
            }
            AppMenuCategory::Tabs => vec![
                AppMenuItemSpec::check("Above", "", self.prefs.tab_style == TabStyle::Above, AppCommand::TabStyleAbove),
                AppMenuItemSpec::check("Left Side", "", self.prefs.tab_style == TabStyle::Left, AppCommand::TabStyleLeft),
                AppMenuItemSpec::check("Right Side", "", self.prefs.tab_style == TabStyle::Right, AppCommand::TabStyleRight),
            ],
            AppMenuCategory::Panes => vec![
                AppMenuItemSpec::check("Comfortable", "", self.prefs.pane_style == PaneStyle::Comfortable, AppCommand::ComfortablePanes),
                AppMenuItemSpec::check("Compact", "", self.prefs.pane_style == PaneStyle::Compact, AppCommand::CompactPanes),
            ],
            AppMenuCategory::Interface => vec![
                AppMenuItemSpec::check("Classic", "", !self.prefs.glass, AppCommand::SetInterfaceStyle(false)),
                AppMenuItemSpec::check("Glass", "", self.prefs.glass, AppCommand::SetInterfaceStyle(true)),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::check("Tint with theme", "", self.prefs.tint_with_theme,
                    AppCommand::TogglePreference(crate::palette_options::Switch::Tint)),
            ],
            AppMenuCategory::Pane => vec![
                AppMenuItemSpec::action("Split Left", "", AppCommand::SplitLeft),
                AppMenuItemSpec::action("Split Right", "Ctrl+D", AppCommand::SplitColumns),
                AppMenuItemSpec::action("Split Up", "", AppCommand::SplitUp),
                AppMenuItemSpec::action("Split Down", "Ctrl+Shift+D", AppCommand::SplitRows),
                AppMenuItemSpec::action("Split Best Fit", "", AppCommand::SplitBestFit),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action(
                    if self.float_state() == Some(true) {
                        "Dock Pane"
                    } else {
                        "Float Pane"
                    },
                    "Ctrl+Alt+Enter",
                    AppCommand::ToggleFloating,
                ),
                AppMenuItemSpec::action("New Floating Pane", "", AppCommand::NewFloatingPane),
                AppMenuItemSpec::action(
                    "Minimize Floating Window",
                    "Ctrl+Alt+M",
                    AppCommand::MinimizeFloating,
                ),
                AppMenuItemSpec::action(
                    "Minimize Floating Windows",
                    "Ctrl+Alt+Shift+Enter",
                    AppCommand::MinimizeAllFloating,
                ),
                AppMenuItemSpec::action("Zoom Pane", "Ctrl+Shift+Enter", AppCommand::ZoomPane),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action(
                    "Focus Left",
                    "",
                    AppCommand::FocusPane(Direction::Left),
                ),
                AppMenuItemSpec::action(
                    "Focus Right",
                    "",
                    AppCommand::FocusPane(Direction::Right),
                ),
                AppMenuItemSpec::action("Focus Up", "", AppCommand::FocusPane(Direction::Up)),
                AppMenuItemSpec::action(
                    "Focus Down",
                    "",
                    AppCommand::FocusPane(Direction::Down),
                ),
                AppMenuItemSpec::action("Focus Previous Pane", "", AppCommand::FocusPreviousPane),
                AppMenuItemSpec::action("Focus Next Pane", "", AppCommand::FocusNextPane),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action(
                    "Move Pane Left",
                    "",
                    AppCommand::MovePane(Direction::Left),
                ),
                AppMenuItemSpec::action(
                    "Move Pane Right",
                    "",
                    AppCommand::MovePane(Direction::Right),
                ),
                AppMenuItemSpec::action("Move Pane Up", "", AppCommand::MovePane(Direction::Up)),
                AppMenuItemSpec::action(
                    "Move Pane Down",
                    "",
                    AppCommand::MovePane(Direction::Down),
                ),
            ],
            AppMenuCategory::Help => vec![
                AppMenuItemSpec::action("Fugue Help", "Ctrl+Shift+/", AppCommand::ShowHelp),
            ],
            AppMenuCategory::Window => vec![
                AppMenuItemSpec::action("Minimize", "", AppCommand::MinimizeWindow),
                AppMenuItemSpec::action("Zoom", "", AppCommand::ZoomWindow),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action(
                    "Fugue Diagnostics",
                    "Ctrl+Shift+,",
                    AppCommand::OpenDiagnostics,
                ),
                AppMenuItemSpec::action("Fugue Agents", "", AppCommand::OpenAgents),
                AppMenuItemSpec::action(
                    "Fugue Server Settings…",
                    "",
                    AppCommand::ServerSettings,
                ),
                AppMenuItemSpec::action("Pair Mobile Device…", "", AppCommand::ManageRemoteHosts),
                AppMenuItemSpec::action("Copy Version Info", "", AppCommand::CopyVersionInfo),
                AppMenuItemSpec::action("Copy Debug Info", "", AppCommand::CopyDebugInfo),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Show Previous Tab", "", AppCommand::PreviousTab),
                AppMenuItemSpec::action("Show Next Tab", "", AppCommand::NextTab),
                AppMenuItemSpec::action("Move Tab Backward", "", AppCommand::MoveTab(-1)),
                AppMenuItemSpec::action("Move Tab Forward", "", AppCommand::MoveTab(1)),
                AppMenuItemSpec::sep(),
                AppMenuItemSpec::action("Previous Session", "", AppCommand::PreviousSession),
                AppMenuItemSpec::action("Next Session", "", AppCommand::NextSession),
            ],
        };
        if cat == AppMenuCategory::Fugue && self.server_update.is_some() {
            let mut item = AppMenuItemSpec::action("Update Fugue Server…", "", AppCommand::UpdateServer);
            item.enabled = self.server_update_offer().is_some();
            items.insert(2, item);
        }
        if matches!(cat, AppMenuCategory::Edit | AppMenuCategory::Find) {
            let pane = self.focused_pane();
            for item in &mut items {
                item.enabled = match item.command {
                    Some(AppCommand::EditFind(key)) => {
                        self.menu_find.as_ref().is_some_and(|(_, query)| match key {
                            "ctrl-z" => self.palette_query.can_undo(),
                            "ctrl-shift-z" => self.palette_query.can_redo(),
                            "ctrl-c" | "ctrl-x" | "delete" => {
                                !self.palette_query.selected(query).is_empty()
                            }
                            "ctrl-a" => !query.is_empty(),
                            _ => true,
                        })
                    }
                    Some(AppCommand::CopySelection) => pane
                        .as_ref()
                        .is_some_and(|p| p.selection.lock().unwrap().is_some()),
                    Some(AppCommand::InsertPath) => self.can_insert_path(),
                    Some(AppCommand::PasteClipboard) => self.can_paste_into_pane(),
                    Some(AppCommand::FindStep(_)) => pane
                        .as_ref()
                        .and_then(|p| self.find_bars.get(&p.id))
                        .is_some_and(|bar| bar.enabled(1)),
                    Some(_) => pane.is_some(),
                    None => item.submenu.is_some() && pane.is_some(),
                };
            }
        }
        if cat == AppMenuCategory::View && !self.prefs.tab_style.is_sidebar() {
            for item in &mut items {
                if matches!(item.command, Some(AppCommand::ToggleSidebar | AppCommand::FocusTabFilter)) {
                    item.enabled = false;
                }
            }
        }
        if cat == AppMenuCategory::Pane {
            let actions = self.pane_actions(window);
            for item in &mut items {
                item.enabled = item.command.is_some_and(|cmd| actions.allowed(cmd));
            }
        }
        if cat == AppMenuCategory::Window {
            items.push(AppMenuItemSpec::sep());
            items.push(AppMenuItemSpec::action(
                "Bring All to Front",
                "",
                AppCommand::BringAllToFront,
            ));
            if !self.menu_windows.is_empty() {
                items.push(AppMenuItemSpec::sep());
                items.extend(self.menu_windows.iter().map(|entry| {
                    AppMenuItemSpec::check(
                        "Fugue",
                        "",
                        entry.id == self.window_id,
                        AppCommand::ActivateWindow(entry.id),
                    )
                }));
            }
            let actions = self.pane_actions(window);
            for item in &mut items {
                let disabled = match item.command {
                    Some(AppCommand::MinimizeWindow | AppCommand::ZoomWindow) => {
                        window.is_fullscreen()
                    }
                    Some(cmd @ (AppCommand::MoveTab(_) | AppCommand::NextTab | AppCommand::PreviousTab)) => {
                        !actions.allowed(cmd)
                    }
                    Some(AppCommand::PreviousSession | AppCommand::NextSession) => {
                        self.sessions.len() < 2
                    }
                    _ => false,
                };
                item.enabled = item.command.is_some() && !disabled;
            }
        }
        items
    }

    fn palette_catalog(prefs: &FuguePreferences, actions: &PaneActions) -> Vec<PaletteEntry> {
        use crate::palette_options::{Setting, Switch};
        let choice = |s: Setting| PaletteEntry::new(s.title(), "", AppCommand::Preference(s));
        let switch = |s: Switch| PaletteEntry::new(s.title(prefs), "", AppCommand::TogglePreference(s));
        let mut all = vec![
            PaletteEntry::new("Change Session…", "Ctrl+K", AppCommand::OpenSessionSwitcher),
            PaletteEntry::new("Rename Session", "", AppCommand::RenameSession),
            PaletteEntry::new("Rename Tab", "", AppCommand::RenameTab),
            PaletteEntry::new("New Session", "Ctrl+Shift+N", AppCommand::NewSession),
            PaletteEntry::new(
                "New Session on Host…",
                "Ctrl+Alt+Shift+N",
                AppCommand::NewSessionOnHost,
            ),
            PaletteEntry::new("New Local Session", "", AppCommand::NewLocalSession),
            PaletteEntry::new("Add Remote Host…", "", AppCommand::AddRemoteHost),
            PaletteEntry::new("Edit Remote Host…", "", AppCommand::EditRemoteHost),
            PaletteEntry::new("Manage Remote Hosts…", "", AppCommand::ManageRemoteHosts),
            PaletteEntry::new("New Tab", "Ctrl+T", AppCommand::NewTab),
            PaletteEntry::new(
                "Go to Directory…",
                "Ctrl+Shift+G",
                AppCommand::GoToDirectory,
            ),
            PaletteEntry::new("New Window", "Ctrl+N", AppCommand::NewWindow),
            PaletteEntry::new("Show Previous Tab", "", AppCommand::PreviousTab),
            PaletteEntry::new("Show Next Tab", "", AppCommand::NextTab),
            PaletteEntry::new("Move Tab Backward", "", AppCommand::MoveTab(-1)),
            PaletteEntry::new("Move Tab Forward", "", AppCommand::MoveTab(1)),
            PaletteEntry::new("Move Tab to New Window", "", AppCommand::MoveTabToWindow),
            PaletteEntry::new("Move Tab to…", "", AppCommand::MoveTabTo),
            PaletteEntry::new("Close Tab", "Ctrl+Alt+W", AppCommand::CloseTab),
            PaletteEntry::new("Close Other Tabs", "", AppCommand::CloseOtherTabs),
            PaletteEntry::new("Previous Session", "", AppCommand::PreviousSession),
            PaletteEntry::new("Next Session", "", AppCommand::NextSession),
            PaletteEntry::new("Refresh Sessions", "", AppCommand::RefreshSessions),
            PaletteEntry::new(
                "Collapse Other Sessions",
                "",
                AppCommand::CollapseOtherSessions,
            ),
            PaletteEntry::new("Close Session", "", AppCommand::CloseSession),
            PaletteEntry::new("Close Window", "", AppCommand::CloseWindow),
            PaletteEntry::new(
                if actions.fullscreen { "Exit Full Screen" } else { "Enter Full Screen" },
                "",
                AppCommand::ToggleFullScreen,
            ),
            PaletteEntry::new("Split Pane Left", "", AppCommand::SplitLeft),
            PaletteEntry::new("Split Pane Right", "Ctrl+D", AppCommand::SplitColumns),
            PaletteEntry::new("Split Pane Up", "", AppCommand::SplitUp),
            PaletteEntry::new("Split Pane Down", "Ctrl+Shift+D", AppCommand::SplitRows),
            PaletteEntry::new("Split Pane Best Fit", "", AppCommand::SplitBestFit),
            PaletteEntry::new(
                if actions.floating == Some(true) {
                    "Dock Pane"
                } else {
                    "Float Pane"
                },
                "Ctrl+Alt+Enter",
                AppCommand::ToggleFloating,
            ),
            PaletteEntry::new(
                "Minimize Floating Window",
                "Ctrl+Alt+M",
                AppCommand::MinimizeFloating,
            ),
            PaletteEntry::new(
                "Minimize Floating Windows",
                "Ctrl+Alt+Shift+Enter",
                AppCommand::MinimizeAllFloating,
            ),
            PaletteEntry::new("Zoom Pane", "Ctrl+Shift+Enter", AppCommand::ZoomPane),
            PaletteEntry::new(
                "Focus Pane Left",
                "",
                AppCommand::FocusPane(Direction::Left),
            ),
            PaletteEntry::new(
                "Focus Pane Right",
                "",
                AppCommand::FocusPane(Direction::Right),
            ),
            PaletteEntry::new("Focus Pane Up", "", AppCommand::FocusPane(Direction::Up)),
            PaletteEntry::new(
                "Focus Pane Down",
                "",
                AppCommand::FocusPane(Direction::Down),
            ),
            PaletteEntry::new("Focus Previous Pane", "", AppCommand::FocusPreviousPane),
            PaletteEntry::new("Focus Next Pane", "", AppCommand::FocusNextPane),
            PaletteEntry::new("Move Pane Left", "", AppCommand::MovePane(Direction::Left)),
            PaletteEntry::new(
                "Move Pane Right",
                "",
                AppCommand::MovePane(Direction::Right),
            ),
            PaletteEntry::new("Move Pane Up", "", AppCommand::MovePane(Direction::Up)),
            PaletteEntry::new("Move Pane Down", "", AppCommand::MovePane(Direction::Down)),
            PaletteEntry::new("Move Pane to New Tab", "", AppCommand::MovePaneToNewTab),
            PaletteEntry::new("Move Pane to Tab…", "", AppCommand::MovePaneToTab),
            PaletteEntry::new("Balance Splits", "", AppCommand::BalanceSplits),
            PaletteEntry::new("Close Pane", "Ctrl+W", AppCommand::ClosePane),
            PaletteEntry::new("Close Other Panes", "", AppCommand::CloseOtherPanes),
            PaletteEntry::new("Find…", "Ctrl+F", AppCommand::Find),
            PaletteEntry::new("Jump to Previous Prompt", "Ctrl+↑", AppCommand::JumpPrompt(true)),
            PaletteEntry::new("Jump to Next Prompt", "Ctrl+↓", AppCommand::JumpPrompt(false)),
            PaletteEntry::new("Insert Path…", "Ctrl+Alt+I", AppCommand::InsertPath),
            PaletteEntry::new("Copy Pane ID", "", AppCommand::CopyPaneID),
            PaletteEntry::new("Clear Terminal", "", AppCommand::ClearTerminal),
            PaletteEntry::new("Reset Terminal", "", AppCommand::ResetTerminal),
            PaletteEntry::new("Copy from Pane", "", AppCommand::CopySelection),
            PaletteEntry::new("Paste into Pane", "", AppCommand::PasteClipboard),
            PaletteEntry::new("Select All in Pane", "", AppCommand::SelectAll),
            PaletteEntry::new("Rename Pane", "", AppCommand::RenamePane),
            PaletteEntry::new("Relay to Agent…", "Ctrl+Alt+R", AppCommand::AgentRelay),
            PaletteEntry::new("New Floating Pane", "", AppCommand::NewFloatingPane),
            PaletteEntry::new(
                "Scroll Page Up",
                "Shift+PageUp",
                AppCommand::ScrollPage(true),
            ),
            PaletteEntry::new(
                "Scroll Page Down",
                "Shift+PageDown",
                AppCommand::ScrollPage(false),
            ),
            PaletteEntry::new("Change Theme", "", AppCommand::ChangeTheme),
            PaletteEntry::new("Migrate theme from Ghostty config", "", AppCommand::MigrateGhosttyTheme),
            PaletteEntry::new("Import Theme File…", "", AppCommand::ImportThemeFile),
            choice(Setting::Interface),
            switch(Switch::Tint),
            choice(Setting::Font),
            PaletteEntry::new("Change Terminal Font Size", "", AppCommand::SetFontSize),
            choice(Setting::PaddingColor),
            choice(Setting::Foreground),
            choice(Setting::Background),
            choice(Setting::Copy),
            switch(Switch::RoundedSelection),
            switch(Switch::Smoothing),
            switch(Switch::Ligatures),
            choice(Setting::Synthesis),
            switch(Switch::DisplayP3),
            choice(Setting::Cursor),
            choice(Setting::OptionKey),
            switch(Switch::ForceCursor),
            PaletteEntry::new("Change Cursor Blink Interval", "", AppCommand::CursorBlink),
            PaletteEntry::new(
                if prefs.cursor_shaders {
                    "Disable Cursor Shaders"
                } else {
                    "Enable Cursor Shaders"
                },
                "",
                AppCommand::ToggleCursorShaders,
            ),
            choice(Setting::Shader),
            PaletteEntry::new("Comfortable Pane Style", "", AppCommand::ComfortablePanes),
            PaletteEntry::new("Compact Pane Style", "", AppCommand::CompactPanes),
            PaletteEntry::new(
                if prefs.behavior.autobalance {
                    "Disable Autobalance Splits"
                } else {
                    "Enable Autobalance Splits"
                },
                "",
                AppCommand::ToggleAutobalance,
            ),
            PaletteEntry::new(
                if prefs.behavior.follow_mouse {
                    "Disable Focus Follows Mouse"
                } else {
                    "Enable Focus Follows Mouse"
                },
                "",
                AppCommand::ToggleFocusFollowsMouse,
            ),
            PaletteEntry::new(
                if prefs.highlight_active_pane {
                    "Hide Border on Active Pane"
                } else {
                    "Show Border on Active Pane"
                },
                "",
                AppCommand::TogglePaneBorder,
            ),
            PaletteEntry::new("Tabs Above", "", AppCommand::TabStyleAbove),
            PaletteEntry::new("Tabs on Left Side", "", AppCommand::TabStyleLeft),
            PaletteEntry::new("Tabs on Right Side", "", AppCommand::TabStyleRight),
            PaletteEntry::new(
                if prefs.terminal_colors.force_palette || prefs.terminal_colors.contrast {
                    "Disable Text Contrast Correction"
                } else {
                    "Enable Text Contrast Correction"
                },
                "",
                AppCommand::ToggleTextContrast,
            ),
            PaletteEntry::new(
                if prefs.show_pane_headers {
                    "Hide Pane Headers"
                } else {
                    "Show Pane Headers"
                },
                "",
                AppCommand::TogglePaneHeaders,
            ),
            choice(Setting::Count),
            choice(Setting::IconColor),
            choice(Setting::Shell),
            PaletteEntry::new(
                if prefs.preserve_sidebar_width {
                    "Disable Preserve Width When Resizing Sidebar"
                } else {
                    "Enable Preserve Width When Resizing Sidebar"
                },
                "",
                AppCommand::TogglePreserveWidth,
            ),
            choice(Setting::SidebarSize),
            choice(Setting::Swipe),
            PaletteEntry::new(
                if prefs.trackpad_gestures {
                    "Disable Trackpad Gestures"
                } else {
                    "Enable Trackpad Gestures"
                },
                "",
                AppCommand::ToggleTrackpadGestures,
            ),
            choice(Setting::Animation),
            choice(Setting::AppIcon),
            choice(Setting::AppIconVisibility),
            choice(Setting::Language),
            PaletteEntry::new(
                if prefs.show_window_on_launch {
                    "Disable Show Window on Launch"
                } else {
                    "Enable Show Window on Launch"
                },
                "",
                AppCommand::ToggleShowWindowOnLaunch,
            ),
            PaletteEntry::new(
                if prefs.keep_running_after_last_window_closed {
                    "Disable Keep Running After Last Window Closes"
                } else {
                    "Enable Keep Running After Last Window Closes"
                },
                "",
                AppCommand::ToggleKeepRunning,
            ),
            PaletteEntry::new(
                if prefs.match_program_backgrounds {
                    "Disable Match Program Backgrounds"
                } else {
                    "Enable Match Program Backgrounds"
                },
                "",
                AppCommand::ToggleMatchBackgrounds,
            ),
            choice(Setting::Inactive),
            switch(Switch::InactiveWindows),
            PaletteEntry::new("Change Light Theme", "", AppCommand::ChangeThemeFor(false)),
            PaletteEntry::new("Change Dark Theme", "", AppCommand::ChangeThemeFor(true)),
            switch(Switch::LightExtended),
            switch(Switch::DarkExtended),
            choice(Setting::Face),
            choice(Setting::Spacing),
            choice(Setting::Height),
            choice(Setting::Horizontal),
            choice(Setting::Vertical),
            switch(Switch::ForcePalette),
            PaletteEntry::new(
                if prefs.show_key_sequence_hints {
                    "Hide Key Sequence Hints"
                } else {
                    "Show Key Sequence Hints"
                },
                "",
                AppCommand::ToggleKeyHints,
            ),
            PaletteEntry::new(
                if prefs.smooth_scrolling {
                    "Disable Smooth Scrolling"
                } else {
                    "Enable Smooth Scrolling"
                },
                "",
                AppCommand::ToggleSmoothScrolling,
            ),
            PaletteEntry::new(
                if prefs.smooth_terminal_resizing {
                    "Disable Smooth Terminal Resizing"
                } else {
                    "Enable Smooth Terminal Resizing"
                },
                "",
                AppCommand::ToggleSmoothResizing,
            ),
            PaletteEntry::new(
                if prefs.terminal_colors.copy_animation {
                    "Disable Animation on Copy"
                } else {
                    "Enable Animation on Copy"
                },
                "",
                AppCommand::ToggleCopyAnimation,
            ),
            choice(Setting::Links),
            PaletteEntry::new(
                if prefs.show_recent_paths {
                    "Hide Recently Used Paths"
                } else {
                    "Show Recently Used Paths"
                },
                "",
                AppCommand::ToggleRecentPaths,
            ),
            PaletteEntry::new(
                if prefs.prefer_generated_titles {
                    "Disable Prefer Generated Titles"
                } else {
                    "Enable Prefer Generated Titles"
                },
                "",
                AppCommand::ToggleGeneratedTitles,
            ),
            PaletteEntry::new(
                if prefs.restore_sessions_on_launch {
                    "Disable Restore Sessions on Launch"
                } else {
                    "Enable Restore Sessions on Launch"
                },
                "",
                AppCommand::ToggleRestoreSessions,
            ),
            choice(Setting::Position),
            switch(Switch::TabActivity),
            switch(Switch::SystemNotifications),
            switch(Switch::Badge),
            switch(Switch::Sound),
            switch(Switch::Idle),
            switch(Switch::Processes),
            PaletteEntry::new(
                "Change Working Status",
                "",
                AppCommand::ChangeStatus(Status::Working),
            ),
            PaletteEntry::new(
                "Change Blocked Status",
                "",
                AppCommand::ChangeStatus(Status::Blocked),
            ),
            PaletteEntry::new(
                "Change Error Status",
                "",
                AppCommand::ChangeStatus(Status::Error),
            ),
            PaletteEntry::new(
                "Change Done Status",
                "",
                AppCommand::ChangeStatus(Status::Done),
            ),
            switch(Switch::TerminalNotifications),
            PaletteEntry::new(
                if prefs.sidebar_visible {
                    "Hide Sidebar"
                } else {
                    "Show Sidebar"
                },
                "Ctrl+/",
                AppCommand::ToggleSidebar,
            ),
            PaletteEntry::new("Show Activity", "", AppCommand::ToggleActivity),
            PaletteEntry::new("Show Activity by Session", "", AppCommand::ShowActivityBySession),
            PaletteEntry::new("Show Activity by Priority", "", AppCommand::ShowActivityByPriority),
            PaletteEntry::new("Focus Tab Filter", "", AppCommand::FocusTabFilter),
            PaletteEntry::new("Auto Color Scheme", "", AppCommand::SetColorScheme(None)),
            PaletteEntry::new("Light Color Scheme", "", AppCommand::SetColorScheme(Some(false))),
            PaletteEntry::new("Dark Color Scheme", "", AppCommand::SetColorScheme(Some(true))),
            PaletteEntry::new("Settings…", "Ctrl+,", AppCommand::OpenSettings),
            PaletteEntry::new("Check for Updates", "", AppCommand::CheckForUpdates),
            PaletteEntry::new("Update Fugue Server…", "", AppCommand::UpdateServer),
            choice(Setting::Updates),
            PaletteEntry::new("Open Onboarding Session…", "", AppCommand::OpenOnboarding),
            PaletteEntry::new("Grant System Permissions…", "", AppCommand::GrantPermissions),
            PaletteEntry::new("Copy Version Info", "", AppCommand::CopyVersionInfo),
            PaletteEntry::new("Copy Debug Info", "", AppCommand::CopyDebugInfo),
            PaletteEntry::new("Install Fugue for Agents", "", AppCommand::InstallAgents),
            PaletteEntry::new("Copy Web Shell URL", "", AppCommand::WebShell(crate::chrome::WebCommand::Copy)),
            PaletteEntry::new("Copy Web Shell Link to Current Tab", "", AppCommand::WebShell(crate::chrome::WebCommand::CopyTab)),
            PaletteEntry::new("Open Web Shell in Browser", "", AppCommand::WebShell(crate::chrome::WebCommand::Browser)),
            PaletteEntry::new("Web Shell Settings & QR Code…", "", AppCommand::WebShell(crate::chrome::WebCommand::Settings)),
            PaletteEntry::new("Rotate Web Shell URL", "", AppCommand::WebShell(crate::chrome::WebCommand::Rotate)),
            PaletteEntry::new("Enable Web Shell", "", AppCommand::WebShell(crate::chrome::WebCommand::SetEnabled(true))),
            PaletteEntry::new("Disable Web Shell", "", AppCommand::WebShell(crate::chrome::WebCommand::SetEnabled(false))),
            PaletteEntry::new("Copy Config File Path", "", AppCommand::CopyConfigurationPath),
            PaletteEntry::new("Reload Config", "", AppCommand::ReloadConfiguration),
            PaletteEntry::new("Change Shortcut…", "", AppCommand::ChangeShortcut),
        ];
        // Earlier Windows builds offered these menu items in the root list.
        // Preserve explicit pins without adding them to a fresh catalog.
        let menu_items = [
            PaletteEntry::new("Increase Font Size", "Ctrl++", AppCommand::FontLarger),
            PaletteEntry::new("Decrease Font Size", "Ctrl+-", AppCommand::FontSmaller),
            PaletteEntry::new("Reset Font Size", "Ctrl+0", AppCommand::FontReset),
            PaletteEntry::new(
                "Fugue Diagnostics…",
                "Ctrl+Shift+,",
                AppCommand::OpenDiagnostics,
            ),
            PaletteEntry::new("About Fugue", "", AppCommand::AboutFugue),
        ];
        all.extend(menu_items.into_iter().filter(|entry| {
            let pin = crate::palette_search::pin_key(entry.command);
            prefs.pinned_palette_commands.iter().any(|key| key == pin)
        }));
        all
    }

    fn filtered_palette_items(
        query: &str,
        prefs: &FuguePreferences,
        actions: &PaneActions,
    ) -> Vec<PaletteEntry> {
        let language = prefs.language;
        let mut all = Self::palette_catalog(prefs, actions);
        if !prefs.tab_style.is_sidebar() {
            // Width preservation and swipe preferences can be set before
            // switching layouts. Only the live sidebar commands need a strip.
            all.retain(|e| {
                !matches!(
                    e.command,
                    AppCommand::Preference(crate::palette_options::Setting::SidebarSize)
                        | AppCommand::ToggleSidebar
                        | AppCommand::FocusTabFilter
                        | AppCommand::ShowActivityBySession
                        | AppCommand::ShowActivityByPriority
                )
            })
        }
        all.retain(|e| actions.listed_in_palette(e.command));
        let q = crate::language::search_key(query.trim());
        if q.is_empty() {
            return all;
        }
        let mut matches = all.into_iter().filter_map(|entry| {
            let title = language.text(entry.title);
            let aliases = crate::palette_search::aliases(entry.command, entry.title, language);
            let rank = crate::palette_search::score_folded(title, &aliases, &q)?;
            Some(((rank, crate::palette_search::title_len(title)), PaletteEntry { rank, ..entry }))
        }).collect::<Vec<_>>();
        matches.sort_by_key(|(score, _)| *score);
        matches.into_iter().map(|(_, entry)| entry).collect()
    }

    // MARK: - Sidebar Rendering (macOS-aligned)

    fn end_resize(&mut self, cx: &mut Context<Self>) {
        if let Some((pane, at)) = self.held_floating_motion() {
            self.pane_motion.resume(pane, at);
            if let Some(lift) = self.float_motion.as_mut().filter(|lift| lift.pane == pane) {
                lift.start += self.pane_motion.now().saturating_duration_since(at);
            }
        }
        match self.resizing.take() {
            Some(ResizeDrag::Sidebar(_)) => self.prefs.save_sidebar_width(),
            Some(ResizeDrag::Split(drag)) => drag.save(&self.sessions),
            Some(ResizeDrag::Layer(drag)) => drag.owner.save(&self.sessions),
            None => return,
        }
        cx.notify();
    }

    fn update_resize(&mut self, ev: &MouseMoveEvent, window: &Window, cx: &mut Context<Self>) {
        let Some(drag) = self.resizing else { return };
        if !ev.dragging() {
            self.end_resize(cx);
            return;
        }
        match drag {
            ResizeDrag::Layer(_) => self.track_layer(ev.position, window, cx),
            ResizeDrag::Sidebar(_) => self.track_sidebar(ev.position, window, cx),
            ResizeDrag::Split(_) => self.track_divider(ev.position, window, cx),
        }
    }

    fn render_sidebar(&mut self, window: &Window, list_alpha: f32, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = self.theme();
        let layout = self.activity_layout(window);
        self.tab_drag.sidebar_order = layout.tab_order(self);
        let displayed_filter = layout.mode.active() || !self.filter_query.trim().is_empty();
        // Use one frame time for the measured slots, glyphs and card offsets.
        let now = std::time::Instant::now();
        self.session_headers.begin(&self.sessions, displayed_filter, self.activity_sidebar.fold_states(), self.prefs.motion, now, window);
        let mut group_views = Vec::new();
        let mut card = None;
        let mut gliding = None;
        let mut slot_y = 0.;
        // Filtering, activity morphs, disclosure and drag have their own
        // presentation geometry. Only animate ordinary tab membership here.
        let animate_rows = !displayed_filter && !layout.swapping && layout.glide.is_none()
            && !self.tab_drag.pressed() && !crate::config::reduce_motion();
        self.sidebar_strips.retain(|id, _| self.sessions.iter().any(|s| s.id == *id));
        let has_sessions = layout.sections.iter().any(|b| !b.groups.is_empty());
        self.host_sections.retain(&self.remote_hosts);
        for block in layout.sections {
            let mut members = Vec::new();
            let machine = block.host.as_ref();
            let host_frame = if let Some(host) = machine {
                let gap = if group_views.is_empty() { 0. } else { 10. };
                let frame = self.host_sections.frame(host.id, self.prefs.motion, now, window);
                group_views.push(self.host_header(host, !block.groups.is_empty(), frame.height, window, cx)
                    .mt(px(gap)).opacity(layout.alpha)
                    .when(layout.swapping,|d|d.child(div().absolute().inset_0().block_mouse_except_scroll())));
                slot_y += gap + 24.;
                if frame.height == 0. { continue; }
                Some(frame)
            } else { None };
            let block_top = slot_y;
            let count = block.groups.len();
            for (index, section) in block.groups.into_iter().enumerate() {
                let step = section.step();
                let sess = &self.sessions[section.session];
                let sess_id = section.kind.map(sidebar_activity::id).unwrap_or(sess.id);
                let collapsed = section.kind.map_or(sess.collapsed && !displayed_filter,
                    |group|self.activity_sidebar.collapsed[group as usize]);
                let fold = self.session_headers.frame(sess_id, now);
                let tinted = !self.prefs.glass && self.prefs.tint_with_theme && self.window_active;
                let lift = self.session_headers.lift(sess_id);
                let tilt = self.session_headers.tilt(sess_id, self.prefs.sidebar_width,
                    26. + section.rows.len() as f32 * step * fold.height);
                let header = match section.kind {
                    Some(group) => self.activity_header(group,fold.height,cx),
                    None => self.session_header(sess,collapsed,fold.height,tilt,cx).into_any_element(),
                };
                let mut selected_center = None;
                let mut rows = Vec::new();
                let row_motion = if animate_rows && !collapsed && fold.height == 1.
                    && lift.is_none() && !tilt.active() && section.kind.is_none() {
                    self.prefs.motion
                } else { Motion::Off };
                let ids = section.rows.iter().map(|r| self.sessions[r.owner].tabs[r.tab].id).collect();
                let strip = self.sidebar_strips.entry(sess_id).or_default();
                let slots = strip.frame(sess_id, ids, step + 1., row_motion, now);
                let extent = strip.extent;
                let mut labels = std::mem::take(&mut strip.labels);
                let closing = self.closing_tabs(&self.sidebar_strips[&sess_id], true, step - 2., 0.);
                if slots.is_some() { window.request_animation_frame(); }
                if fold.height > 0. {
                    for (index,entry) in section.rows.into_iter().enumerate() {
                        let sess = &self.sessions[entry.owner];
                        let sess_id = sess.id;
                        let tab = &sess.tabs[entry.tab];
                        let tab_id = tab.id;
                        let is_selected = tab_id == sess.selected_tab && sess_id == self.active_session;
                        let travel = layout.glide.filter(|g|g.id == tab_id);
                        let detail = travel.map(|g|g.detail).unwrap_or(entry.detail);
                        let row_height = travel.map_or(step - 2.,|g|g.height);
                        let pose = slots.as_ref().map(|s| s[index]);
                        let visible = pose.map_or(row_height, |p| (p.width - 3.).clamp(0., row_height));
                        let frame = self.tab_frame(tab_id, self.tab_status(sess,tab), is_selected, detail.is_some());
                        let working = detail.map_or(frame.working,|d|d.group==fugue_protocol::Group::Working);
                        let (slot, badges, icons) = self.tab_badges(tab, true, is_selected, sess, window, tilt);
                        let center = 26. + step/2. + fold.offset + index as f32 * step;
                        if is_selected && tilt.active() {
                            selected_center = Some(center);
                        }
                        let (title, path) = self.tab_caption(sess, tab, detail.is_some(), tab.label.is_none());
                        let caption = if let Some(detail) = detail {
                            self.activity_caption(detail,sess,title.clone(),path.clone(),is_selected,working)
                        } else {
                            // Sidebar captions start 11 points inside the row. Keep
                            // the program artwork and the trailing edge stationary.
                            frame.label(title.clone(),path.clone(),self.sidebar_size(),tilt,21.+slot.width+slot.spacing,
                                if is_selected {theme.foreground} else {theme.fg_alpha(0.7)}, f32::INFINITY)
                                .ml(px(1.))
                        };
                        let interactive = !collapsed && !layout.swapping;
                        // A filtered row is a plain button on macOS. Give each
                        // branch its own GPUI press so a changing query cannot
                        // turn a click into a drag when the same tab survives.
                        let row = div()
                            .id(SharedString::from(format!("tab-row-{tab_id}-{displayed_filter}")))
                            .left(px(tilt.row_dx(center, window.scale_factor())))
                            .relative()
                            .when(interactive, |d| d
                                .child(self.close_anchors.measure_row(tab_id, visible))
                                .on_mouse_down(MouseButton::Middle, cx.listener(Self::tab_middle_down))
                                .capture_any_mouse_down(cx.listener(move |v, e, w, cx| {
                                    v.tab_context_down(sess_id, tab_id, e, w, cx);
                                })))
                            .h(px(row_height)).flex_shrink_0()
                            .when(!is_selected || tilt.active(), |d| d.overflow_hidden())
                            .when(interactive && displayed_filter, |d| d
                                .on_mouse_down(MouseButton::Left, cx.listener(|v, _, _, _| {
                                    v.tab_preview.clear();
                                }))
                                .on_click(cx.listener(move |v, event: &gpui::ClickEvent, w, cx| {
                                    if let gpui::ClickEvent::Mouse(click) = event {
                                        if click.up.button != MouseButton::Left
                                            || v.near_tab_close(tab_id, click.down.position)
                                            || v.near_tab_close(tab_id, click.up.position) {
                                            return;
                                        }
                                    }
                                    if v.filtering_sessions() {
                                        v.select_pressed_tab(sess_id, tab_id, w);
                                        cx.notify();
                                    }
                                })))
                            .when(interactive && !displayed_filter,|d|d.on_drag(
                                TabDrag::new(
                                    self,
                                    cx,
                                    sess_id,
                                    tab_id,
                                    self.prefs.sidebar_width - 20.,
                                ),
                                TabDrag::start,
                            ))
                            .when_some(pose, |d, p| d.opacity(p.opacity))
                            .when(self.tab_drag.hidden(tab_id),|d|d.opacity(0.))
                            .top(px(self.tab_drag.offset(tab_id,self.prefs.motion)
                                + pose.map_or(0., |p| p.x - index as f32 * step)))
                            .mx(px(10.0))
                            .px(px(10.0))
                            .rounded(px(row_height / 2.))
                            .flex()
                            .flex_row()
                            .items_center()
                            .gap(px(slot.spacing))
                            .when(is_selected && !tilt.active(), |d| d.child(
                                crate::chrome::tab_selection::selected(theme, true, tinted)))
                            .when(interactive, |d| d.cursor_pointer())
                            .when(interactive && !is_selected && lift.is_none() && !tilt.active()
                                && self.tab_close_visible(tab_id), |d| d.bg(theme.fg_alpha(0.04)))
                            .when(interactive && !displayed_filter, |d| d.on_mouse_down(
                                MouseButton::Left,
                                cx.listener(move |this, ev: &MouseDownEvent, w, cx| {
                                    this.tab_preview.clear();
                                    if !this.press_tab(sess_id, tab_id, ev, false) {
                                        return;
                                    }
                                    this.tab_drag.interrupt_landing();
                                    this.tab_press.set(ev.position);
                                    #[cfg(windows)]
                                    this.watch_tab_press(w, cx);
                                    this.select_pressed_tab(sess_id, tab_id, w);
                                    cx.notify();
                                }),
                            ))
                            .child(frame.icon(badges, false, slot.width > 0., theme.dark,
                                tilt.dy(20. + slot.width / 2.)))
                            .child(caption)
                            // The working indicator and the close slot reserve
                            // separate space, even when they draw at the same spot.
                            .when(detail.is_none(), |d| d
                                .when(frame.muted, |d| d.child(div().flex_shrink_0().relative()
                                    // Trailing row inset, reserved close slot, spacing and half the icon.
                                    .top(px(tilt.dy(self.prefs.sidebar_width - 20. - 9.5 - slot.spacing - 5.5)))
                                    .child(tab_attention::mute_icon(theme.tertiary, tilt.degrees().round() as i32))))
                                .when(working, |d| d.child(div().w(px(14.)).flex_shrink_0()))
                                .child(div().w(px(9.5)).flex_shrink_0()))
                            .when(interactive, |d| d.child(self.tab_hover_region(sess_id, tab_id, cx)))
                            .child(self.tab_trailing(tab_id, working, false, interactive, cx)
                                // SwiftUI anchors Close to the centre of the working dots on the title line.
                                .when(detail.is_some() && working, |d| d.right(px(8.5)))
                                .top(px(row_height / 2. - 11.
                                    - if detail.is_some() && working { 7.5 } else { 0. }
                                    + tilt.dy(self.prefs.sidebar_width - 27.))))
                            .when_some(self.tab_hint(sess_id,tab_id),|d,n|d.child(self.tab_badge(n,step)));
                        if row_motion != Motion::Off && detail.is_none() {
                            labels.insert(tab_id, tab_motion::Label {
                                title, path, selected: is_selected, attention: frame, icons, badge: slot,
                                close: if interactive { self.tab_close_snapshot(tab_id) } else { None },
                                hint: self.tab_hint(sess_id, tab_id),
                                divider: false,
                            });
                        }
                        if let Some(glide) = travel {
                            gliding = Some(row.absolute().left_0().right_0().top(px(glide.y)));
                            rows.push(div().h(px(step-2.)).flex_shrink_0().into_any_element());
                        } else if let Some(pose) = pose.filter(|_| visible < row_height) {
                            rows.push(div().relative().top(px(pose.x - index as f32 * step))
                                .h(px(visible)).mb(px(row_height - visible)).flex_shrink_0()
                                .overflow_hidden().when(visible > 0., |d| d.child(row.top_0()))
                                .into_any_element());
                        } else {
                            rows.push(row.into_any_element());
                        }
                    }
                }

                if let Some(strip) = self.sidebar_strips.get_mut(&sess_id) {
                    strip.labels = labels;
                }
                let height = extent * fold.height;
                let group = div().relative().opacity(layout.alpha).w_full().flex_shrink_0().flex().flex_col()
                    .child(self.session_headers.groups.measure(sess_id))
                    .when_some(self.tab_drag.destination(sess_id), |d,i| {
                        d.child(div().absolute().inset_0().mx(px(4.)).rounded(px(8.))
                            .bg(theme.accent_solid.opacity(0.12)).border_1().border_color(theme.accent_solid.opacity(0.45)))
                            .when(!collapsed && fold.height>0.95,|d|d.child(div().absolute().top(px(
                                if i>=sess.tabs.len() {26. + height - 2.} else {26. + i as f32*32.}
                            )).left(px(20.)).right(px(20.)).h(px(2.)).rounded_full().bg(theme.accent_solid)))
                    })
                    .when(lift.is_some() || tilt.active(), |d| d.child(tilt.plate(theme, selected_center, lift.is_some())))
                    .child(header)
                    // The changing height moves the next group. Let the rows
                    // finish fading at full size inside the sidebar viewport.
                    .child(div().relative().h(px(height)).flex_shrink_0()
                        .child(div().absolute().left_0().right_0().top(px(1. + fold.offset))
                            .opacity(fold.alpha).flex().flex_col().gap(px(2.)).children(closing).children(rows))
                        .when(lift.is_some(), |d| d.child(div().absolute().inset_0().block_mouse_except_scroll())));
                let group = group.when(layout.swapping,|d|d.child(div().absolute().inset_0().block_mouse_except_scroll()));
                let gap = if machine.is_some() && index + 1 == count { 0. } else { 6. };
                if let Some(offset) = lift {
                    card = Some(group.absolute().top(px(slot_y + offset)).left_0());
                    members.push(div().h(px(26. + height)).flex_shrink_0().mb(px(gap)));
                } else {
                    members.push(group.top(px(self.session_headers.displacement(sess_id, now))).mb(px(gap)));
                }
                slot_y += 26. + height + gap;
            }
            if let Some(frame) = host_frame {
                let height = (slot_y - block_top) * frame.height;
                slot_y = block_top + height;
                group_views.push(div().relative().flex_shrink_0().h(px(height))
                    .when(frame.height < 1., |d| d.overflow_hidden())
                    .child(div().absolute().left_0().right_0().top(px(frame.offset))
                        .opacity(frame.alpha).flex().flex_col().children(members))
                    .when(frame.height < 1., |d|d.child(div().absolute().inset_0().block_mouse_except_scroll())));
            } else {
                group_views.extend(members);
            }
        }

        let hosts = self.sidebar_hosts(layout.mode, has_sessions, layout.alpha, window, cx);
        let top_bar = self.sidebar_toolbar(cx);

        let footer = self.sidebar_footer(cx);

        div()
            .w(px(self.prefs.sidebar_width))
            .h_full()
            .flex_shrink_0()
            .bg(theme.window_surface)
            .flex()
            .flex_col()
            .on_any_mouse_down(cx.listener(Self::sidebar_menu))
            .child(top_bar)
            .child(
                div()
                    .flex_1()
                    .overflow_hidden()
                    .id("sidebar-groups")
                    // WorkspaceView fades the list inside the fading column.
                    // Toolbar and footer only inherit the outer opacity.
                    .opacity(list_alpha)
                    // TabSidebarGeometry.sectionTop is 49 in comfortable mode
                    // and 38 in compact mode. The toolbar stays centred at 25/19.
                    .when(self.prefs.pane_style == PaneStyle::Comfortable, |d| d.mt(px(-1.)))
                    .relative()
                    .track_scroll(&self.session_headers.scroll)
                    .on_scroll_wheel(cx.listener(|this, event, _, cx| {
                        this.scroll_tab_strip(true, event, cx)
                    }))
                    .flex()
                    .flex_col()
                    .when(displayed_filter && group_views.is_empty(), |d| {
                        let mut body=div().w_full().opacity(layout.alpha);
                        if let Some(session)=self.active_session(){
                            body=body.child(self.session_header(session,false,1.,
                                self.session_headers.tilt(session.id,self.prefs.sidebar_width,26.),cx));
                        }
                        d.child(body.child(div()
                            .px(px(if self.prefs.pane_style==PaneStyle::Compact{18.}else{22.})).py(px(8.))
                            .text_size(px(12.)).text_color(theme.tertiary)
                            .child(self.tr(if self.filter_query.trim().is_empty(){
                                "No processes are reporting activity"
                            }else{"No matching tabs"}))))
                    })
                    .children(group_views)
                    .when(self.tab_drag.new_group(), |d|d.child(div().mx(px(4.)).h(px(28.)).flex_shrink_0()
                        .flex().items_center().justify_center().rounded(px(8.)).bg(theme.accent_solid.opacity(0.12))
                        .relative().child(tab_drag::new_session_outline(theme.accent_solid))
                        .text_size(px(11.)).font_weight(FontWeight::MEDIUM).text_color(theme.accent_solid)
                        .child(self.tr("New Session"))))
                    .children(card)
                    .children(gliding)
                    .children(hosts)
                    .children(layout.targets.into_iter().map(|row| self.activity_target(row, cx))),
            )
            .child(footer)
    }

    // MARK: - Horizontal Tab Bar (TabStyle::Above or hidden-sidebar top bar)

    fn unseen_activity(&self) -> bool {
        !self.activity_shown() && self.sessions.iter().any(|s| {
            s.panes.values().any(|p| activity_badge::has_unseen(p, &self.prefs.notifications))
        })
    }

    fn mark_visible_activity(&self) {
        let Some(session) = self.active_session() else {
            return;
        };
        let Some(tab) = session.active_tab() else {
            return;
        };
        for id in tab.visible_ids() {
            if tab.zoomed_pane.is_some_and(|z| z != id) {
                continue;
            }
            let Some(pane) = session.panes.get(&id) else {
                continue;
            };
            pane.mark_visible(session.client.as_ref());
        }
    }

    fn render_top_strip(&mut self, window: &Window, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = self.theme();
        let compact = self.prefs.pane_style == PaneStyle::Compact;
        let session = self.active_session();
        let name = session.map(|s| s.name.clone()).unwrap_or_default();
        let count = session.map_or(0, |s| s.tabs.len());
        let tab_height = if compact { 30. } else { 32. };
        let title = caption::session(window, &name);
        let side_inset = if compact { 9. } else { 12. };
        let spacing = if compact { 9. } else { 10. };
        let outset = crate::chrome::tab_selection::track_outset(compact, theme.dark);
        let width = crate::chrome::tab_width(
            self.tab_drag.available.unwrap_or_else(|| f32::from(window.viewport_size().width)
                - 310. + 34. * self.prefs.hidden_tab_buttons.len() as f32),
            count,
            self.prefs.fill_tabs,
        );
        let ids = session.map(|s| s.tabs.iter().map(|tab| tab.id).collect()).unwrap_or_default();
        let motion = if self.tab_drag.pressed() || crate::config::reduce_motion() {
            Motion::Off
        } else { self.prefs.motion };
        let slots = self.tab_strip.frame(self.active_session, ids, width, motion, std::time::Instant::now());
        let mut labels = std::mem::take(&mut self.tab_strip.labels);
        let closing = self.closing_tabs(&self.tab_strip, false, tab_height, outset);
        if slots.is_some() { window.request_animation_frame(); }
        let session = self.active_session();
        let mut tabs = Vec::new();
        let tinted = !self.prefs.glass && self.prefs.tint_with_theme && self.window_active;
        let hovered = self.hovered_tab.filter(|_| !self.tab_drag.owns_preview());
        if let Some(sess) = session {
            for (index,tab) in sess.tabs.iter().enumerate() {
                let id = tab.id;
                let session_id = sess.id;
                let selected = sess.selected_tab == id;
                let pose = slots.as_ref().map(|slots| slots[index]);
                let shift = pose.map_or(0., |p| p.x - index as f32 * (width - 1.));
                let drawn = pose.map_or(width, |p| p.width);
                let hint = self.tab_hint(session_id,id);
                let divider = !selected && hovered != Some(id) && sess.tabs.get(index+1)
                    .is_some_and(|next| next.id!=sess.selected_tab && hovered!=Some(next.id));
                let (slot, badges, icons) = self.tab_badges(tab, false, selected, sess, window, Default::default());
                let frame = self.tab_frame(id, self.tab_status(sess, tab), selected, false);
                let (title, path) = self.tab_caption(sess, tab, false, !selected || tab.pane_ids().len() == 1);
                // NativeTabStrip gives the selected tab the shared point.
                // Keep paint, menu anchors and drag geometry at full width.
                let trim = tab_input::leading_trim(
                    index,
                    index > 0 && sess.tabs[index - 1].id == sess.selected_tab,
                    slots.as_deref(),
                );
                let close = self.tab_close_visible(id);
                let inset = if compact { 10. } else { 12. };
                let limit = tab_attention::foreground_limit(drawn.max(66.), inset, close);
                let icon = frame.icon(badges, !compact, slot.width > 0., theme.dark, 0.);
                let icon = tab_attention::clipped_icon(icon, slot.width, limit, inset);
                let hit_area = div()
                        .id(SharedString::from(format!("htab-{id}")))
                        .absolute().top_0().bottom_0().right_0().left(px(trim))
                        // GPUI's native caption query checks the entire hit list,
                        // including entries behind BlockMouseExceptScroll. A
                        // shared edge or moving tab must hide the caption below.
                        .occlude()
                        .on_scroll_wheel(cx.listener(|this, event, _, cx| {
                            this.scroll_tab_strip(false, event, cx)
                        }))
                        .on_mouse_down(MouseButton::Middle, cx.listener(Self::tab_middle_down))
                        .capture_any_mouse_down(cx.listener(move |v, e, w, cx| {
                            v.tab_context_down(session_id, id, e, w, cx);
                        }))
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(move |this, ev: &MouseDownEvent, w, cx| {
                                this.tab_preview.clear();
                                if !this.press_tab(session_id, id, ev, false) {
                                    return;
                                }
                                this.tab_drag.interrupt_landing();
                                this.tab_press.set(ev.position);
                                #[cfg(windows)]
                                this.watch_tab_press(w, cx);
                                this.select_pressed_tab(session_id, id, w);
                                cx.notify();
                            }),
                        )
                        .on_drag(
                            TabDrag::new(self, cx, session_id, id, width),
                            TabDrag::start,
                        )
                        .child(self.tab_hover_region(session_id, id, cx))
                        .child(self.tab_trailing(id, frame.working, compact, true, cx).top(px(if compact {4.} else {5.})));
                let tab = div()
                        .relative()
                        .when(drawn >= 66., |d| d.child(self.close_anchors.measure(id)))
                        .when_some(self.tab_drag.destination(session_id), |d,slot| {
                            let before=slot==index;
                            d.when(before || (index+1==count && slot>=count), |d|d.child(
                                div().absolute().top(px(3.)).bottom(px(3.)).w(px(2.)).rounded_full().bg(theme.accent_solid)
                                    .when(before,|d|d.left(px(-1.))).when(!before,|d|d.right(px(-1.)))
                            ))
                        })
                        .when_some(pose, |d, p| d.opacity(p.opacity))
                        .when(self.tab_drag.hidden(id),|d|d.opacity(0.))
                        .left(px(self.tab_drag.offset(id,self.prefs.motion)))
                        .w(px(drawn.max(66.)))
                        .h(px(tab_height))
                        .flex_shrink_0()
                        .rounded_full()
                        .flex()
                        .items_center()
                        .px(px(inset))
                        .gap(px(0.))
                        .when(selected, |d|d.child(
                            crate::chrome::tab_selection::selected(theme, false, tinted)))
                        .when(divider, |d|d.child(div().absolute().right_0()
                            .top(px(if compact {6.} else {7.})).w(px(1.)).h(px(18.)).bg(theme.horizontal_tab_divider)))
                        .child(icon)
                        .child(div().ml(px(slot.spacing)).flex().flex_1().min_w_0()
                            .when(hint.is_some(),|d| d.mr(px(34.)).overflow_hidden())
                            .child(frame.label(
                                title.clone(), path.clone(), 12., Default::default(), 0., if selected {theme.foreground} else {theme.fg_alpha(0.7)},
                                (limit - slot.width - slot.spacing).max(0.),
                            )))
                        .when(frame.muted, |d| d.child(div().ml(px(slot.spacing))
                            .when(close, |d| d.opacity(0.)).child(tab_attention::mute_icon(theme.tertiary, 0))))
                        .when(frame.working, |d| d.child(div().ml(px(slot.spacing)).w(px(14.)).flex_shrink_0()))
                        .child(hit_area)
                        .when_some(hint,|d,n|d.child(self.tab_badge(n,if compact{30.}else{32.})));
                if motion != Motion::Off {
                    labels.insert(id, tab_motion::Label {
                        title, path, selected, attention: frame, icons, badge: slot,
                        close: self.tab_close_snapshot(id), hint, divider,
                    });
                }
                // Clip both painting and mouse targeting while the slot is
                // smaller than the minimum usable label. No clipping at rest,
                // so the selected tab's shadow can extend outside its capsule.
                let margin = width - drawn - if index + 1 < count { 1. } else { 0. };
                tabs.push(if drawn < 66. {
                    div().relative().left(px(shift)).w(px(drawn)).h(px(tab_height))
                        .flex_shrink_0().mr(px(margin)).overflow_hidden()
                        .when(drawn > 1., |d| d.child(self.close_anchors.measure(id)).child(tab)).into_any_element()
                } else {
                    tab.left(px(shift + self.tab_drag.offset(id,self.prefs.motion)))
                        .mr(px(margin)).into_any_element()
                });
            }
        }
        self.tab_strip.labels = labels;
        let title_owner = self.active_session;
        div()
            .w_full()
            .h(px(if compact { 40. } else { 46. }))
            .flex_shrink_0()
            .flex()
            .items_center()
            // WorkspaceView.topBar has a 63 pt leading spacer with the
            // same side inset and inter-item spacing as the toolbar.
            .gap(px(spacing))
            .pl(px(63. + side_inset + spacing))
            .pr(px(side_inset - 5.))
            .relative()
            // Keep the empty edges draggable even when tabs fill the strip.
            .child(div().absolute().inset_0().map(crate::chrome::draggable))
            .on_any_mouse_down(cx.listener(Self::sidebar_menu))
            .child(
                div()
                    .id("htab-session-btn")
                    .when(matches!(self.overlay, ActiveOverlay::None) && !self.panel_open(), |d| {
                        d.child(self.tips.anchor((self.active_session, AppCommand::OpenSessionSwitcher),
                            self.tr("Change Session"), self.prefs.shortcuts.display(AppCommand::OpenSessionSwitcher, "Ctrl+K")))
                    })
                    .relative()
                    .child(self.close_anchors.measure(self.active_session))
                    .h(px(34.))
                    .flex_shrink_0()
                    .rounded_full()
                    .mr(px(-session_switcher::TITLE_OVERLAP))
                    .px(px(13.))
                    .occlude()
                    .flex()
                    .items_center()
                    .gap(px(5.))
                    .capture_any_mouse_down(cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                        if header_context_click(e) {
                            v.chrome_press = None;
                            if title_owner == v.active_session {
                                v.session_title_menu(e, w, cx);
                            } else {
                                cx.stop_propagation();
                            }
                        }
                    }))
                    .when(
                        self.window_active && matches!(self.overlay, ActiveOverlay::None) && !self.panel_open(),
                        |d| d.hover(move |s| s.bg(theme.fg_alpha(0.05))),
                    )
                    .text_color(theme.secondary)
                    .text_size(px(12.))
                    .font_weight(FontWeight::MEDIUM)
                    .primary_action(ChromeControl::Command(self.active_session, AppCommand::OpenSessionSwitcher), cx, |this, window, cx| {
                        this.execute_command(AppCommand::OpenSessionSwitcher, window, cx)
                    })
                    .child(div().flex().flex_shrink_0().w(px(if compact { 14. } else { 16. })).justify_center()
                        .child(crate::chrome::toolbar::glyph("▤", theme.secondary, true)))
                    .child(div().max_w(px(110.)).overflow_hidden().whitespace_nowrap()
                        // Middle truncation can leave a few points unused.
                        // Keep the button and popover steady across long names.
                        .when(title != name, |d| d.w(px(110.)))
                        .when(caption::latin(&name), |d| d.font_family(caption::LATIN_FACE))
                        .text_size(px(caption::label_size(&name, 12.)))
                        .child(title))
                    .child(self.session_title_region(cx)),
            )
            .child(
                // NativeTabStrip occupies the full space between the session
                // switcher and toolbar, with four points above and below.
                // Only the painted track occludes the draggable caption.
                div().relative().flex().flex_1().min_w_0().h(px(tab_height + 8.)).items_center()
                    // NativeTabStrip.scrollWheel includes the four-point
                    // vertical insets. Keep their left-button caption hit.
                    .on_scroll_wheel(cx.listener(|this, event, _, cx| {
                        this.scroll_tab_strip(false, event, cx)
                    }))
                    .child(self.pane_drag.cards.measure(self.active_session))
                    .child(
                        div()
                            .id("tab-track")
                            // The track occludes the parent even in the gap before
                            // the first tab. Route that blank area to the same menu.
                            .occlude()
                            .on_any_mouse_down(cx.listener(Self::sidebar_menu))
                            .relative()
                            .w(px(self.tab_strip.extent + 7.))
                            .max_w_full()
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .h(px(tab_height + 2. * outset))
                            .when(self.tab_strip.track > 0., |d| d.child(div().absolute().left(px(3. - outset))
                                .opacity(self.tab_strip.track)
                                .w(px(self.tab_strip.extent + 1. + 2. * outset)).h_full().rounded_full()
                                .bg(if self.prefs.glass {
                                    gpui::Hsla{a:0.2,..theme.horizontal_tab_track}
                                } else {theme.horizontal_tab_track})))
                            .min_w_0()
                            .track_scroll(&self.tab_drag.top)
                            .overflow_x_hidden()
                            .on_scroll_wheel(cx.listener(|this, event, _, cx| {
                                this.scroll_tab_strip(false, event, cx)
                            }))
                            .children(closing)
                            .children(tab_motion::gaps(slots.as_deref(), self.tab_strip.extent)
                                .into_iter().map(|(x, size)| div().absolute().left(px(x))
                                    .w(px(size)).h_full().map(crate::chrome::draggable)))
                            .when(outset > 0., |d| d.children([0., tab_height + outset]
                                .into_iter().map(|y| div().absolute().top(px(y)).left(px(3.))
                                    .w(px(self.tab_strip.extent + 1.)).h(px(outset))
                                    .map(crate::chrome::draggable))))
                            // Explicit insets keep the measured overflow equal to the document width.
                            .child(div().w(px(3.)).flex_shrink_0())
                            .children(tabs)
                            .child(div().w(px(3.)).flex_shrink_0())
                            .child(tab_drag::fade(&self.tab_drag.top,theme.window_surface)),
                    )

            )
            .child(self.top_toolbar(cx))
    }

    // MARK: - Recursive Split Pane Canvas

    fn render_pane_layout(
        &mut self,
        layout: &PaneLayout,
        space: pane_actions::Space,
        focused_pane: Uuid,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        reserve_lights: bool,
        corners: Option<LayerCorners>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        match layout {
            PaneLayout::Leaf(pid) => self
                .render_single_pane(
                    *pid,
                    *pid == focused_pane,
                    space.area,
                    panes,
                    reserve_lights,
                    corners,
                    None,
                    None,
                    window,
                    cx,
                )
                .into_any_element(),
            PaneLayout::Split {
                axis,
                first,
                second,
                ratio,
                id,
            } => {
                let (id, axis, ratio) = (*id, *axis, *ratio);
                let (left, right, ratio, limits) = space.divide(axis, ratio, first, second);
                let gap = space.gap;
                let a = self.render_pane_layout(
                    first,
                    left,
                    focused_pane,
                    panes,
                    reserve_lights,
                    corners.map(|c| c.split(axis, true)),
                    window,
                    cx,
                );
                let b = self.render_pane_layout(
                    second,
                    right,
                    focused_pane,
                    panes,
                    false,
                    corners.map(|c| c.split(axis, false)),
                    window,
                    cx,
                );
                let columns = axis == SplitAxis::Columns;
                let bounds = std::rc::Rc::new(std::cell::Cell::new(gpui::Bounds::default()));
                let measured = bounds.clone();
                let divider = self.divider_handle(id, axis, ratio, limits, gap, corners.is_some(), bounds, cx);
                div()
                    .relative()
                    .flex()
                    .size_full()
                    .gap(px(gap))
                    .when(columns, |d| d.flex_row())
                    .when(!columns, |d| d.flex_col())
                    .child(
                        gpui::canvas(move |rect, _, _| measured.set(rect), |_, _, _, _| {})
                            .absolute()
                            .inset_0(),
                    )
                    .child(
                        div()
                            .flex_basis(gpui::relative(ratio))
                            .overflow_hidden()
                            .child(a),
                    )
                    .child(
                        div()
                            .flex_basis(gpui::relative(1. - ratio))
                            .overflow_hidden()
                            .child(b),
                    )
                    .child(divider)
                    .into_any_element()
            }
        }
    }

    fn render_single_pane(
        &mut self,
        pane_id: Uuid,
        is_focused: bool,
        frame: Rect,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        reserve_lights: bool,
        corners: Option<LayerCorners>,
        presentation: Option<(f32, Rect)>,
        outgoing: Option<pane_motion::View>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        let floating = corners.is_some();
        let scale = presentation.map_or(1., |(s, _)| s);
        let radius = scale * if floating {
            10.
        } else {
            self.prefs.pane_style.corner_radius_px()
        };
        let [tl, tr, bl, br] = corners.unwrap_or(LayerCorners([true; 4])).0;
        let show_header = self.prefs.show_pane_headers || floating;
        let compact = !floating && self.prefs.pane_style == PaneStyle::Compact;
        let sidebar = self.prefs.tab_style.is_sidebar();
        let offset = pane_header::content_offset(floating, compact, sidebar, frame.y <= 0.);
        let width = self.pane_drag.space.map_or(frame.w, |s| s.area.w);
        let sidebar_width = if sidebar { self.sidebar_fraction.max(0.) * self.prefs.sidebar_width } else { 0. };
        let outer = compact && sidebar_width <= 0.5;
        let (leading, trailing) = pane_header::Geometry {
            frame,
            width,
            side: self.prefs.tab_style,
            compact: self.prefs.pane_style == PaneStyle::Compact,
            floating,
        }.presented(self.prefs.sidebar_width, self.sidebar_fraction, show_header && self.sidebar_motion.is_some());
        let right_inset = if outer && frame.x + frame.w >= width - 0.5 { 5. } else { 6. };
        // Keep the first terminal row out of the native traffic lights and
        // sidebar toggle without mounting a hidden caption or its hit targets.
        let protect_controls = !show_header && sidebar && (reserve_lights || leading > 10. || trailing > 0.);
        let header_above = show_header || protect_controls;
        let zoomed = self
            .active_session()
            .and_then(|s| s.active_tab())
            .and_then(|t| t.zoomed_pane)
            .is_some();
        let tab = self.active_session().and_then(|s| s.active_tab());
        let can_close = tab.is_some_and(|t| t.pane_ids().len() > 1);
        let can_zoom = can_close || zoomed;
        let split = tab.is_some_and(|t| matches!(t.layout, PaneLayout::Split { .. }));
        let can_float = floating || split;
        let can_drag_pane = split && !floating && !zoomed;
        // FloatingPointerHandle releases the header to the native title bar
        // while its pane fills the canvas. The pane still has floating controls.
        let moves_float = floating && !zoomed;
        let behavior = self.prefs.behavior;
        let highlight = self.prefs.highlight_active_pane && is_focused;

        let passive = outgoing.is_some();
        #[cfg(windows)]
        let caption_tab = tab.filter(|_| !moves_float && !passive).map(|tab| tab.id);
        let (detached, saved_header) = match outgoing {
            Some(view) => (Some(view.pane), view.header),
            None => (None, None),
        };
        let is_focused = saved_header.as_ref().map_or(is_focused, |header| header.focused);
        let Some(pane) = detached.or_else(|| panes.get(&pane_id).cloned()) else {
            return div()
                .id(SharedString::from(format!("pane-empty-{pane_id}")))
                .size_full()
                .rounded(px(radius))
                .bg(theme.background)
                .flex()
                .items_center()
                .justify_center()
                .text_color(theme.tertiary)
                .child(self.tr("Empty Pane"));
        };

        let metrics = if passive {
            Arc::new(Mutex::new(TerminalCanvasMetrics::default()))
        } else {
            self.pane_metrics.entry(pane_id).or_default().clone()
        };

        let program_background = if let Some(header) = &saved_header {
            header.background
        } else if self.prefs.match_program_backgrounds
            && behavior.edge != crate::palette_options::Edge::Background
        {
            metrics.lock().ok().and_then(|m| m.program_background)
        } else {
            None
        };
        let terminal_theme = self.selected_theme();
        let mut pane_theme = theme;
        if self.prefs.terminal_colors.display_p3 && !self.prefs.glass {
            // The pane supplies the default VT background. Keep the window
            // material, borders and inactive surfaces in interface colors.
            pane_theme.background = terminal_theme.terminal_ink(true).background;
        }
        let paint = pane_material::Paint::new(
            &self.prefs, pane_theme, self.window_active, is_focused, floating, program_background,
        );
        let opacity = paint.opacity;
        let header_theme = match program_background {
            Some(bg) if crate::terminal_colors::header_dark(bg) => {
                FugueTheme::default_dark().colors
            }
            Some(_) => FugueTheme::default_light().colors,
            None => theme,
        };

        // A collapsed sidebar places its toggle over a pane. Use that
        // corner pane's program contrast, even if a different pane has focus.
        if !passive && !floating && !self.prefs.sidebar_visible && program_background.is_some()
            && ((self.prefs.tab_style == TabStyle::Left && reserve_lights) || trailing > 0.)
        {
            self.toolbar.toggle_foreground = Some(header_theme.foreground);
        }
        if !passive {
            self.refresh_find(&pane, cx);
        }
        // The floating backdrop animates independently of the layout inside
        // it. Use its destination for the PTY, never an interpolated size.
        let presentation = presentation.or_else(|| {
            self.float_motion
                .filter(|lift| floating && lift.pane == pane_id)
                .map(|lift| (1., lift.destination))
        });
        let frame = pane_motion::scaled_bounds(frame, scale);
        #[cfg(windows)]
        let awaiting_frame = self.size_limit.queued
            || (!self.window_active && crate::app_icon::native::hwnd(window)
                .is_some_and(|hwnd| !terminal_window_visible(hwnd)));
        #[cfg(not(windows))]
        let awaiting_frame = false;
        let tiled = self.pane_drag.space.filter(|_| !floating).map(|s| (frame, s.area));
        let compact_style = self.prefs.pane_style == PaneStyle::Compact;
        let pane_frame = |card| {
            let corner = |round| px(if round { radius } else { 0. });
            paint.frame(card, compact_style, tiled, gpui::Corners {
                top_left: corner(tl), top_right: corner(tr),
                bottom_left: corner(bl), bottom_right: corner(br),
            })
        };
        // GPUI clips child quads to a rectangle. Match the inner edge of
        // the one-point pane border for header, program paint and fade.
        let inner = px((radius - 1.).max(0.));
        let corner = |on| if on { inner } else { px(0.) };
        let canvas_corners = gpui::Corners {
            top_left: if header_above { px(0.) } else { corner(tl) },
            top_right: if header_above { px(0.) } else { corner(tr) },
            bottom_left: corner(bl),
            bottom_right: corner(br),
        };
        // Keep feeding and painting the VT during transitions. Never turn
        // an outgoing card, hidden window or temporary frame into a resize.
        let defer_resize = passive || awaiting_frame || self.sidebar_motion.is_some()
            || (!self.prefs.smooth_terminal_resizing
                && (presentation.is_some() || self.hold_grid_for_drag()
                    || (self.window_active && native_resize())));
        let grid_revealed = self.window_active && !passive
            && self.presented_grids.reveal(&pane, defer_resize);
        let canvas = TerminalCanvasElement {
            corners: canvas_corners,
            material: self.palette_material.clone(),
            delegates_background: paint.delegates_background,
            paper: if paint.surface.a == 1. { paint.surface } else { theme.background },
            presentation,
            copy_progress: if passive || awaiting_frame { None } else { self.copy_progress(pane_id) },
            history_mib: self.prefs.scrollback_mib,
            smooth: self.prefs.smooth_scrolling,
            defer_resize,
            grid_revealed,
            search: self.find_bars.get(&pane_id).map(|bar| bar.search.clone()),
            cached_grid: self.prefs.developer_mode && self.prefs.cached_grid,
            match_background: self.prefs.match_program_backgrounds,
            pane: pane.clone(),
            theme: terminal_theme,
            typography: self.prefs.typography.clone(),
            colors: self.prefs.terminal_colors,
            behavior: self.prefs.behavior,
            header_above,
            font_family: self.prefs.font_family.clone(),
            font_size: self.prefs.font_size,
            cursor_style: self.prefs.cursor_style,
            force_cursor: self.prefs.force_cursor,
            cursor_overlay: (self.terminal_focus.owns(&pane) && self.cursor_effect().is_some())
                .then(|| self.cursor_overlay.clone()),
            cursor_hidden: self.blink.hidden(),
            focused: self.terminal_focus.owns(&pane),
            ime_preedit: if self.terminal_focus.owns(&pane) {
                self.ime_preedit.clone()
            } else {
                None
            },
            metrics_out: metrics.clone(),
        };

        // A departing card has no hit targets or focus handlers. In particular
        // its old header must never steal a click from the expanding pane.
        if passive {
            let header = saved_header.unwrap_or_default();
            let (controls_width, buttons) = header.controls(scale);
            let leading = header.leading * scale;
            let trailing = header.trailing * scale;
            let right = header.right * scale;
            let available = pane_header::text_space(frame.w, leading, trailing, controls_width, right, scale);
            return div()
                .id(SharedString::from(format!("departing-pane-{pane_id}")))
                .size_full().overflow_hidden()
                .when(tl, |d| d.rounded_tl(px(radius)))
                .when(tr, |d| d.rounded_tr(px(radius)))
                .when(bl, |d| d.rounded_bl(px(radius)))
                .when(br, |d| d.rounded_br(px(radius)))
                .bg(paint.surface)
                .map(pane_frame)
                .flex().flex_col()
                .when(protect_controls, |d| d.child(div().h(px(35. * scale)).flex_shrink_0()))
                .when(show_header, |d| d.child(div()
                    .h(px(35. * scale)).w_full().flex_shrink_0()
                    .when_some(paint.header.filter(|bg| *bg != paint.surface), |d, bg| {
                        d.rounded_tl(corner(tl)).rounded_tr(corner(tr)).bg(bg)
                    })
                    .child(pane_header::header_row(
                        floating, true, scale, header.offset, leading, right, trailing,
                        self.header_caption(
                            pane_id, false, header_theme, header.label,
                            floating, true, false, scale, available, opacity, window, cx,
                        ),
                        buttons,
                    ))))
                .child(div().relative().flex_1().size_full().overflow_hidden()
                    .opacity(paint.canvas_alpha).child(canvas).children(paint.overlay(canvas_corners)));
        }
        let metrics_down = metrics.clone();
        let metrics_up = metrics.clone();
        let pane_hover = pane.clone();
        let pane_scroll = pane.clone();
        let (history, rail) = self.history_bar(&pane, header_above, cx).unzip();
        let pointer = link_ui::pointer(pane.mouse_tracking(), window.modifiers());
        let link_hover = self.terminal_link_hover(&pane, metrics.clone(), rail.clone(), window);

        div()
            .id(SharedString::from(format!("pane-card-{pane_id}")))
            .relative()
            .child(self.pane_drag.cards.measure(pane_id))
            .map(|d| self.block_terminal_drop(d))
            .size_full()
            .when(tl, |d| d.rounded_tl(px(radius)))
            .when(tr, |d| d.rounded_tr(px(radius)))
            .when(bl, |d| d.rounded_bl(px(radius)))
            .when(br, |d| d.rounded_br(px(radius)))
            .overflow_hidden()
            .bg(paint.surface)
            .map(pane_frame)
            .when(highlight, |d| {
                d.relative().child(self.pane_border.measure(
                    pane_id,
                    floating,
                    [tl, tr, bl, br].map(|round| if round { radius } else { 0. }),
                ))
            })
            .flex()
            .flex_col()
            .when(protect_controls, |d| {
                d.child(div().w_full().h(px(35. * scale)).flex_shrink_0()
                    .map(crate::chrome::draggable))
            })
            .when(show_header, |d| {
                let theme = header_theme;
                let (controls_width, buttons, mut header) = self.header_controls(
                    pane_id, theme, is_focused, floating, zoomed, can_close, can_zoom, can_float, opacity, scale, cx,
                );
                let (title, cwd) = pane.header_caption(self.prefs.language);
                let label = pane_header::Label {
                    program: crate::program::for_pane(&pane),
                    title,
                    cwd,
                    exit_label: pane_header::exit_label(pane.exit.code(), self.tr("Exited")),
                    remote: self.active_session().and_then(|s| s.remote_host_name.clone())
                        .or_else(|| pane.remote_host_name.clone()),
                };
                header.label = label.clone();
                header.leading = leading;
                header.trailing = trailing;
                header.right = right_inset;
                header.offset = offset;
                header.background = program_background;
                self.pane_motion.remember_header(pane_id, header);
                // Store unscaled insets above so an interrupted entry can
                // reverse into an exit without applying the spring twice.
                let leading = leading * scale;
                let trailing = trailing * scale;
                let right_inset = right_inset * scale;
                let available = pane_header::text_space(
                    frame.w, leading, trailing, controls_width, right_inset, scale,
                );
                d.child(
                    div()
                        .id(SharedString::from(format!("pane-header-{pane_id}")))
                        .when(!self.pane_drag.pressed() && self.accepts_pane_header(), |d| d.child(pane_header::hover_region(
                            self.pane_drag.header == Some(pane_id),
                            cx.listener(move |v, over: &bool, _, cx| {
                                if *over {
                                    v.pane_drag.header = Some(pane_id);
                                } else if v.pane_drag.header == Some(pane_id) {
                                    v.pane_drag.header = None;
                                    if v.pane_drag.button.is_some_and(|(id, _)| id == pane_id) {
                                        v.pane_drag.button = None;
                                    }
                                }
                                cx.notify();
                            }),
                        )))
                        .h(px(35. * scale))
                        .when_some(paint.header.filter(|bg| *bg != paint.surface), |d, bg| {
                            d.rounded_tl(corner(tl)).rounded_tr(corner(tr)).bg(bg)
                        })
                        .flex_shrink_0()
                        .w_full()
                        .relative()
                        .child({
                            let anchor = div().absolute().inset_0().right(px(trailing))
                                .child(self.close_anchors.measure(pane_id));
                            #[cfg(windows)]
                            let anchor = anchor.when_some(caption_tab, |d, tab| {
                                d.child(self.pane_drag.captions.measure(tab, pane_id, !zoomed))
                            });
                            anchor
                        })
                        .when(floating, |d| d.cursor(gpui::CursorStyle::Arrow))
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                                if !this.accepts_pane_header() || !this.header_layout_current()
                                    || !this.active_session().and_then(|s| s.active_tab())
                                        .is_some_and(|tab| tab.presents_pane(pane_id))
                                {
                                    return;
                                }
                                if moves_float {
                                    this.start_drag(pane_id, ev.position, (0, 0), window, cx);
                                }
                                this.focus_header(pane_id, window);
                                cx.notify();
                            }),
                        )
                        .capture_any_mouse_down(cx.listener(move |this, event: &MouseDownEvent, window, cx| {
                            if header_context_click(event) {
                                cx.stop_propagation();
                                this.pane_drag.action = None;
                                if this.header_layout_current() {
                                    this.pane_context_down(pane_id, event, window, cx);
                                }
                            }
                        }))
                        .child(pane_header::header_row(
                            floating, moves_float, scale, offset, leading, right_inset, trailing,
                            self.header_caption(
                                pane_id, true, theme, label,
                                floating, moves_float, can_drag_pane, scale, available, opacity, window, cx,
                            ),
                            buttons,
                        )),
                )
            })
            .child(
                div()
                    .id(SharedString::from(format!("pane-canvas-{pane_id}")))
                    .map(|d| {
                        #[cfg(windows)]
                        let d=d.relative().child(self.native_drop.measure(paste_ui::drop_target::Area::Terminal(pane_id)));
                        d
                    })
                    .flex_1()
                    .size_full()
                    .overflow_hidden()
                    .opacity(paint.canvas_alpha)
                    .cursor(pointer)
                    .on_drop(cx.listener(move |v, paths: &gpui::ExternalPaths, w, cx| {
                        v.drop_paths(pane_id, paths.paths(), w, cx)
                    }))
                    .on_mouse_down(
                        MouseButton::Right,
                        cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                            v.aux_down(pane_id, e, w, cx)
                        }),
                    )
                    .on_mouse_down(
                        MouseButton::Middle,
                        cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                            v.aux_down(pane_id, e, w, cx)
                        }),
                    )
                    .on_mouse_move(
                        cx.listener(move |v, e: &MouseMoveEvent, w, cx| {
                            v.terminal_hover(&pane_hover, e, w, cx)
                        }),
                    )
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                            if this.close_prompt.is_some() || this.paste_prompt.is_some() {
                                return;
                            }
                            let Some(pane) = this.focus_terminal_press(pane_id, ev.button, window, cx)
                            else { return };
                            pane.claim_server_grid();
                            this.acknowledge_terminal(&pane);
                            let mut m = *metrics_down.lock().unwrap();
                            // A smooth wheel event may have moved the document
                            // since the canvas last painted.
                            m.fraction = pane.history().fraction;
                            let cell = m.cell_at(ev.position.x.into(), ev.position.y.into());
                            this.reported_left = None;
                            this.retain_local_drag(None);
                            #[cfg(windows)]
                            this.watch_terminal_press(MouseButton::Left, window, cx);
                            if m.hit(ev.position.x.into(), ev.position.y.into()).is_some()
                                && this.press_link(pane_id, cell, ev)
                            {
                                cx.stop_propagation();
                                cx.notify();
                                return;
                            }
                            this.reported_left = pane.report_button(
                                MouseButton::Left, m.mouse_at(ev.position), ev.modifiers,
                            );
                            if this.reported_left.is_some() {
                                this.copy_shine.remove(&pane_id);
                                cx.notify();
                                return;
                            }
                            this.begin_selection(
                                pane_id,
                                |fraction| {
                                    m.fraction = fraction;
                                    m.cell_at(ev.position.x.into(), ev.position.y.into())
                                },
                                ev.click_count.max(1) as usize,
                                ev.modifiers.alt,
                                ev.position,
                            );
                            cx.notify();
                        }),
                    )
                    .on_mouse_up(
                        MouseButton::Left,
                        cx.listener(move |this, ev: &MouseUpEvent, _, cx| {
                            let mut m = *metrics_up.lock().unwrap();
                            if let Some(pane) = this.focused_pane().filter(|p| p.id == pane_id) {
                                m.fraction = pane.history().fraction;
                            }
                            this.release_link(
                                pane_id,
                                m.hit(ev.position.x.into(), ev.position.y.into())
                                    .filter(|_| !rail.as_ref().is_some_and(|r| r.get().contains(&ev.position)))
                                    .unwrap_or((usize::MAX, usize::MAX)),
                                ev,
                                cx,
                            );
                        }),
                    )
                    .on_scroll_wheel(cx.listener(move |this, ev: &ScrollWheelEvent, window, cx| {
                        // The previous frame may still be receiving input
                        // between a tab/zoom change and the next paint.
                        if !this.active_session().is_some_and(|s| {
                            s.panes.get(&pane_id).is_some_and(|p| Arc::ptr_eq(p, &pane_scroll))
                                && s.active_tab().is_some_and(|t| t.presents_pane(pane_id))
                        }) {
                            this.gesture = Default::default();
                            cx.stop_propagation();
                            return;
                        }
                        if this.trackpad(pane_id, ev, window, cx) {
                            return;
                        }
                        let metrics = *metrics.lock().unwrap();
                        let wheel = crate::chrome::wheel_input(ev);
                        let lines = gestures::terminal_lines(ev, metrics.line_h, wheel.horizontal);
                        if lines.is_finite() && lines != 0. {
                            pane_scroll.wheel(
                                lines as f64,
                                this.prefs.smooth_scrolling
                                    && !this.find_bars.contains_key(&pane_id)
                                    && wheel.precise,
                                metrics.mouse_at(ev.position),
                                ev.modifiers,
                            );
                            cx.notify();
                            cx.stop_propagation();
                        }
                    }))
                    .relative()
                    .child(canvas)
                    .children(link_hover)
                    .children(history)
                    .when(self.find_bars.contains_key(&pane_id), |d| {
                        d.child(self.render_find(pane_id, frame.w, window, cx))
                    })
                    .children(paint.overlay(canvas_corners)),
            )
    }

    // MARK: - macOS-style Cascading Application Menu Overlay (Windows Menu Bar Replacement)

    fn render_app_menu_overlay(
        &self,
        active_cat: AppMenuCategory,
        row: Option<usize>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let theme = self.theme();
        use AppMenuCategory as Cat;
        // Keep the selected ancestor rows lit while the pointer or keyboard
        // enters a child. Every menu derives its anchor from the actual rows.
        let mut path = vec![active_cat];
        while let Some(parent) = path.last().and_then(|cat| cat.parent()) {
            path.push(parent);
        }
        path.reverse();
        let active_cat = path[0];
        let items = self.menu_items(active_cat, window);
        let selected_row = |items: &[AppMenuItemSpec], depth: usize| {
            match path.get(depth + 1) {
                Some(child) => items.iter().position(|item| item.submenu == Some(*child)),
                None => row,
            }
        };
        let max_height = (f32::from(window.viewport_size().height) - 106.).max(60.);

        let render_rows = |category: Cat,
                           items: &[AppMenuItemSpec],
                           row: Option<usize>,
                           cx: &mut Context<Self>| {
            items
                .iter().copied()
                .enumerate()
                .map(|(i, item)| {
                    if item.title.is_empty() {
                        return div()
                            .h(px(1.))
                            .flex_shrink_0()
                            .my(px(4.0))
                            .mx(px(6.0))
                            .bg(theme.border_alpha(0.6))
                            .into_any_element();
                    }
                    let cmd = item.command.filter(|_| item.enabled);
                    let selected = row == Some(i) && item.enabled;
                    let branch = item.submenu.filter(|_| item.enabled);
                    let enabled = item.enabled;
                    let entry = match cmd {
                        Some(AppCommand::ActivateWindow(id)) => {
                            self.menu_windows.iter().find(|entry| entry.id == id)
                        }
                        _ => None,
                    };
                    let title: SharedString = match entry {
                        Some(entry) => entry.title.clone().into(),
                        None => self.tr(item.title).into(),
                    };
                    let ink = if selected {
                        theme.accent_on_solid
                    } else if enabled {
                        theme.foreground
                    } else {
                        theme.tertiary
                    };
                    div()
                        .id(SharedString::from(format!(
                            "appmenu-item-{}-{i}",
                            category.label()
                        )))
                        .h(px(28.0))
                        .px(px(10.0))
                        .rounded(px(6.0))
                        .flex_shrink_0()
                        .when(selected, |d| d.bg(theme.accent_solid))
                        .on_mouse_move(cx.listener(move |this, event: &MouseMoveEvent, _, cx| {
                            if this.menu_mouse.replace(event.position) == Some(event.position) {
                                return;
                            }
                            this.menu_keys = Default::default();
                            let next = enabled.then_some(i);
                            let ActiveOverlay::AppMenu(current, _) = this.overlay else { return };
                            if let Some(child) = branch {
                                if current != child && current.parent() != Some(child) {
                                    if child == Cat::Pane {
                                        this.pane_menu_scroll = gpui::ScrollHandle::new();
                                    }
                                    this.overlay = ActiveOverlay::AppMenu(child, None);
                                    cx.notify();
                                }
                            } else if row != next || current != category {
                                this.overlay = ActiveOverlay::AppMenu(category, next);
                                cx.notify();
                            }
                        }))
                        .flex()
                        .flex_row()
                        .items_center()
                        .gap(px(8.0))
                        .on_click(cx.listener(move |this, _, window, cx| {
                            if let Some(child) = branch {
                                let index = AppMenuItemSpec::navigate(&this.menu_items(child, window), None, true);
                                if child == Cat::Pane {
                                    this.pane_menu_scroll = gpui::ScrollHandle::new();
                                }
                                this.overlay = ActiveOverlay::AppMenu(child, index);
                                cx.notify();
                            } else if let Some(c) = cmd {
                                // Alt and the release may precede the next paint.
                                let action = if category == Cat::File {
                                    this.menu_items(category, window).get(i)
                                        .filter(|item| item.enabled).and_then(|item| item.command)
                                } else {
                                    Some(c)
                                };
                                if let Some(action) = action {
                                    this.execute_command(action, window, cx);
                                }
                            }
                        }))
                        .child(div().w(px(12.0)).text_size(px(11.0)).text_color(ink).child(
                            if item.checked {
                                "✓"
                            } else if entry.is_some_and(|e| e.minimized) {
                                "◆"
                            } else {
                                ""
                            },
                        ))
                        .child(
                            div()
                                .flex_1()
                                .text_size(px(12.5))
                                .text_color(ink)
                                .when(entry.is_some(), |row| row.min_w_0().truncate())
                                .child(title),
                        )
                        .child(
                            div()
                                .text_size(px(11.0))
                                .text_color(if selected { ink } else { theme.tertiary })
                                .child(if branch.is_some() {
                                    "›".to_owned()
                                } else if let Some(command) = item.command {
                                    self.prefs.shortcuts.display(command, item.shortcut)
                                } else {
                                    item.shortcut.to_owned()
                                }),
                        )
                        .into_any_element()
                })
                .collect::<Vec<_>>()
        };
        let row = selected_row(&items, 0);
        let mut children = Vec::new();
        let mut left = 455.;
        let mut top = 85. + f32::from(self.menu_scroll.offset().y);
        let mut rows = items.as_slice();
        let submenus: Vec<_> = path.iter().skip(1)
            .map(|&cat| (cat, self.menu_items(cat, window)))
            .collect();
        let height = |items: &[AppMenuItemSpec]| -> f32 {
            items.iter().map(|item| if item.title.is_empty() { 10. } else { 29. }).sum()
        };
        for (depth, (category, entries)) in submenus.iter().enumerate() {
            let category = *category;
            let Some(anchor) = selected_row(rows, depth) else { break };
            let width = if category == Cat::Pane { 382. } else { 244. };
            let available = (f32::from(window.viewport_size().height) - 16.).max(60.);
            let panel_height = (height(entries) + 13.).min(available);
            let bottom = 8. + available - panel_height;
            let y = (top + height(&rows[..anchor]) - 7.).clamp(8., bottom);
            let x = (f32::from(window.viewport_size().width) - width - 8.).min(left).max(8.);
            children.push(
                div()
                    .id(SharedString::from(format!("app-menu-{}", category.label())))
                    .occlude()
                    .absolute()
                    .left(px(x))
                    .top(px(y))
                    .w(px(width))
                    .max_h(px(available))
                    .rounded(px(12.))
                    .bg(theme.raised_surface)
                    .border_1()
                    .border_color(theme.border)
                    .shadow_lg()
                    .overflow_y_scroll()
                    .when(category == Cat::Pane, |d| d.track_scroll(&self.pane_menu_scroll))
                    .p(px(6.))
                    .flex()
                    .flex_col()
                    .gap(px(1.))
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .children(render_rows(category, entries, selected_row(entries, depth + 1), cx)),
            );
            left = x + width - 7.;
            top = y + 7.;
            rows = entries;
        }
        div()
            .id("app-menu-backdrop")
            .absolute()
            .inset_0()
            .occlude()
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, _, cx| {
                    this.dismiss_app_menu(true);
                    cx.notify();
                }),
            )
            .child(
                div()
                    .id("app-menu-panel")
                    .absolute()
                    .top(px(44.))
                    .left(px(12.0))
                    .w(px(450.0))
                    .rounded(px(12.0))
                    .bg(theme.raised_surface)
                    .border_1()
                    .border_color(theme.border)
                    .shadow_lg()
                    .overflow_hidden()
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .flex()
                    .flex_col()
                    // macOS-style horizontal menu category strip!
                    .child(
                        div()
                            .h(px(34.))
                            .flex_shrink_0()
                            .px(px(8.0))
                            .bg(theme.surface)
                            .border_b_1()
                            .border_color(theme.border_alpha(0.6))
                            .flex()
                            .flex_row()
                            .items_center()
                            .gap(px(2.0))
                            .children(AppMenuCategory::ALL.into_iter().map(|cat| {
                                let selected = cat == active_cat;
                                div()
                                    .id(SharedString::from(format!("appmenu-cat-{}", cat.label())))
                                    .px(px(9.0))
                                    .py(px(4.0))
                                    .rounded(px(6.0))
                                    .cursor_pointer()
                                    .bg(if selected {
                                        theme.accent_solid
                                    } else {
                                        gpui::transparent_black()
                                    })
                                    .text_size(px(12.0))
                                    .font_weight(if cat == AppMenuCategory::Fugue || selected {
                                        FontWeight::SEMIBOLD
                                    } else {
                                        FontWeight::MEDIUM
                                    })
                                    .text_color(if selected {
                                        theme.accent_on_solid
                                    } else {
                                        theme.foreground
                                    })
                                    .on_mouse_move(cx.listener(
                                        move |this, event: &MouseMoveEvent, _, cx| {
                                            if this.menu_mouse.replace(event.position)
                                                != Some(event.position)
                                                && !selected
                                            {
                                                this.menu_keys = Default::default();
                                                this.menu_scroll = gpui::ScrollHandle::new();
                                                this.overlay = ActiveOverlay::AppMenu(cat, None);
                                                cx.notify();
                                            }
                                        },
                                    ))
                                    .on_mouse_down(
                                        MouseButton::Left,
                                        cx.listener(move |this, _, _, cx| {
                                            this.menu_keys = Default::default();
                                            this.menu_scroll = gpui::ScrollHandle::new();
                                            this.overlay = ActiveOverlay::AppMenu(cat, None);
                                            cx.notify();
                                        }),
                                    )
                                    .child(self.tr(cat.label()))
                            })),
                    )
                    // Submenu items
                    .child(
                        div()
                            .id("app-menu-list")
                            .max_h(px(max_height))
                            .overflow_y_scroll()
                            .track_scroll(&self.menu_scroll)
                            .p(px(6.0))
                            .flex()
                            .flex_col()
                            .gap(px(1.0))
                            .children(render_rows(active_cat, &items, row, cx)),
                    ),
            )
            .children(children)
    }

    // MARK: - Command Palette Overlay (Ctrl+Shift+P)

    fn set_blink(&mut self, ms: u16) {
        self.prefs.configure_blink(ms, !BLINK_PRESETS.iter().any(|(_, v)| *v == ms));
        self.blink.restart(std::time::Instant::now());
        self.prefs.save();
        self.overlay = ActiveOverlay::None;
    }

    // WorkspaceWindow handles outside presses before dispatching them to the
    // control beneath the dimmer. Only the panel itself masks terminal input.
    fn transient_panel<D: gpui::InteractiveElement>(d: D, cx: &mut Context<Self>) -> D {
        d.occlude()
            .on_mouse_down_out(cx.listener(Self::dismiss_palette_outside))
            .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
    }

    fn dismiss_palette_outside(&mut self, _: &MouseDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        if self.close_prompt.is_some() || self.paste_prompt.is_some() {
            return;
        }
        if let ActiveOverlay::Value { page: ValuePage::Session, text, .. } = &mut self.overlay {
            self.palette_query.commit_composition(text);
        }
        let submit = match &self.overlay {
            ActiveOverlay::SessionSwitcher { anchor: Some(_), .. } => {
                // The tab-strip popover consumes the press that closes it.
                cx.stop_propagation();
                false
            }
            ActiveOverlay::Shortcuts => {
                self.palette_editor.cancel();
                false
            }
            ActiveOverlay::Value { page: ValuePage::Session, text, .. } => {
                !text.trim().is_empty() && session_header::session_label(text).is_some()
            }
            ActiveOverlay::CommandPalette { .. } | ActiveOverlay::SessionSwitcher { .. }
            | ActiveOverlay::Hosts(_) | ActiveOverlay::Choices(_) | ActiveOverlay::Relay(_)
            | ActiveOverlay::Value { .. } => false,
            _ => return,
        };
        self.palette_query.blur();
        self.palette_mouse = None;
        self.ime_preedit = None;
        self.palette_return = None;
        if submit {
            self.submit_value();
        } else {
            self.overlay = ActiveOverlay::None;
        }
        self.focus_handle.focus(window);
        cx.notify();
    }

    fn track_query_drag<D: gpui::InteractiveElement>(d: D, cx: &mut Context<Self>) -> D {
        d.on_mouse_move(cx.listener(|this, e: &MouseMoveEvent, _, cx| {
            if let Some(query) = this.overlay.input_query(&this.palette_editor) {
                if this.palette_query.drag(query, e) {
                    cx.notify();
                }
            }
        }))
        .on_mouse_up(
            MouseButton::Left,
            cx.listener(|this, _, _, _| this.palette_query.release()),
        )
    }

    fn matching_themes(custom: &[FugueTheme], dark: bool, query: &str) -> Vec<FugueTheme> {
        let query = crate::language::search_key(query.trim());
        let mut themes = FugueTheme::catalog()
            .iter()
            .chain(custom)
            .filter(|t| t.dark == dark && crate::language::search_key(&t.name).contains(&query))
            .cloned()
            .collect::<Vec<_>>();
        let seed = if dark { "merino-dark" } else { "merino-light" };
        themes.sort_by(|a,b| {
            (a.id != seed).cmp(&(b.id != seed))
                .then_with(|| path_catalog::natural(&a.name.to_lowercase(), &b.name.to_lowercase()))
        });
        themes
    }

    fn choose_theme(&mut self, theme: &FugueTheme) {
        self.set_theme_selection(theme);
        self.overlay = ActiveOverlay::None;
    }

    fn set_theme_selection(&mut self, theme: &FugueTheme) {
        if let Err(error) = self.prefs.commit_theme_change(|prefs| {
            if theme.dark {
                prefs.dark_theme_id = theme.id.clone();
            } else {
                prefs.light_theme_id = theme.id.clone();
            }
            Ok(())
        }) {
            self.imports.save_error(self.settings_window.is_some(), self.prefs.language, error);
        }
    }

    fn hover_palette_row(&mut self, index: usize, ev: &MouseMoveEvent, cx: &mut Context<Self>) {
        if self.palette_mouse == Some(ev.position) || ev.pressed_button.is_some() {
            return;
        }
        self.palette_mouse = Some(ev.position);
        let selected = match &mut self.overlay {
            ActiveOverlay::SessionSwitcher { selected, .. } => {
                if *selected != Some(index) {
                    *selected = Some(index);
                    cx.notify();
                }
                return;
            }
            ActiveOverlay::CommandPalette { selected, .. }
            | ActiveOverlay::Value { selected, .. } => selected,
            ActiveOverlay::Hosts(p) => &mut p.selected,
            ActiveOverlay::Relay(p) => &mut p.selected,
            ActiveOverlay::Shortcuts => &mut self.palette_editor.selected,
            ActiveOverlay::Choices(c) => &mut c.selected,
            _ => return,
        };
        if *selected != index {
            *selected = index;
            self.palette_transition.reveal_hovered(index);
            cx.notify();
        }
    }

    fn command_footer(&self, scale: f32) -> gpui::Div {
        let theme = self.theme();
        let keycap = |text: &'static str| {
            div()
                .min_w(px(22. * scale))
                .h(px(18. * scale))
                .flex()
                .items_center()
                .justify_center()
                .px(px(5. * scale))
                .relative()
                // The keycap is stroked inside its bounds. Its border should
                // not contribute to the text advance or the 18 pt height.
                .child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, w, _| {
                            w.paint_quad(gpui::quad(
                                bounds,
                                px(4. * scale),
                                gpui::transparent_black(),
                                px(0.75 * scale),
                                theme.secondary.opacity(0.35),
                                Default::default(),
                            ));
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
                .font_weight(FontWeight::MEDIUM)
                .child(text)
        };
        div()
            // SwiftUI lays out the separator above the 34 pt footer.
            .h(px(34. * scale + 1.))
            .flex_shrink_0()
            .border_t_1()
            .border_color(theme.fg_alpha(0.12))
            .flex()
            .items_center()
            .justify_end()
            .when(self.prefs.language.is_chinese(), |d| d.pt(px(2. * scale)))
            .px(px(12. * scale))
            .text_size(px(11. * scale))
            .text_color(theme.secondary)
            .gap(px(6. * scale))
            .child(self.tr("Change Keybinding"))
            .child(keycap("Ctrl+↩"))
            .child(div().ml(px(8. * scale)).child(self.tr("Action")))
            .child(keycap("↩"))
    }

    fn render_command_palette(
        &self,
        query: &str,
        selected: usize,
        items: &[palette_results::Row],
        relay: bool,
        alpha: f32,
        live: bool,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let height = f32::from(window.viewport_size().height);
        let theme = self.theme();
        let scale = 0.98 + alpha * 0.02;
        let selected = if selected < items.len() { selected } else { 0 };
        let highlight = SharedString::from(if relay { String::new() } else { query.to_owned() });
        div()
            .id("palette-backdrop")
            .absolute()
            .inset_0()
            .flex()
            .justify_center()
            .items_start()
            .pt(px(92. * scale))
            .when(live, |d| Self::track_query_drag(d, cx))
            .child(
                self.palette_panel(scale)
                    .when(live, |d| {
                        Self::track_query_drag(Self::transient_panel(d, cx), cx)
                    })
                    .when(relay, |d| {
                        d.child(
                            self.subpage_field(
                                self.tr("Relay to Agent"),
                                query,
                                self.tr("Add handoff note or filter agents…"),
                                scale,
                                live,
                                cx,
                            )
                            .mx(px(6. * scale))
                            .mt(px(6. * scale))
                            .mb(px(4. * scale)),
                        )
                    })
                    .when(!relay, |d| {
                        d.child(
                            div()
                                .h(px(30. * scale))
                                .mx(px(6. * scale))
                                .mt(px(6. * scale))
                                .mb(px(4. * scale))
                                .rounded(px(9. * scale))
                                .bg(theme.palette_input())
                                .flex_shrink_0()
                                .px(px(10.0 * scale))
                                .border_color(theme.border_alpha(0.6))
                                .flex()
                                .flex_row()
                                .items_center()
                                .gap(px(8. * scale))
                                .when(live, |d| {
                                    d.cursor_text().on_mouse_down(
                                        MouseButton::Left,
                                        cx.listener(|this, e: &MouseDownEvent, _, cx| {
                                            if let ActiveOverlay::CommandPalette { query, .. } =
                                                &this.overlay
                                            {
                                                this.palette_query.down(query, e);
                                                cx.stop_propagation();
                                                cx.notify();
                                            }
                                        }),
                                    )
                                })
                                .child(crate::chrome::toolbar::sized_glyph(
                                    "palette-search", theme.secondary, true, 18. * scale,
                                ))
                                .child(div().flex_1().min_w_0().h(px(20. * scale)).overflow_hidden().child(
                                    self.palette_query.palette_field(
                                        query,
                                        self.tr("Search commands, sessions, and tabs…"),
                                        live && self.window_active,
                                        self.prefs.language.is_chinese(),
                                        theme,
                                        scale,
                                    ),
                                )),
                        )
                    })
                    .child(
                        div()
                            .px(px(6. * scale))
                            // A grouped handoff list begins at the title, including
                            // when its contents are too short to scroll.
                            .pt(px((if relay { 0. } else { 4. }) * scale))
                            .pb(px(4. * scale))
                            .flex()
                            .flex_col()
                            .gap(px(2. * scale))
                            .id("palette-list")
                            .map(|d| self.palette_transition.list(d, live, scale))
                            .max_h(px((height - 175.).clamp(100., 426.) * scale))
                            .when(items.is_empty(), |d| {
                                d.child(
                                    div()
                                        .h(px(56. * scale))
                                        .flex()
                                        .items_center()
                                        .justify_center()
                                        .text_size(px(palette_results::label_size(self.prefs.language.is_chinese()) * scale))
                                        .text_color(theme.secondary)
                                        .child(self.tr("No Results")),
                                )
                            })
                            .children(items.iter().enumerate().map(|(i, row)| {
                                // Keep a header and its first result in the same scroll item.
                                div()
                                    .flex()
                                    .flex_col()
                                    .flex_shrink_0()
                                    .w_full()
                                    .when_some(row.section, |d, section| {
                                        let label = self.tr(section);
                                        let (height, top) = palette_results::section_layout(
                                            i == 0, relay, label.is_ascii(),
                                        );
                                        d.child(
                                            div()
                                                .pl(px(12. * scale))
                                                .pt(px(top * scale))
                                                .h(px(height * scale))
                                                .line_height(px(12. * scale))
                                                .text_size(px(11. * scale))
                                                .font_weight(FontWeight::SEMIBOLD)
                                                .text_color(theme.tertiary)
                                                .child(div().relative()
                                                    .top(px(palette_results::heading_offset(label.is_ascii()) * scale))
                                                    .child(label)),
                                        )
                                    })
                                    .child(self.palette_result_row(
                                        row,
                                        items.len(),
                                        i,
                                        selected == i,
                                        &highlight,
                                        window,
                                        scale,
                                        live,
                                        cx,
                                    ))
                            })),
                    )
                    .when(!relay, |d| d.child(self.command_footer(scale)))
            )
    }

    // Ordinary close popovers leave the title bar live outside full screen.
    fn blocks_window_controls(&self, fullscreen: bool) -> bool {
        self.workspace_host.is_some()
            || self.paste_prompt.is_some()
            || self.imports.alert(false)
            || self.close_prompt.as_ref().is_some_and(|r| fullscreen || r.scope == CloseScope::Quit)
    }

    // A sheet owns the Settings window through its final dismissal frame.
    // Disconnected server pages hide suspended drafts behind the retry UI.
    fn settings_sheet_visible(&self) -> bool {
        self.imports.alert(true)
            || self.shortcut_alert_visible()
            || (self.settings_page == SettingsTab::Themes && self.themes.sheet_visible())
            || (!self.services.unavailable() && self.services.has_sheet())
    }

    fn open_settings_page(&mut self, page: SettingsTab) {
        self.font_ui.release_step();
        self.finish_number();
        self.settings_category_press = None;
        self.settings_pressed = None;
        self.interface.menu = None;
        self.settings_editor = Default::default();
        if self.settings_page != page {
            self.font_ui = Default::default();
            self.services.leave();
            self.invalidate_settings_return();
            self.settings_back.push(self.settings_page);
            self.settings_forward.clear();
            self.settings_page = page;
        }
        // The sidebar field outlives the detail page. Only another editor or
        // closing Settings takes focus from it, including during IME preedit.
        self.search.reset_scroll();
    }

    fn release_settings_category(&mut self, page: SettingsTab, inside: bool, cx: &mut Context<Self>) {
        if self.settings_category_press != Some(page) {
            return;
        }
        self.settings_category_press = None;
        let live = self.search.press_live();
        self.search.cancel_press();
        if live && inside {
            if page != SettingsTab::Search {
                self.open_settings_page(page);
            } else if self.settings_page != page {
                // All Settings uses Back, preserving the result for Forward.
                self.navigate_settings(false);
            }
        }
        cx.notify();
    }

    fn release_navigation(&mut self, forward: bool, inside: bool, cx: &mut Context<Self>) {
        // Both segments receive the release, one as an outside event. Only
        // the segment that owned the press can consume it.
        if self.settings_pressed != Some(forward) {
            return;
        }
        self.settings_pressed = None;
        let live = self.search.press_live();
        self.search.cancel_press();
        if live && inside {
            self.navigate_settings(forward);
        }
        cx.notify();
    }

    fn navigate_settings(&mut self, forward: bool) {
        self.font_ui.release_step();
        self.finish_number();
        self.settings_category_press = None;
        self.settings_pressed = None;
        if !forward && self.settings_page == SettingsTab::Search {
            self.clear_search();
            return;
        }
        let (source, target) = if forward {
            (&mut self.settings_forward, &mut self.settings_back)
        } else {
            (&mut self.settings_back, &mut self.settings_forward)
        };
        if let Some(page) = source.pop() {
            self.interface.menu = None;
            self.settings_editor = Default::default();
            self.services.leave();
            self.font_ui = Default::default();
            target.push(self.settings_page);
            self.invalidate_settings_return();
            self.settings_page = page;
            self.search.reset_scroll();
            if page == SettingsTab::Search {
                self.search.reveal_selection();
            }
        }
    }

    fn settings_body(&self, window: &Window, cx: &mut Context<Self>) -> gpui::AnyElement {
        let theme = self.theme();
        let hover_bg = theme.hover_fill();
        let selected_bg = theme.fg_alpha(if self.prefs.tint_with_theme { 0.05 } else { 0.045 });
        let tab = self.settings_page;
        let sidebar = self.settings_split.sidebar();
        // Match the narrow settings sidebar without changing line wrapping in the forms.
        // Keep native CJK metrics and use the small optical size for Latin navigation.
        let chinese = self.prefs.language.is_chinese();
        let navigation_font = if chinese {
            ".SystemUIFont"
        } else {
            "Segoe UI Variable Small"
        };
        let content: gpui::AnyElement = match tab {
            SettingsTab::AgentsGeneral => self.agents_general(cx).into_any_element(),
            SettingsTab::Search => self.search_results(cx),
            SettingsTab::PaneBehavior => self.pane_behavior(cx),
            SettingsTab::Interface => self.render_settings_interface(cx).into_any_element(),
            SettingsTab::Themes => self.render_settings_themes(window, cx).into_any_element(),
            SettingsTab::Terminal => self.render_settings_terminal(cx).into_any_element(),
            SettingsTab::AdvancedFont => self.advanced_font(cx).into_any_element(),
            SettingsTab::Server | SettingsTab::RemoteHosts => self.server_page(cx),
            SettingsTab::Shortcuts => self.shortcut_settings(cx),
            SettingsTab::Integrations | SettingsTab::AgentCommands | SettingsTab::Schedules => self.server_page(cx),
            SettingsTab::Notifications => self.render_notifications(None, cx),
            SettingsTab::Activity(s) => self.render_notifications(Some(s), cx),
            SettingsTab::Developer => self.developer_page(cx),
        };

        div()
            .size_full()
            .flex()
            .relative()
            .bg(theme.window_surface)
            .text_color(theme.foreground)
            .child(
                div()
                    .absolute()
                    .left_0()
                    .top_0()
                    .bottom_0()
                    .w(px(sidebar))
                    .bg(if theme.dark {
                        rgb(0x222629)
                    } else {
                        rgb(0xffffff)
                    }),
            )
            .child(
                div()
                    .w(px(sidebar - 8.))
                    .ml(px(8.))
                    .my(px(8.))
                    .flex_shrink_0()
                    .bg(theme.surface.blend(theme.window_surface.opacity(0.32)))
                    .rounded(px(16.))
                    .shadow(vec![gpui::BoxShadow {
                        color: hsla(0., 0., 0., if theme.dark { 0.08 } else { 0.09 }),
                        offset: gpui::point(px(0.), px(3.)),
                        blur_radius: px(16.),
                        spread_radius: px(0.),
                    }])
                    .border_1()
                    .border_color(if theme.dark {
                        theme.surface.blend(hsla(0.60, 0.40, 0.70, 0.16))
                    } else {
                        hsla(0., 0., 1., 0.60)
                    })
                    .pl(px(11.))
                    .pr(px(11.))
                    .flex()
                    .flex_col()
                    .child(div().h(px(55.)).flex_shrink_0())
                    .child(self.search_field(cx))
                    .child(
                        div()
                            .id("settings-category-list")
                            .flex_1()
                            .min_h_0()
                            .overflow_y_scroll()
                            .flex()
                            .flex_col()
                            .children(self.search.sidebar().into_iter().map(|(t, gap)| {
                                let sel = t == tab
                                    || (t == SettingsTab::Integrations && tab == SettingsTab::AgentCommands)
                                    || (t == SettingsTab::Interface
                                        && tab == SettingsTab::PaneBehavior)
                                    || (t == SettingsTab::Terminal
                                        && tab == SettingsTab::AdvancedFont)
                                    || (t == SettingsTab::Notifications
                                        && matches!(tab, SettingsTab::Activity(_)));
                                div()
                                    .id(SharedString::from(format!("set-nav-{}", t.label())))
                                    .h(px(32.))
                                    .flex_shrink_0()
                                    .line_height(px(18.))
                                    .when(gap, |d| d.mt(px(13.)))
                                    .rounded(px(8.))
                                    .bg(if sel { selected_bg } else { gpui::transparent_black() })
                                    .flex()
                                    .items_center()
                                    .px(px(4.))
                                    // SwiftUI uses a 24 pt plain button inside a 32 pt row.
                                    // The selection background extends into the four-point insets.
                                    .child(
                                        div()
                                            .id(SharedString::from(format!("set-button-{}", t.label())))
                                            .flex_1().min_w_0().h(px(24.)).px(px(2.))
                                            .flex().items_center().gap(px(8.))
                                            .cursor_pointer()
                                            .font_family(navigation_font)
                                            .text_size(px(if chinese { 13. } else { 13.15 }))
                                            .font_weight(match (chinese, sel) {
                                                (false, true) => FontWeight::BOLD,
                                                (false, false) => FontWeight::MEDIUM,
                                                (true, true) => FontWeight::SEMIBOLD,
                                                (true, false) => FontWeight::NORMAL,
                                            })
                                            .text_color(if sel && chinese && !theme.dark {
                                                theme.fg_alpha(0.90)
                                            } else if !chinese && !sel {
                                                theme.fg_alpha(if theme.dark { 0.97 } else { 0.92 })
                                            } else {
                                                theme.foreground
                                            })
                                            .when(self.search.press_live() && self.settings_category_press == Some(t), |d| {
                                                d.hover(|s| s.opacity(0.6))
                                            })
                                            .on_mouse_down(MouseButton::Left, cx.listener(move |this, _, w, cx| {
                                                this.begin_settings_navigation(w, cx);
                                                this.settings_category_press = Some(t);
                                                cx.notify();
                                            }))
                                            .on_mouse_up(MouseButton::Left, cx.listener(move |this, _, _, cx| {
                                                this.release_settings_category(t, true, cx);
                                            }))
                                            .on_mouse_up_out(MouseButton::Left, cx.listener(move |this, _, _, cx| {
                                                this.release_settings_category(t, false, cx);
                                            }))
                                            .child(notification_ui::icon(t, theme.dark))
                                            .child(div().min_w_0().truncate()
                                                .when(chinese, |d| d.relative().top(px(1.)))
                                                .child(self.tr(if t == SettingsTab::Search {
                                                    "All Settings"
                                                } else {
                                                    t.label()
                                                }))),
                                    )
                            })),
                    ),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .flex()
                    .flex_col()
                    .child(
                        div()
                            .h(px(52.))
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .pl(px(8.))
                            .gap(px(8.))
                            .relative()
                            .child(
                                div()
                                    .absolute()
                                    .inset_0()
                                    .map(crate::chrome::draggable),
                            )
                            .child(
                                div()
                                    .id("settings-history")
                                    .occlude()
                                    .flex()
                                    .items_center()
                                    .rounded_full()
                                    .shadow(vec![gpui::BoxShadow {
                                        color: hsla(
                                            0.,
                                            0.,
                                            0.,
                                            if theme.dark { 0.1 } else { 0.19 },
                                        ),
                                        offset: gpui::point(px(0.), px(7.)),
                                        blur_radius: px(20.),
                                        spread_radius: px(0.),
                                    }])
                                    .bg(theme.surface.blend(hsla(
                                        0.,
                                        0.,
                                        1.,
                                        if theme.dark { 0.045 } else { 0.52 },
                                    )))
                                    .relative()
                                    .child(
                                        div()
                                            .absolute()
                                            .inset_0()
                                            .rounded_full()
                                            .border_1()
                                            .border_color(if theme.dark {
                                                hsla(0.59, 0.48, 0.69, 0.15)
                                            } else {
                                                hsla(0., 0., 1., 0.55)
                                            }),
                                    )
                                    .child(
                                        div()
                                            .absolute()
                                            .left(px(36.))
                                            .top(px(8.))
                                            .w(px(1.))
                                            .h(px(20.))
                                            .bg(theme.fg_alpha(if theme.dark {
                                                0.085
                                            } else {
                                                0.06
                                            })),
                                    )
                                    .children([false, true].into_iter().map(|forward| {
                                        let enabled = if forward {
                                            !self.settings_forward.is_empty()
                                        } else {
                                            !self.settings_back.is_empty()
                                        };
                                        let pressed = self.search.press_live() && self.settings_pressed == Some(forward);
                                        let tip = self.tr(if forward {
                                            "Go to the next Settings page"
                                        } else {
                                            "Go to the previous Settings page"
                                        });
                                        let arrow = hsla(
                                            0.,
                                            0.,
                                            if theme.dark { 1. } else { 0. },
                                            match (theme.dark, enabled) {
                                                (false, true) => 0.70,
                                                (false, false) => 0.26,
                                                (true, true) => 0.91,
                                                (true, false) => 0.295,
                                            },
                                        );
                                        div()
                                            .id(if forward {
                                                "settings-forward"
                                            } else {
                                                "settings-back"
                                            })
                                            .w(px(36.5))
                                            .h(px(36.))
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .rounded_full()
                                            .when(enabled, |d| {
                                                d.cursor_pointer()
                                                    .hover(move |s| {
                                                        s.bg(if pressed {
                                                            theme.fg_alpha(0.14)
                                                        } else {
                                                            hover_bg
                                                        })
                                                    })
                                                    // A quick click can deliver both events before
                                                    // the next frame. Track release even on that frame.
                                                    .on_mouse_down(
                                                        MouseButton::Left,
                                                        cx.listener(move |this, _, w, cx| {
                                                            this.begin_settings_navigation(w, cx);
                                                            this.settings_pressed = Some(forward);
                                                            cx.notify();
                                                        }),
                                                    )
                                                    .on_mouse_up(
                                                        MouseButton::Left,
                                                        cx.listener(move |this, _, _, cx| {
                                                            this.release_navigation(
                                                                forward, true, cx,
                                                            )
                                                        }),
                                                    )
                                                    .on_mouse_up_out(
                                                        MouseButton::Left,
                                                        cx.listener(move |this, _, _, cx| {
                                                            this.release_navigation(
                                                                forward, false, cx,
                                                            )
                                                        }),
                                                    )
                                            })
                                            .when(!self.search.press_live() || self.settings_pressed.is_none(), |d| {
                                                d.tooltip(move |_, cx| update_notice::detail(tip, theme, cx))
                                            })
                                            .child(crate::chrome::toolbar::glyph(
                                                if forward { "settings-forward" } else { "settings-back" },
                                                arrow,
                                                true,
                                            ))
                                    })),
                            )
                            .text_size(px(15.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(hsla(
                                0.,
                                0.,
                                if theme.dark { 1. } else { 0. },
                                if theme.dark { 0.91 } else { 0.72 },
                            ))
                            .child(
                                div()
                                    // The title uses the regular system face. The
                                    // sidebar uses the small optical size separately.
                                    .font_family(".SystemUIFont")
                                    .relative()
                                    .left(px(if chinese { 2. } else { 1. }))
                                    .top(px(if chinese { 1. } else { 0. }))
                                    .text_size(px(if chinese { 15. } else { 14.75 }))
                                    .line_height(px(18.))
                                    .child(self.tr(tab.label())),
                            )
                            .when(tab == SettingsTab::Shortcuts, |d| {
                                d.child(self.shortcut_options(cx))
                            }),
                    )
                    .child(
                        div()
                            .id(SharedString::from(format!(
                                "settings-scroll-{}",
                                tab.label()
                            )))
                            .flex_1()
                            .overflow_y_scroll()
                            .track_scroll(&self.search.scroll)
                            .when(
                                matches!(tab, SettingsTab::Terminal | SettingsTab::AdvancedFont),
                                |s| s.track_scroll(&self.font_ui.scroll),
                            )
                            .when(tab == SettingsTab::Shortcuts, |d| {
                                d.track_scroll(&self.settings_editor.scroll)
                            })
                            .when(
                                matches!(
                                    tab,
                                    SettingsTab::Server | SettingsTab::Integrations
                                        | SettingsTab::AgentCommands
                                        | SettingsTab::Schedules
                                        | SettingsTab::RemoteHosts
                                ),
                                |d| d.track_scroll(&self.services.scroll),
                            )
                            .px(px(20.))
                            .when(!tab.server_page() || !self.services.unavailable(), |d| d.pb(px(20.)))
                            .child(content),
                    ),
            )
            // The unified toolbar extends to both sidebar edges, including
            // the margins outside its inset card. The divider and lights are
            // painted above this hit area. Search begins at y=64.
            .child(div().absolute().left_0().top_0().w(px(sidebar)).h(px(64.))
                .map(crate::chrome::draggable))
            .child(self.settings_divider(cx))
            .when(
                matches!(
                    tab,
                    SettingsTab::Terminal | SettingsTab::AdvancedFont | SettingsTab::PaneBehavior
                ),
                |s| s.children(self.font_popover(cx)),
            )
            .when(tab == SettingsTab::Integrations && !self.services.unavailable(), |d| {
                d.children(self.bot_menu(cx))
            })
            .when(tab == SettingsTab::RemoteHosts && !self.services.unavailable(), |d| {
                d.children(self.host_context(cx))
            })
            .when(matches!(tab, SettingsTab::Interface | SettingsTab::AgentsGeneral | SettingsTab::Activity(_)), |d| {
                d.children(self.interface_menu(cx))
            })
            .when(tab == SettingsTab::Shortcuts, |d| {
                d.child(self.shortcut_menu_events(cx))
            })
            .into_any_element()
    }

    // DirectWrite's Segoe UI Variable Small semibold is lighter than the
    // 13 pt macOS group header. Its bold face at 13 pt preserves the width.
    fn settings_group_title(&self, key: &'static str) -> gpui::Div {
        div()
            .text_size(px(13.))
            .font_weight(FontWeight::SEMIBOLD)
            .when(self.prefs.language.is_chinese() && !self.theme().dark, |d| {
                d.text_color(self.theme().fg_alpha(0.87))
            })
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small")
                    .font_weight(FontWeight::BOLD)
                    .text_size(px(13.1))
            })
            .child(self.tr(key))
    }

    fn settings_row_title(&self, key: &'static str) -> gpui::Div {
        div()
            .when(self.prefs.language.is_chinese() && matches!(key, "Terminal font" | "Font size"), |d| {
                d.relative().top(px(1.))
            })
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small")
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(self.theme().fg_alpha(0.91))
            })
            .child(self.tr(key))
    }

    fn render_settings_terminal(&self, cx: &mut Context<Self>) -> impl IntoElement {
        let theme = self.theme();
        let section = |key| self.settings_group_title(key).pl(px(10.)).h(px(26.));
        let card = || {
            div()
                .bg(theme.settings_group_fill())
                .rounded(px(12.))
                .px(px(10.))
                .flex()
                .flex_col()
                .mb(px(30.))
        };
        let color_row =
            |key: &'static str,
             detail,
             on: bool,
             locked: bool,
             change: fn(&mut crate::terminal_colors::TerminalColors)| {
                div()
                    .h(px(45.5))
                    .flex()
                    .items_center()
                    .justify_between()
                    .when(key != "Use Display P3 color space", |d| {
                        d.pb(px(1.)).relative().child(interface_ui::form_rule(theme, true, -0.5))
                    })
                    .child(
                        div()
                            .flex()
                            .flex_col()
                            .gap(px(if self.prefs.language.is_chinese() { 4. } else { 6. }))
                            .min_w_0()
                            .child(
                                self.settings_row_title(key).line_height(px(16.)),
                            )
                            .child(
                                div()
                                    .line_height(px(12.))
                                    .text_size(px(10.))
                                    .when(!self.prefs.language.is_chinese(), |d| {
                                        // Keep the optical size and baseline stable
                                        // across Windows system UI font choices.
                                        d.font_family("Segoe UI Variable Small")
                                            .text_size(px(10.45))
                                            .relative()
                                            .top(px(-1.5))
                                    })
                                    // At 10 px DirectWrite renders denser CJK strokes.
                                    .text_color(if self.prefs.language.is_chinese() && !theme.dark {
                                        theme.tertiary.opacity(0.72)
                                    } else {
                                        theme.tertiary
                                    })
                                    .child(self.tr(detail)),
                            ),
                    )
                    .child(
                        self.settings_switch(key, on, !locked, cx.listener(move |this, _, _, cx| {
                            change(&mut this.prefs.terminal_colors);
                            this.prefs.save();
                            cx.notify();
                        }))
                            .tooltip({
                                let tip = self.tr(if key == "Improve text contrast" {
                                    "Included automatically when Force theme palette for text is enabled."
                                } else {
                                    detail
                                });
                                move |_, cx| update_notice::detail(tip, theme, cx)
                            }),
                    )
            };
        let colors = self.prefs.terminal_colors;
        let row = |label| {
            div()
                .flex()
                .items_center()
                .justify_between()
                .h(px(36.))
                .child(self.tr(label))
        };
        let footer = |label| {
            div()
                .px(px(10.))
                .text_size(px(10.))
                .line_height(px(14.))
                .text_color(theme.secondary)
                .pb(px(22.))
                .child(self.tr(label))
        };
        let toggle = |label, enabled, command| {
            self.settings_switch(label, enabled, true, cx.listener(move |this, _, window, cx| {
                this.execute_command(command, window, cx);
                cx.notify();
            }))
        };
        let scroll_detail=self.tr("Move through terminal history smoothly with a trackpad or Magic Mouse. Programs that handle scrolling themselves, and scrolling while Find is open, still move by whole lines.");
        let smooth = self
            .settings_switch("Smooth scrolling", self.prefs.smooth_scrolling, true, cx.listener(|this, _, _, cx| {
                this.prefs.smooth_scrolling ^= true;
                this.prefs.save();
                cx.notify();
            }));
        div()
            .flex()
            .flex_col()
            .pt(px(12.))
            .text_size(px(13.))
            .line_height(px(17.))
            .child(self.anchor("typography", section("Typography")))
            .child(card().pt(px(10.)).child(self.terminal_typography(cx)))
            .child(self.anchor("colors", section("Colors")))
            .child(
                card()
                    .child(color_row(
                        "Improve text contrast",
                        "Adjust unreadable text against its background.",
                        colors.contrast || colors.force_palette,
                        colors.force_palette,
                        |o| o.contrast = !o.contrast,
                    ))
                    .child(color_row(
                        "Force theme palette for text",
                        "Map text colors to the nearest theme color.",
                        colors.force_palette,
                        false,
                        |o| o.force_palette = !o.force_palette,
                    ))
                    .child(color_row(
                        "Use Display P3 color space",
                        "Read theme and program colors as wide-gamut Display P3.",
                        colors.display_p3,
                        false,
                        |o| o.display_p3 = !o.display_p3,
                    )),
            )
            .child(self.anchor("cursor", section("Cursor")))
            .child(card().child(self.cursor_settings(cx)))
            .child(self.anchor("keyboard",section("Keyboard")))
            .child(card().mb(px(6.))
                .child(row("Show key sequence hints").border_b_1().border_color(theme.fg_alpha(0.12)).child(toggle("Show key sequence hints",self.prefs.show_key_sequence_hints,AppCommand::ToggleKeyHints)))
                .child(row("Option key").child(self.font_dropdown(font_ui::Menu::OptionKey,cx))))
            .child(footer("Automatic sends Alt on U.S. layouts and types special keys elsewhere. Applies to all terminals on this PC."))
            .child(self.anchor("scrolling", section("Scrolling")))
            .child(
                card()
                    .mb(px(6.))
                    .child(
                        div()
                            .flex()
                            .justify_between()
                            .items_center()
                            .h(px(36.))
                            .border_b_1()
                            .border_color(theme.fg_alpha(0.12))
                            .child(self.tr("Smooth scrolling"))
                            .child(smooth),
                    )
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .justify_between()
                            .h(px(36.))
                            .child(self.tr("Scrollback buffer"))
                            .child(self.font_dropdown(font_ui::Menu::Scrollback, cx)),
                    ),
            )
            .child(
                div()
                    .px(px(10.))
                    .text_size(px(10.))
                    .line_height(px(14.))
                    .text_color(theme.secondary)
                    .pb(px(22.))
                    .child(scroll_detail),
            )
            .child(self.anchor("resizing",section("Resizing")))
            .child(card().child(div().h(px(45.5)).flex().items_center().justify_between()
                .child(div().flex().flex_col().gap(px(4.)).child(self.tr("Smooth terminal resizing"))
                    .child(div().text_size(px(10.)).line_height(px(12.)).text_color(theme.tertiary).child(self.tr("Reflow text on the frame a pane changes size."))))
                .child(toggle("Smooth terminal resizing",self.prefs.smooth_terminal_resizing,AppCommand::ToggleSmoothResizing))))
            .child(self.anchor("selection", section("Selection")))
            .child(card().pt(px(10.)).child(self.selection_settings(cx)))
            .child(self.anchor("links",section("Links")))
            .child(card().mb(px(6.)).child(row("Links that open apps").child(self.font_dropdown(font_ui::Menu::Links,cx))))
            .child(footer("Web and mail links open directly. Other supported links launch their registered app. Any program in a terminal can print a link."))
            .child(self.anchor("path-browser",div().pl(px(10.)).h(px(26.)).flex().gap(px(8.)).items_start()
                .child(div().font_weight(FontWeight(550.)).child(self.tr("Integrated Path Browser")))
                .child(div().rounded(px(5.)).px(px(4.)).py(px(2.)).text_size(px(11.)).line_height(px(14.)).text_color(theme.secondary).font_weight(FontWeight::MEDIUM).bg(theme.fg_alpha(0.06)).child(self.prefs.shortcuts.display(AppCommand::InsertPath,"Ctrl+Alt+I")))))
            .child(card().mb(px(6.)).child(row("Show recently used paths").child(toggle("Show recently used paths",self.prefs.show_recent_paths,AppCommand::ToggleRecentPaths))))
            .child(footer("Insert Path types the path of a file or folder at the cursor. Recently used paths are shared by every window on this PC."))
            .child(self.anchor("titles",section("Titles")))
            .child(card().mb(px(6.)).child(row("Prefer generated titles").child(toggle("Prefer generated titles",self.prefs.prefer_generated_titles,AppCommand::ToggleGeneratedTitles))))
            .child(footer("Show the running program and its directory instead of titles that shells set. Titles that programs set for themselves, and names you give tabs, still appear."))
            .child(self.anchor("shell",section("Shell")))
            .child(card().mb(px(6.)).child(self.startup_field(cx)))
            .child(footer("Executable and arguments. Use quotes to group arguments. Applies to new terminals on this PC. New tabs and splits use the source terminal's working directory when available. Otherwise, they use your home folder."))
            .child(self.anchor("restore",section("Restore on Launch")))
            .child(card().mb(px(6.)).child(row("Restore sessions on launch").child(toggle("Restore sessions on launch",self.prefs.restore_sessions_on_launch,AppCommand::ToggleRestoreSessions))))
            .child(footer("When Fugue quits, it saves your windows, sessions, tabs, splits and terminal folders. At the next launch, it reconnects to sessions still running on this PC.").pb(px(4.)))
            .child(footer("If a session has ended, each terminal starts a new shell. Commands, conversations and scrollback are not replayed. Fugue also saves the layout about once a minute so it can reopen it after a crash."))
    }
}

struct PaletteEntry {
    rank: usize,
    title: &'static str,
    shortcut: &'static str,
    command: AppCommand,
}

impl PaletteEntry {
    fn new(title: &'static str, shortcut: &'static str, command: AppCommand) -> Self {
        Self {
            rank: 0,
            title,
            shortcut,
            command,
        }
    }
}

fn native_resize() -> bool {
    #[cfg(windows)]
    unsafe {
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            GetGUIThreadInfo, GUITHREADINFO, GUI_INMOVESIZE,
        };
        let mut info: GUITHREADINFO = std::mem::zeroed();
        info.cbSize = std::mem::size_of_val(&info) as u32;
        GetGUIThreadInfo(0, &mut info) != 0 && info.flags & GUI_INMOVESIZE != 0
    }
    #[cfg(not(windows))]
    {
        false
    }
}

#[cfg(windows)]
pub(crate) fn terminal_window_visible(hwnd: isize) -> bool {
    use windows_sys::Win32::UI::WindowsAndMessaging::{IsIconic, IsWindowVisible};
    unsafe { IsIconic(hwnd as _) == 0 && IsWindowVisible(hwnd as _) != 0 }
}

// A native input callback can run before the activation observer or the
// first paint after restore. Check the live window rather than the last frame.
fn workspace_active(window: &Window) -> bool {
    if !window.is_window_active() {
        return false;
    }
    #[cfg(windows)]
    return crate::app_icon::native::hwnd(window).is_some_and(terminal_window_visible);
    #[cfg(not(windows))]
    true
}

#[cfg(windows)]
impl FugueWorkspace {
    // A control and a pane action are mutually exclusive primary presses.
    // The native guard also covers the interval before GPUI processes the
    // cancellation, when a queued mouse-up could still reach a button.
    fn watch_control_press(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let Some(hwnd) = crate::app_icon::native::hwnd(w) else { return };
        let live = std::rc::Rc::new(std::cell::Cell::new(true));
        let cancelled = crate::chrome::capture_drag(hwnd, &live);
        self.control_capture = Some(live);
        cx.spawn_in(w, async move |owner, cx| {
            if cancelled.await.is_ok() {
                let _ = owner.update_in(cx, |v, _, cx| {
                    if v.control_capture.as_ref().is_some_and(|live| !live.get()) {
                        v.finish_control_capture(cx);
                    }
                });
            }
        }).detach();
    }

    fn finish_control_capture(&mut self, cx: &mut Context<Self>) {
        if self.control_capture.take().is_some_and(|live| !live.get()) {
            self.toolbar.cancel();
            // A held + transfers its original press into the menu. A key
            // takes it back, so a late cancellation must spare keyboard menus.
            if matches!(&self.overlay, ActiveOverlay::TabMenu(m) if m.press == MenuPress::Primary)
                || matches!(&self.overlay, ActiveOverlay::PaneMenu(m) if m.press == MenuPress::Primary)
            {
                self.dismiss_app_menu(true);
            }
            self.chrome_press = None;
            self.pane_drag.action = None;
            self.tips.end_lost_press();
            cx.notify();
        }
    }
}

impl Render for FugueWorkspace {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.imports.animate_alert(false, window, self.prefs.motion);
        self.reconcile_copy_shine();
        let layout = HeaderLayout::new(&self.prefs, self.activity_sidebar.mode());
        if let Some(old) = self.header_layout.replace(layout).filter(|old| *old != layout) {
            #[cfg(windows)]
            self.pane_drag.captions.invalidate();
            self.tab_input.cancel_middle();
            if self.tab_input.pending() || self.tab_drag.owns_preview() {
                self.abort_tab_gesture(window, cx);
            }
            self.toolbar.cancel();
            self.chrome_press = None;
            self.pane_drag.reset();
            self.session_headers.reset();
            // A hidden sidebar cannot keep routing keystrokes to a session
            // name or filter. A shared preference may have hidden it here.
            if old.sidebar.is_some() && layout.sidebar.is_none()
                && (self.filter_focused || matches!(self.overlay, ActiveOverlay::InlineSession { .. }))
            {
                self.complete_session_name(true);
                self.filter_focused = false;
                self.focus_navigation_target(window);
            }
            // Changes in available width do not reset scrolling or tab animations.
            if old.style != layout.style {
                self.tab_strip = Default::default();
                self.sidebar_strips.clear();
            }
        }
        if self.prefs.tab_style.is_sidebar() || !matches!(self.overlay, ActiveOverlay::None) {
            self.dismiss_activity_panel();
        }
        self.reconcile_session_press();
        self.reconcile_tab_middle();
        if self.lost_tab_source() {
            self.abort_tab_gesture(window, cx);
        }
        // A sheet can arrive between drag events. Retire the chip, drop
        // preview and pending tab switch before drawing its first frame.
        if !self.accepts_pane_header() {
            self.pane_drag.reset();
        } else if self.tips.button_held() {
            // PaneHeaderView only shows the move affordance with no buttons
            // held. Keep tracking action hover for drag-out and re-entry.
            self.pane_drag.handle = None;
        }
        self.tab_attention.begin();
        self.tab_drag.remember_window(window);
        self.tab_drag.layout_started(window, self.prefs.motion);
        self.window_active = workspace_active(window);
        if self.window_active {
            self.presented_grids.begin_frame();
        } else {
            self.presented_grids.hide();
        }
        // Windows may exit the sizing loop without another bounds event.
        if !self.prefs.smooth_terminal_resizing && self.window_active && native_resize() {
            window.request_animation_frame();
        }
        for pane in self.sessions.iter().flat_map(|s| s.panes.values()) {
            pane.prefer_generated(self.prefs.prefer_generated_titles);
        }
        self.sync_window_title(window);
        if self.menu_windows.is_empty() && matches!(self.overlay, ActiveOverlay::AppMenu(..)) {
            self.collect_menu_windows(cx);
        }
        self.validate_history();
        self.find_bars
            .retain(|id, _| self.sessions.iter().any(|s| s.panes.contains_key(id)));
        if matches!(self.overlay, ActiveOverlay::Find{pane,..} if self.pane_behind_alert().is_none_or(|p|p.id!=pane))
        {
            self.blur_find();
        }
        if !self.window_active {
            // The close popover is transient. The app-wide quit alert is modal.
            self.closing_paste = None;
            if self.close_prompt.as_ref().is_some_and(|r| r.scope != CloseScope::Quit) {
                self.close_prompt = None;
            }
            self.gesture = Default::default();
            self.tab_input = Default::default();
        }
        for tab in self
            .sessions
            .iter_mut()
            .flat_map(|session| &mut session.tabs)
        {
            tab.autobalance = self.prefs.behavior.autobalance;
        }
        let activity_anchor = self.toolbar.activity_bounds();
        let tab_preview = self.render_tab_preview(window, cx);
        #[cfg(windows)]
        if tab_preview.is_none() {
            self.tab_preview.popup.close(cx);
        }
        self.tab_preview.rows.clear();
        self.close_anchors.clear();
        #[cfg(windows)]
        self.begin_caption_frame();
        self.close_controls.clear();
        self.toolbar.begin(window.mouse_position());
        self.pane_drag.cards.clear();
        #[cfg(windows)]
        self.native_drop.clear();
        hotkey::remember(window, cx);
        self.app_icon.sync(self.prefs.app_icon, window, cx);
        desktop::sync_window(self, window, cx);
        let workspace_minimum = self.workspace_minimum(window.scale_factor(), self.prefs.sidebar_visible);
        #[cfg(windows)]
        self.size_limit.sync(workspace_minimum, window, cx);
        interface_ui::set_material(window, &mut self.interface.glass, self.prefs.glass);
        // GPUI accepts input handlers only during paint, after layout is known.
        let entity = cx.entity();
        let focus = self.focus_handle.clone();
        let ime = gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                window.handle_input(&focus, ElementInputHandler::new(bounds, entity), cx);
            },
        )
        .absolute()
        .inset_0();

        self.validate_sidebar_resize(cx);
        self.validate_divider(window, cx);
        self.validate_layer(window, cx);
        if let ActiveOverlay::EditHost(id) = self.overlay {
            if self.workspace_host.is_none() {
                self.edit_workspace_host(id, cx);
                self.ime_preedit = None;
                self.sequence = None;
                self.toolbar.cancel();
                self.chrome_press = None;
                self.tab_input.cancel_press();
                self.palette_query.blur();
                self.retain_local_drag(None);
                self.lights.reset();
                self.focus_handle.focus(window);
            }
        }
        // A quit prompt can temporarily supersede the overlay. The sheet
        // still owns its dismissal clock and input until the last frame.
        if let Some(form) = &mut self.workspace_host {
            form.animate_host_editor(window, self.prefs.motion);
            if !form.has_sheet() {
                self.workspace_host = None;
            }
        }
        if self.workspace_host.is_none() && matches!(self.overlay, ActiveOverlay::EditHost(_)) {
            self.overlay = ActiveOverlay::None;
            self.focus_navigation_target(window);
        }
        if let ActiveOverlay::Settings(page) = self.overlay {
            self.overlay = ActiveOverlay::None;
            // Reactivate a modal window without replacing its draft or route.
            let page = if self.settings_sheet_visible() { None } else { page };
            if let Some(destination) = page {
                // An external page request ends the current search. Reactivating
                // Settings without a destination keeps the field and route intact.
                if !self.search.query.is_empty() {
                    self.clear_search();
                }
                self.open_settings_page(destination);
                if destination == SettingsTab::Terminal && self.sessions.is_empty() {
                    self.search.target.set(Some("shell"));
                }
            }
            let owner = cx.entity();
            window.defer(cx, move |_, cx| {
                if let Some(handle) = owner.read(cx).settings_window {
                    if handle
                        .update(cx, |_, window, cx| {
                            window.activate_window();
                            cx.notify();
                        })
                        .is_ok()
                    {
                        return;
                    }
                }
                owner.update(cx, |this, _| {
                    if this.search.target.get().is_none() {
                        this.focus_search(false);
                    }
                });
                let result = cx.open_window(
                    server_window::options("Fugue Settings", cx),
                    |window, cx| cx.new(|cx| SettingsWindow::new(&owner, window, cx)),
                );
                match result {
                    Ok(handle) => owner.update(cx, |this, _| this.settings_window = Some(handle)),
                    Err(error) => tracing::error!("Could not open settings: {error}"),
                }
            });
        }
        let theme = self.theme();
        if !self.prefs.sidebar_visible || !self.prefs.tab_style.is_sidebar()
            || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            || self.settings_sheet_visible() || self.path_panel.is_some()
            || self.paste_prompt.is_some() || self.close_prompt.is_some() {
            self.filter_focused = false;
            self.footer.dismiss();
        }
        self.dismiss_stale_pane_menu();
        self.dismiss_stale_header_close();
        #[cfg(windows)]
        self.pane_drag.captions.route_press(
            self.filter_focused || self.footer.popup.is_some() || self.panel_open()
                || self.close_prompt.is_some()
                || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }),
        );
        self.sync_terminal_target(window, cx);
        let viewport = self.focused_pane()
            .and_then(|pane| self.pane_metrics.get(&pane.id))
            .and_then(|metrics| metrics.lock().ok().map(|m| *m));
        if self.terminal_focus.sync_view_blink(
            &mut self.blink,
            if self.ime_preedit.is_none() { self.prefs.blink_ms } else { 0 },
            std::time::Instant::now(),
            viewport,
        ) {
            window.request_animation_frame();
        }
        if self.window_active && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. }) {
            self.mark_visible_activity();
        }
        let above = self.prefs.tab_style == TabStyle::Above;
        let compact = self.prefs.pane_style == PaneStyle::Compact;
        let sidebar_on_left = self.prefs.tab_style == TabStyle::Left;
        let target = if !above && self.prefs.sidebar_visible {
            1.
        } else {
            0.
        };
        let mut sidebar_alpha = 1.;
        self.sidebar_fraction = target;
        if let Some((start, from)) = self.sidebar_motion {
            let elapsed = start.elapsed().as_secs_f32();
            #[cfg(all(windows, feature="visual-tests"))]
            let elapsed = self.footer.elapsed.unwrap_or(elapsed);
            let motion = if above || crate::config::reduce_motion() {
                Motion::Off
            } else {
                self.prefs.motion
            };
            if let Some(fraction) = sidebar_resize::moving_fraction(motion, from, target, elapsed) {
                if !self.prefs.sidebar_visible {
                    sidebar_alpha = 1. - sidebar_activity::curve(elapsed / 0.15, 0., 0., 0.58, 1.);
                }
                self.sidebar_fraction = fraction;
                window.request_animation_frame();
            } else {
                self.sidebar_motion = None;
            }
        }
        let canvas = self.floating_canvas(window);
        self.pane_drag.canvas = Some(canvas);
        self.pane_drag.space = Some(pane_actions::Space::tiled(
            canvas,
            self.prefs.pane_style.gap_px(),
            window.scale_factor(),
            &self.prefs,
        ));
        let sidebar_width = self.prefs.sidebar_width * self.sidebar_fraction.max(0.);
        let show_sidebar = sidebar_width > 0.5;
        let pad = self.prefs.pane_style.gap_px();
        let (light_x, light_y) = crate::chrome::light_origin(above, compact);
        let sidebar = |this: &mut Self, window: &Window, cx: &mut Context<Self>| {
            div()
                .w(px(sidebar_width))
                .h_full()
                .flex_shrink_0()
                .overflow_hidden()
                .flex()
                .when(!sidebar_on_left, |d| d.justify_end())
                .relative()
                .opacity(sidebar_alpha)
                .child(this.render_sidebar(window, sidebar_alpha, cx))
                .when(!this.prefs.sidebar_visible, |d| d.child(div().absolute().inset_0().occlude()))
        };

        if let Some(lift) = self.float_motion {
            if self.prefs.motion == Motion::Off
                || crate::config::reduce_motion()
                || (self.held_floating_motion().is_none()
                    && self.pane_motion.now().saturating_duration_since(lift.start).as_secs_f32() >= 0.6)
            {
                self.float_motion = None;
            } else {
                window.request_animation_frame();
            }
        }
        let canvas_tab = self.active_session().and_then(|s| s.active_tab()).map(|tab| tab.id);
        self.pane_border
            .begin(&self.prefs, &theme, self.window_active, canvas_tab);
        self.validate_restore_press();
        // Render active tab's split layout
        self.guides.retain(|id, _| self.sessions.iter().any(|s| s.tabs.iter().any(|tab| tab.id == *id)));
        let active_guide = self.guide_tab();
        for (id, guide) in &self.guides {
            if Some(*id) != active_guide || !matches!(self.overlay, ActiveOverlay::None) {
                guide.buttons.cancel();
            }
            if Some(*id) != active_guide || guide.page != onboarding::Page::Appearance
                || !self.window_active || self.destination_blocked() || !matches!(self.overlay, ActiveOverlay::None)
            {
                guide.themes.borrow_mut().cancel_scroll();
            }
        }
        self.track_guide_permissions(cx);
        self.track_guide_skill(cx);
        if self.guide_tab().is_some() || self.active_session().and_then(|s| s.active_tab()).is_none() {
            self.pane_motion.begin(None, &[], Motion::Off, self.prefs.glass);
        }
        let canvas_body = if let Some(id) = self.guide_tab() {
            self.render_onboarding(id, !above && !(show_sidebar && sidebar_on_left), window, cx)
        } else if let Some(sess) = self.active_session() {
            if let Some(tab) = sess.active_tab() {
                let focused = tab.zoomed_pane.unwrap_or(tab.focused_pane);
                let zoomed = tab.zoomed_pane;
                let floating_zoom = zoomed.is_some_and(|id| tab.layer_index(id).is_some());
                let layout = tab.layout.clone();
                let tiled_mode = if floating_zoom {
                    pane_motion::Mode::Sibling
                } else if zoomed.is_some() {
                    pane_motion::Mode::Zoomed
                } else {
                    pane_motion::Mode::Normal
                };
                let layers = tab.floating.clone();
                let panes = sess.panes.clone();
                self.pane_motion.begin(Some(tab.id), &layers, self.prefs.motion, self.prefs.glass);
                let base = self.present_panes(
                    None,
                    tiled_mode,
                    &layout,
                    pane_actions::Space::tiled(
                        self.floating_canvas(window),
                        self.prefs.pane_style.gap_px(),
                        window.scale_factor(),
                        &self.prefs,
                    ),
                    focused,
                    &panes,
                    !above && !(show_sidebar && sidebar_on_left),
                    window,
                    cx,
                );
                self.render_layers(base, &layers, focused, zoomed, &panes, window, cx)
            } else {
                div().size_full().into_any_element()
            }
        } else {
            div().size_full().into_any_element()
        };

        // Header text must not set the intrinsic minimum of the whole split
        // canvas. In particular two long working directories can exceed the
        // window width even when both pane titles fit independently.
        let workspace_pane_area = div()
            // Compact pane edges extend one point past each side of the canvas.
            .when(compact && show_sidebar, |d| d.mx(px(-1.)))
            .flex_1()
            .min_w_0()
            .h_full()
            .when(!self.prefs.glass, |d| d.bg(theme.window_surface))
            .flex()
            .flex_col()
            .when(above, |d| d.child(self.render_top_strip(window, cx)))
            .when(!above, |d| {
                d.child(
                    div()
                        .h(px(pad))
                        .flex_shrink_0()
                        .w_full()
                        .map(crate::chrome::draggable),
                )
            })
            .child(
                div()
                    .flex_1()
                    .size_full()
                    .pl(px(if sidebar_on_left && show_sidebar {
                        0.
                    } else {
                        pad
                    }))
                    .pr(px(if !sidebar_on_left && show_sidebar {
                        0.
                    } else {
                        pad
                    }))
                    .pb(px(pad))
                    .overflow_hidden()
                    .child(canvas_body),
            );

        let cursor_layer = self.cursor_effect().and_then(|effect| {
            let session = self.active_session()?;
            let tab = session.active_tab()?;
            Some(self.cursor_overlay.layer(effect, session.id, tab.id, tab.zoomed_pane,
                |id| session.panes.contains_key(&id)))
        });
        if cursor_layer.is_none() {
            self.cursor_overlay.reset();
        }
        let main_row = div()
            .size_full()
            .flex()
            .flex_row()
            .when(show_sidebar && sidebar_on_left, |d| {
                d.child(sidebar(self, window, cx))
            })
            .child(workspace_pane_area)
            .when(show_sidebar && !sidebar_on_left, |d| {
                d.child(sidebar(self, window, cx))
            });

        let next_caret = if self.window_active && !self.imports.alert(false) && self.text_query().is_some()
            && (!self.panel_open() || self.activity_filter_active())
        {
            self.input_line().caret_phase().1
        } else {
            None
        };
        self.palette_blink.schedule(next_caret, cx);
        self.update_choices(cx);
        if self.palette_mouse.is_none()
            || !matches!(
                self.overlay,
                ActiveOverlay::CommandPalette { .. }
                    | ActiveOverlay::SessionSwitcher { .. }
                    | ActiveOverlay::Hosts(_)
                    | ActiveOverlay::Value { .. }
                    | ActiveOverlay::Choices(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Relay(_)
            )
        {
            self.palette_mouse = Some(window.mouse_position());
        }
        if !matches!(
            self.overlay,
            ActiveOverlay::None
                | ActiveOverlay::CommandPalette { .. }
                | ActiveOverlay::SessionSwitcher { .. }
                | ActiveOverlay::Hosts(_)
                | ActiveOverlay::Value { .. }
                | ActiveOverlay::Choices(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Relay(_)
        ) {
            self.palette_transition = Default::default();
        }
        let overlay_el: Option<gpui::AnyElement> = match &self.overlay {
            ActiveOverlay::PaneMenu(_) | ActiveOverlay::TabMenu(_) | ActiveOverlay::Find { .. } => None,
            ActiveOverlay::Relay(_) | ActiveOverlay::Shortcuts | ActiveOverlay::Choices(_)
            | ActiveOverlay::Value { .. }
            | ActiveOverlay::None
            | ActiveOverlay::CommandPalette { .. }
            | ActiveOverlay::SessionSwitcher { .. }
            | ActiveOverlay::Hosts(_) => self.palette_frame(window, cx),
            ActiveOverlay::AppMenu(cat, row) => Some(
                self.render_app_menu_overlay(*cat, *row, window, cx)
                    .into_any_element(),
            ),
            ActiveOverlay::Settings(_) | ActiveOverlay::EditHost(_) | ActiveOverlay::InlineSession { .. } => None,
        };

        let overlay_el = self.context_menu_frame(window, cx).or(overlay_el);
        let dim = self.palette_transition.backdrop();
        if dim == 0. {
            self.palette_material.clear(window);
        }
        let mut reveal = 1.;
        if let Some(time) = self.content_reveal_started {
            let elapsed = time.elapsed().as_secs_f32();
            if elapsed < tearoff::REVEAL_DURATION && self.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
                reveal = tearoff::reveal_progress(elapsed);
                window.request_animation_frame();
            } else {
                self.content_reveal_started = None;
            }
        }
        // A control that occludes the workspace (for example the session
        // switcher button) still belongs to this window's input stream.
        let capture_press = cx.listener(|v, e: &MouseDownEvent, w, cx| {
            if e.button == MouseButton::Left {
                if v.tab_drag.pressed() {
                    v.abort_tab_gesture(w, cx);
                }
                v.chrome_press = None;
                #[cfg(windows)]
                { v.control_capture = None; }
                if v.toolbar.interrupt_press() {
                    cx.notify();
                }
                if v.pane_drag.action.take().is_some() {
                    cx.notify();
                }
            }
            let dismissed = v.tips.interrupt(Some(e.button));
            let cancelled = v.tab_preview.workspace_press(e.button, e.position);
            if v.tab_input.mouse(e.button) || dismissed || cancelled || v.pane_drag.handle.is_some() {
                cx.notify();
            }
        });
        // An active pane drag must keep tracking when the pointer crosses
        // the occluding tab strip or a moving pane. Install this even before
        // mouse-down so a fast first move cannot escape the original handle.
        let track_handle = cx.listener(|v, e: &MouseMoveEvent, w, cx| {
            // Track through occluding controls as well as the strip itself.
            if v.toolbar.motion(e.position) {
                cx.notify();
            }
            if v.tab_input.capture_lost() {
                v.abort_tab_gesture(w, cx);
            }
            // GPUI's on_drag fires after only two points. Keep the pending
            // down until TabReorderController's full threshold is crossed.
            if e.pressed_button == Some(MouseButton::Left)
                && v.tab_input.hold_move(e.position - v.tab_press.get())
            {
                cx.stop_propagation();
                return;
            }
            if e.pressed_button.is_none() && v.tips.end_lost_press() {
                cx.notify();
            }
            // Selection can cross the clear button, sidebar rows or an open
            // Find bar. Keep the original text field in charge of the drag.
            if let Some((line, text)) = v.dragging_workspace_field() {
                if line.drag(text, e) {
                    cx.notify();
                }
                if e.pressed_button == Some(MouseButton::Left) {
                    cx.stop_propagation();
                    return;
                }
            }
            // Track the lifted group across occluding rows and outside the
            // sidebar. A button press still bubbles for hover and re-entry.
            if v.session_headers.pointer_move(e) {
                cx.notify();
                if v.session_headers.moving() {
                    cx.stop_propagation();
                    return;
                }
            }
            if v.handle_motion(e, w, cx) {
                cx.stop_propagation();
            }
        });
        // Rows consume their own releases first. Finish any remaining press
        // even over a separator, outside the window, or before the first
        // menu frame has installed its hitboxes.
        let finish_menu_press = cx.listener(|v, e: &MouseUpEvent, _, _| {
            let press = match &mut v.overlay {
                ActiveOverlay::PaneMenu(menu) => &mut menu.press,
                ActiveOverlay::TabMenu(menu) => &mut menu.press,
                _ => return,
            };
            press.finish(e.button);
        });
        let finish_handle = cx.listener(|v, e: &MouseUpEvent, w, cx| {
            #[cfg(windows)]
            v.finish_control_capture(cx);
            if v.tab_input.capture_lost() {
                v.abort_tab_gesture(w, cx);
            }
            if v.tab_input.pending() {
                // Reconcile the row under the released pointer, even when
                // the click selected the already-active tab.
                cx.notify();
            }
            v.tab_input.release();
            if let Some((line, text)) = v.dragging_workspace_field() {
                // The release may be the only event at this endpoint.
                if line.drag_to(text, e.position) {
                    cx.notify();
                }
                line.release();
                cx.stop_propagation();
                return;
            }
            if v.pane_drag.pressed() {
                v.release_handle(e.position, w, cx);
                cx.stop_propagation();
            }
        });
        div()
            .id("fugue-root")
            .opacity(reveal)
            .on_drag_move(cx.listener(|v, e:&gpui::DragMoveEvent<TabDrag>,_,cx| {
                v.update_tab_drag(e.event.position,cx);
            }))
            .on_drop(
                cx.listener(|this, _: &TabDrag, window, cx| this.drop_tab(window, cx)),
            )
            .size_full()
            .relative()
            .bg(theme.window_surface)
            .text_color(theme.foreground)
            .track_focus(&self.focus_handle)
            .child(gpui::canvas(
                |_, _, _| (),
                move |_, _, w, _| {
                    w.on_mouse_event(move |e: &MouseDownEvent, phase, w, cx| {
                        if phase.capture() {
                            capture_press(e, w, cx);
                        }
                    });
                    w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                        if phase.capture() {
                            track_handle(e, w, cx);
                        }
                    });
                    w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                        if phase.capture() && e.button == MouseButton::Left {
                            finish_handle(e, w, cx);
                        } else if phase.bubble() {
                            finish_menu_press(e, w, cx);
                        }
                    });
                },
            ).absolute().inset_0())
            .capture_key_down(cx.listener(|v, e: &KeyDownEvent, _, cx| {
                let dismissed = v.tips.interrupt(None) | v.tab_preview.interrupt_strip();
                let canceled = v.cancel_switcher_press() | v.palette_transition.cancel_press();
                if v.tab_input.key(&e.keystroke) || dismissed || canceled {cx.notify();}
            }))
            .on_modifiers_changed(cx.listener(|this, ev: &gpui::ModifiersChangedEvent, w, cx| {
                this.lights.tiles.modifiers(ev.modifiers.alt, w, cx);
                if this.tab_input.modifiers(ev.modifiers, std::time::Instant::now())
                    || this.terminal_motion_allowed()
                    || this.lights.hovered()
                    || matches!(this.overlay, ActiveOverlay::AppMenu(AppMenuCategory::File, _))
                {
                    cx.notify();
                }
            }))
            .on_key_up(cx.listener(Self::terminal_key_up))
            .on_key_down(cx.listener(|this, ev: &KeyDownEvent, window, cx| {
                #[cfg(windows)]
                crate::terminal::ime::finish_if_ended(this, window, cx);
                // The pointer can return to green while the IME still owns navigation.
                if this.blocks_window_controls(window.is_fullscreen()) {
                    this.lights.reset();
                } else if this.lights.tiles.showing() && this.marked_text_range(window, cx).is_some() {
                    this.lights.interrupt_for_input(window);
                } else if this.lights.key(ev, window, cx) {
                    return;
                }
                // A keystroke handled here must not be inserted a second time by the IME.
                let terminal = !this.filter_focused && matches!(this.overlay, ActiveOverlay::None);
                this.handle_key_down(ev, window, cx);
                if terminal {
                    return;
                }
                if ev.keystroke.key_char.is_some()
                    || matches!(
                        ev.keystroke.key.as_str(),
                        "tab" | "enter" | "escape" | "backspace" | "up" | "down"
                    )
                {
                    cx.stop_propagation();
                }
            }))
            .on_mouse_move(cx.listener(Self::workspace_pointer_move))
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(|this, ev: &MouseUpEvent, w, cx| {
                    if this.workspace_host.is_some() { return; }
                    if this.pane_drag.action.take().is_some() {
                        cx.notify();
                    }
                    if this.chrome_press.take().is_some_and(ChromeControl::shows_press) {
                        cx.notify();
                    }
                    this.footer.line.release();
                    this.release_session(ev.position, w, cx);
                    this.release_toolbar(ev.position, w, cx);
                    this.end_selection(ev, cx);
                    this.finish_history_drag(ev.position, cx);
                    this.finish_resize(ev, w, cx);
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(|this, ev: &MouseUpEvent, w, cx| {
                    if this.workspace_host.is_some() { return; }
                    // GPUI also invokes mouse_up_out during capture when
                    // an occluding child is the actual target. Allow its
                    // bubble handler to finish the press before cancelling.
                    if this.chrome_press.is_some() || this.pane_drag.action.is_some() {
                        let owner = cx.weak_entity();
                        cx.defer(move |cx| {
                            let _ = owner.update(cx, |v, cx| {
                                if v.pane_drag.action.take().is_some() {
                                    cx.notify();
                                }
                                if v.chrome_press.take().is_some_and(ChromeControl::shows_press) {
                                    cx.notify();
                                }
                            });
                        });
                    }
                    // This listener can run before the child canvas checks
                    // capture loss. Don't deliver a stale drop to another HWND.
                    if this.tab_input.capture_lost() {
                        this.abort_tab_gesture(w, cx);
                        this.tab_input.release();
                        return;
                    }
                    // A captured pointer can be released over a different HWND.
                    if this.tab_drag.pressed() && cx.has_active_drag() {
                        this.update_tab_drag(ev.position,cx);
                        this.commit_tab_drag(w,cx);
                        return;
                    }
                    this.footer.line.release();
                    this.release_session(ev.position, w, cx);
                    this.release_toolbar(ev.position, w, cx);
                    this.end_selection(ev, cx);
                    this.finish_history_drag(ev.position, cx);
                    this.finish_resize(ev, w, cx);
                }),
            )
            .on_mouse_up(
                MouseButton::Middle,
                cx.listener(|v, e: &MouseUpEvent, w, cx| v.tab_middle_up(e,w,cx)),
            )
            .on_mouse_up_out(
                MouseButton::Middle,
                cx.listener(|v, e: &MouseUpEvent, w, cx| v.tab_middle_up(e,w,cx)),
            )
            .on_mouse_up(
                MouseButton::Right,
                cx.listener(Self::aux_up),
            )
            .on_mouse_up_out(
                MouseButton::Right,
                cx.listener(Self::aux_up),
            )
            .child(ime)
            .child(main_row)
            .children(cursor_layer)
            .when_some(sidebar_resize::handle(self.prefs.sidebar_width, sidebar_width)
                .filter(|_| show_sidebar && self.prefs.sidebar_visible), |d, (edge, width)| {
                d.child(
                    div()
                        .absolute()
                        .top_0()
                        .h_full()
                        .w(px(width))
                        .when(sidebar_on_left, |d| d.left(px(edge)))
                        .when(!sidebar_on_left, |d| d.right(px(edge)))
                        .cursor(gpui::CursorStyle::ResizeColumn)
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|this, _: &MouseDownEvent, _, cx| {
                                cx.stop_propagation();
                                this.begin_sidebar_resize(cx);
                            }),
                        ),
                )
            })
            // WorkspaceView dims the workspace, leaving window controls
            // above the dimmer and the actual panel above both.
            .when(dim > 0., |d| d.child(div().absolute().inset_0().bg(hsla(0., 0., 0., dim))))
            .when(!above, |d| d.child(self.sidebar_toggle(sidebar_on_left, compact, cx)))
            .children(self.lights.mount(
                window,
                (light_x, light_y),
                if self.blocks_window_controls(window.is_fullscreen()) {
                    crate::chrome::WindowControls::StandardSheetParent
                } else {
                    crate::chrome::WindowControls::Standard
                },
                self.prefs.motion,
                &theme,
                cx.listener(|this, _, window, cx| {
                    this.execute_command(AppCommand::CloseWindow, window, cx);
                }),
            ))
            .children(self.tab_drag.overlay(window))
            .children(self.retiring_tab.as_ref().map(tearoff::Retiring::overlay))
            .children(self.render_activity(activity_anchor, window, cx))
            .when_some(self.resize_cursor(), |d, cursor| {
                d.child(div().absolute().inset_0().occlude().cursor(cursor)
                    .on_mouse_move(cx.listener(Self::workspace_pointer_move))
                    .on_mouse_up(MouseButton::Left, cx.listener(|v, e: &MouseUpEvent, w, cx| {
                        v.finish_resize(e, w, cx);
                        cx.stop_propagation();
                    })))
            })
            .children(tab_preview)
            .children(self.footer_popover(window, cx))
            .children(self.drag_overlay(window, cx))
            .children(self.sequence_hint(window, cx))
            .children(self.workspace_notice(window, cx))
            .children(overlay_el)
            .children(self.lights.tiles.popup(
                window,
                (light_x, light_y),
                workspace_minimum,
                self.prefs.language,
                self.prefs.motion,
                theme,
            ))
            .children(self.workspace_host_sheet(cx))
            .children(self.render_paste_prompt(window, cx))
            .children(self.render_close_prompt(window, cx))
            .children(self.import_alert(false,cx))
            .child(self.tips.layer(window, theme, self.tip_scope(), cx))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
#[path = "visual_tests.rs"]
mod visual_tests;

struct SettingsWindow {
    standalone: Option<gpui::Entity<FugueWorkspace>>,
    agents_parent: Option<gpui::WindowHandle<deck::Agents>>,
    native_title: String,
    blink: settings_line::CaretTimer,
    app_icon: crate::app_icon::WindowIcon,
    glass: bool,
    ime_preedit: Option<(SettingsTab, String)>,
    attached_alert_visible: bool,
    keys: settings_input::WindowKeys,
    owner: gpui::WeakEntity<FugueWorkspace>,
    focus: FocusHandle,
    lights: TrafficLights,
}

impl SettingsWindow {
    fn release_controls(&mut self, e: &MouseUpEvent, _: &mut Window, cx: &mut Context<Self>) {
        let _ = self.owner.update(cx, |owner, cx| {
            if owner.imports.alert(true) || owner.shortcut_alert_visible()
                || owner.themes.menu_visible() || owner.settings_editor.menu_visible() { return; }
            if owner.release_task_menu(e.position, cx) {
                return;
            }
            // A popup occludes the root, so GPUI delivers the root's
            // mouse-up-out in capture, before the option's bubble handler.
            // Let that handler consume the press before cancelling an
            // outside release (including releases over a separator).
            if owner.interface.tracking.pressed() {
                let view = cx.weak_entity();
                let point = e.position;
                cx.defer(move |cx| {
                    let _ = view.update(cx, |owner, cx| {
                        if owner.interface.tracking.release(point) {
                            owner.interface.menu = None;
                            owner.font_ui.menu = None;
                            cx.notify();
                        }
                    });
                });
            }
            if owner.themes.color_drag(e.position, true) {
                cx.notify();
            }
            owner.track_slider(e.position.x);
            let slider_released = owner.interface.release_slider();
            if owner.font_ui.release_step() || slider_released {
                cx.notify();
            }
            if owner.settings_split.finish(e.position.x.into()) {
                cx.notify();
            }
            owner.services.release_oauth_text();
            owner.services.release_owner_text();
            owner.release_web_text();
            owner.services.release_local_text();
            owner.services.release_host_text();
            if let Some((line, value, _)) = owner.active_settings_line() {
                // A sheet occludes the root, so mouse-up-out can arrive here
                // before the field sees its up. Windows may have coalesced
                // the last move. Commit its position before clearing the drag.
                if line.drag_to(value, e.position) {
                    cx.notify();
                }
                line.release();
            }
        });
    }

    fn new(
        owner: &gpui::Entity<FugueWorkspace>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus = cx.focus_handle();
        focus.focus(window);
        #[cfg(windows)]
        {
            let _ = crate::terminal::ime::install(window);
            let model = owner.downgrade();
            window.on_window_should_close(cx, move |window, cx| {
                // Alt+F4 and the taskbar bypass the GPUI key handlers.
                if !model.upgrade().is_some_and(|owner| owner.read(cx).settings_sheet_visible()) {
                    close_native(window, cx);
                }
                false
            });
        }
        cx.observe(owner, |_, _, cx| cx.notify()).detach();
        cx.on_release(|this, cx| {
            let _ = this.owner.update(cx, |owner, _| {
                // History and the query belong to the workspace, not this HWND.
                owner.search.blur();
                owner.search.reset_scroll();
                owner.finish_number();
                owner.settings_editor = Default::default();
                owner.settings_pressed = None;
                owner.settings_category_press = None;
                owner.switches = Default::default();
                owner.settings_split = Default::default();
                owner.developer = Default::default();
                let connected = owner.local_server.as_ref().is_some_and(|c| c.is_connected());
                owner.services.close_window(connected);
                owner.font_ui = Default::default();
                owner.interface.release_slider();
                owner.interface.menu = None;
                owner.interface.tracking = Default::default();
                owner.themes = Default::default();
                owner.settings_window = None;
                owner.imports.close_settings();
            });
        })
        .detach();
        cx.observe_window_activation(window, |this, win, cx| {
            this.blink.stop();
            this.keys.cancel();
            if win.is_window_active() {
                let _ = this.owner.update(cx, |owner, _| {
                    if let Some((line, _, _)) = owner.active_settings_line() {
                        line.restart_blink();
                    }
                });
            } else {
                #[cfg(windows)]
                this.cancel_replaced_preedit(win, cx);
                this.ime_preedit = None;
                let _ = this.owner.update(cx, |owner, cx| {
                    owner.invalidate_settings_return();
                    owner.switches.pressed.cancel();
                    owner.settings_pressed = None;
                    owner.settings_category_press = None;
                    owner.interface.menu = None;
                    owner.font_ui.menu = None;
                    owner.interface.tracking = Default::default();
                    owner.interface.release_slider();
                    owner.font_ui.release_step();
                    owner.finish_number();
                    owner.settings_split.release();
                    owner.settings_editor.cancel();
                    owner.services.deactivate();
                    owner.themes.cancel_menu();
                    owner.themes.interrupt_color_drag();
                    if let Some((line, _, _)) = owner.themes.active_line() {
                        line.blur();
                    }
                    owner.search.cancel_press();
                    owner.search.line.blur();
                    owner.settings_editor.line.blur();
                    cx.notify();
                });
            }
            this.lights.reset();
            cx.notify();
        })
        .detach();
        let handle = window.window_handle();
        cx.observe_release(owner, move |_, _, cx| {
            let _ = handle.update(cx, |_, window, cx| close_native(window, cx));
        })
        .detach();
        Self {
            app_icon: Default::default(),
            blink: Default::default(),
            native_title: String::new(),
            glass: false,
            owner: owner.downgrade(),
            standalone: None,
            agents_parent: None,
            ime_preedit: None,
            attached_alert_visible: false,
            keys: Default::default(),
            focus,
            lights: Default::default(),
        }
    }
}

impl Render for SettingsWindow {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        hotkey::remember(window, cx);
        let Some(owner) = self.owner.upgrade() else {
            return div();
        };
        self.app_icon
            .sync(owner.read(cx).prefs.app_icon, window, cx);
        let (body, service_sheet, next_caret) = owner.update(cx, |owner, cx| {
            owner.imports.animate_alert(true, window, owner.prefs.motion);
            owner.prepare_shortcut_menu(window, cx);
            owner.animate_shortcut_alert(window);
            self.sync_attached_alert(owner);
            let title = server_window::caption(owner, self.agents_parent.is_some());
            if title != self.native_title {
                window.set_window_title(&title);
                self.native_title = title;
            }
            owner.search.sync_catalog(owner.prefs.language, owner.settings_page, &owner.prefs.shortcuts);
            if owner.settings_page.server_page() && owner.services.unavailable() {
                // The offline view replaces the detail scroll contents. Queue
                // the current section before the replacement page is read.
                let page = owner.settings_page;
                let editing = owner.services.restoring_editor();
                owner.search.restore_server_target(page, editing);
            }
            owner.load_settings_if_needed(cx);
            owner.services.animate(window, owner.prefs.motion, cx);
            owner
                .interface
                .animate(window, owner.prefs.motion, owner.settings_page, owner.font_ui.picker_open());
            owner
                .switches
                .begin(window, owner.settings_page, owner.prefs.motion);
            interface_ui::set_material(window, &mut self.glass, owner.prefs.glass);
            owner
                .developer
                .prepare(owner.settings_page, owner.local_server.is_some());
            owner.settings_split.layout(window);
            owner.prepare_themes(window, cx);
            if owner.imports.prompt_pending {
                owner.import_theme(cx);
            }
            let body = owner.settings_body(window, cx);
            // Sheets sit above the traffic lights and title bar hit regions.
            let sheet = match owner.settings_page {
                SettingsTab::Themes => owner.theme_popover(cx),
                SettingsTab::Shortcuts => owner.shortcut_alert(cx).or_else(|| owner.shortcut_popover()),
                _ if owner.services.unavailable() => None,
                SettingsTab::Integrations => owner.routing_sheet(cx).or_else(|| owner.task_popup(cx)),
                SettingsTab::AgentCommands => owner.command_sheet(cx),
                SettingsTab::Schedules => owner.task_sheet(cx),
                SettingsTab::RemoteHosts => owner.host_sheet(cx),
                _ => None,
            };
            owner.switches.animate(window);
            // Loading a page or closing a sheet can change the active field
            // during this render. Use the editor that is actually visible.
            let next_caret = if workspace_active(window) && !self.attached_alert_visible
                && !owner.themes.menu_visible() && !owner.settings_editor.menu_visible() {
                owner.active_settings_line().and_then(|(line, _, _)| line.caret_phase().1)
            } else {
                None
            };
            (body, sheet, next_caret)
        });
        #[cfg(windows)]
        self.cancel_replaced_preedit(window, cx);
        self.blink.schedule(next_caret, cx);
        let theme = owner.read(cx).theme();
        let modal = owner.read(cx).settings_sheet_visible();
        if modal || owner.read(cx).themes.menu_visible() || owner.read(cx).settings_editor.menu_visible() {
            self.lights.reset();
        }
        let entity = cx.entity();
        let focus = self.focus.clone();
        let sliders = (owner.read(cx).settings_page == SettingsTab::Interface)
            .then(|| owner.downgrade());
        let ime = gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                // Follow the initiating slider even when the pointer moves
                // vertically off the track or across another control.
                if let Some(sliders) = sliders {
                    window.on_mouse_event(move |e: &MouseMoveEvent, phase, _, cx| {
                        if !phase.capture() {
                            return;
                        }
                        let _ = sliders.update(cx, |owner, cx| {
                            if owner.imports.alert(true) { return; }
                            let changed = if e.pressed_button == Some(MouseButton::Left) {
                                owner.track_slider(e.position.x)
                            } else {
                                owner.interface.release_slider()
                            };
                            if changed {
                                cx.notify();
                            }
                        });
                    });
                }
                window.handle_input(&focus, ElementInputHandler::new(bounds, entity), cx);
            },
        )
        .absolute()
        .inset_0();
        div()
            .relative()
            .size_full()
            .track_focus(&self.focus)
            .on_modifiers_changed(cx.listener(|this, e: &gpui::ModifiersChangedEvent, w, cx| {
                this.lights.tiles.modifiers(e.modifiers.alt, w, cx);
                if this.lights.hovered() {
                    cx.notify();
                }
            }))
            .child(ime)
            .child(body)
            .child(crate::chrome::settings_highlight(theme.dark))
            .capture_any_mouse_down(cx.listener(|this, _, _, _| this.keys.cancel()))
            .on_mouse_move(cx.listener(|this, e: &MouseMoveEvent, _, cx| {
                let _ = this.owner.update(cx, |owner, cx| {
                    if owner.imports.alert(true) || owner.shortcut_alert_visible() { return; }
                    if owner.font_ui.track_step(e) {
                        cx.notify();
                    }
                    if e.pressed_button != Some(MouseButton::Left) {
                        return;
                    }
                    owner.interface.tracking.track(e.position);
                    if owner.themes.color_drag(e.position, false)
                        || owner.settings_split.drag(e.position.x.into())
                        || owner.services.drag_oauth_text(e)
                        || owner.services.drag_owner_text(e)
                        || owner.drag_web_text(e)
                        || owner.services.drag_local_text(e)
                        || owner.services.drag_host_text(e)
                    {
                        cx.notify();
                        return;
                    }
                    if let Some((line, s, _)) = owner.active_settings_line() {
                        if line.drag(s, e) {
                            cx.notify();
                        }
                    }
                });
            }))
            .on_mouse_up(MouseButton::Left, cx.listener(Self::release_controls))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::release_controls))
            .on_key_down(cx.listener(|this, ev: &KeyDownEvent, window, cx| {
                #[cfg(windows)]
                {
                    crate::terminal::ime::finish_if_ended(this, window, cx);
                    this.cancel_replaced_preedit(window, cx);
                }
                if this.lights.tiles.showing() && this.marked_text_range(window, cx).is_some() {
                    this.lights.interrupt_for_input(window);
                } else if this.lights.key(ev, window, cx) {
                    return;
                }
                let key = &ev.keystroke;
                let _ = this.owner.update(cx, |owner, cx| {
                    if this.keys.dispatch(owner, ev, this.ime_preedit.is_some(), window, cx) {
                        cx.stop_propagation();
                        cx.notify();
                        return;
                    }
                    if owner.import_key(true, ev, cx) { return; }
                    if owner.shortcut_alert_key(ev, cx) { return; }
                    if owner.settings_page == SettingsTab::Shortcuts && owner.settings_editor.busy() {
                        owner.shortcut_key(ev, false, cx);
                        return;
                    }
                    if owner.font_key(key, window, cx)
                        || owner.interface_key(key, cx)
                        || owner.theme_key(key, cx)
                        || owner.server_key(key, cx)
                    {
                        cx.stop_propagation();
                        return;
                    }
                    if owner.settings_sheet_visible() {
                        cx.stop_propagation();
                        return;
                    }
                    let editor = &mut owner.settings_editor;
                    if owner.settings_page == SettingsTab::Shortcuts
                        && editor.focused
                        && !editor.busy()
                    {
                        if let Some(changed) = editor.line.key(&mut editor.filter, key, false, cx) {
                            if changed {
                                editor.reset_selection();
                            }
                            cx.notify();
                            cx.stop_propagation();
                            return;
                        }
                    }
                    if owner.settings_page == SettingsTab::Shortcuts
                        && editor.focused
                        && !key.modifiers.alt
                        && (!key.modifiers.control || key.key == "v")
                    {
                        owner.shortcut_key(ev, false, cx);
                        cx.stop_propagation();
                        return;
                    }
                    if owner.search.server_only && key.modifiers == gpui::Modifiers::control() && key.key == "w" {
                        cx.stop_propagation();
                        close_native(window, cx);
                        return;
                    }
                    if owner.search_key(key, cx) {
                        cx.stop_propagation();
                    } else if key.key == "escape" {
                        close_native(window, cx);
                    } else {
                        return;
                    }
                    cx.notify();
                });
            }))
            .children(self.lights.mount(
                window,
                (19., 19.),
                if modal {
                    crate::chrome::WindowControls::SheetParent
                } else {
                    crate::chrome::WindowControls::Settings
                },
                owner.read(cx).prefs.motion,
                &theme,
                |_, window, cx| close_native(window, cx),
            ))
            .children(self.lights.tiles.popup(
                window,
                (19., 19.),
                settings_split::MIN_FRAME,
                owner.read(cx).prefs.language,
                owner.read(cx).prefs.motion,
                theme,
            ))
            .children(service_sheet)
            .children(owner.update(cx,|v,cx|v.import_alert(true,cx)))
    }
}

fn forward_events(
    host: Option<Uuid>,
    mut events: tokio::sync::mpsc::UnboundedReceiver<ClientNotification>,
    tx: mpsc::Sender<AsyncEvent>,
    source: std::sync::Weak<FugueClient>,
) {
    crate::remote::runtime().spawn(async move {
        while let Some(note) = events.recv().await {
            match note {
                ClientNotification::Disconnected(reason) => {
                    if let Some(host_id) = host {
                        let _ = tx.send(AsyncEvent::RemoteDisconnected { source, host_id, reason });
                    }
                    break;
                }
                ClientNotification::Event(event) if host.is_none() && event.event == "settings.changed" => {
                    if let Some(area) = event.payload["area"].as_str() {
                        if tx.send(AsyncEvent::SettingsChanged(area.into())).is_err() { break; }
                    }
                }
                ClientNotification::Event(event)
                    if host.is_none() && event.event == "remote_hosts.changed" =>
                {
                    if tx.send(AsyncEvent::RegistryChanged).is_err() {
                        break;
                    }
                }
                ClientNotification::Event(event) if event.event == "block.agent_session_started" => {
                    if let Some(start) = crate::session_clear::SessionStart::parse(source.clone(), event) {
                        if tx.send(AsyncEvent::SessionStart(start)).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if event.event == "relay.noted" => {
                    let _ = tx.send(AsyncEvent::RelayChanged);
                }
                ClientNotification::Event(event) if session_sync::Change::matches(&event.event) => {
                    if let Some(change) = session_sync::Change::new(source.clone(), event) {
                        if tx.send(AsyncEvent::Structure(change)).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if matches!(event.event.as_str(),
                    "window.focus_noted" | "window.muted_changed" | "window.label_changed") => {
                    if let Some(update) = crate::model::TabUpdate::from_event(host, event) {
                        if tx.send(AsyncEvent::TabUpdate(update)).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if event.event == "window.reordered" => {
                    if let (Some(session), Ok(ids)) = (event.session_id,
                        serde_json::from_value(event.payload["window_ids"].clone())) {
                        if tx.send(AsyncEvent::TabOrder(host, session, ids)).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if event.event == "session.reordered" => {
                    if let Ok(ids) = serde_json::from_value(event.payload["session_ids"].clone()) {
                        if tx.send(AsyncEvent::SessionOrder(host, ids)).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if event.event == "session.label_changed" => {
                    if let (Some(id), Some(label)) = (event.session_id, event.payload["label"].as_str()) {
                        if tx.send(AsyncEvent::SessionLabel(host, id, label.into())).is_err() { break; }
                    }
                }
                ClientNotification::Event(event) if event.event=="terminal.notification"=>{
                    if let Some(notice)=crate::terminal::notices::Notice::from_event(&event){
                        if let Some(block)=event.block_id {
                            if tx.send(AsyncEvent::TerminalNotice(host,block,notice)).is_err(){break;}
                        }
                    }
                }
                ClientNotification::Event(event) if event.event == "block.activity_changed" => {
                    if let Ok(payload) = serde_json::from_value::<
                        fugue_protocol::ActivityChangedPayload,
                    >(event.payload)
                    {
                        if tx
                            .send(AsyncEvent::Activity {
                                host,
                                block: payload.block_id,
                                update: Box::new(payload.activity),
                            })
                            .is_err()
                        {
                            break;
                        }
                    }
                }
                _ => {}
            }
        }
    });
}

fn apply_activity(current: &mut Option<BlockActivity>, update: BlockActivity) {
    if current.as_ref().is_none_or(|old| update.rev > old.rev) {
        *current = Some(update);
    }
}

#[test]
fn header_context_click_preserves_primary_and_middle_actions() {
    let mut event = MouseDownEvent { button: MouseButton::Left, ..Default::default() };
    assert!(!header_context_click(&event));
    event.modifiers.alt = true;
    event.modifiers.shift = true;
    assert!(!header_context_click(&event));
    event.modifiers.control = true;
    assert!(header_context_click(&event));
    event.button = MouseButton::Middle;
    assert!(!header_context_click(&event));
    event.button = MouseButton::Right;
    assert!(header_context_click(&event));
    event.modifiers = Default::default();
    assert!(header_context_click(&event));
}

#[test]
fn late_activity_cannot_replace_a_newer_phase() {
    let mut state = None;
    let mut update = BlockActivity::idle(0);
    update.rev = 2;
    update.phase = Phase::Blocked;
    apply_activity(&mut state, update);
    apply_activity(&mut state, BlockActivity::idle(0));
    assert_eq!(state.unwrap().phase, Phase::Blocked);
}

#[test]
fn palette_font_size_validation() {
    assert_eq!(ValuePage::font_size(" 14.5 PT "), Some(14.5));
    assert_eq!(ValuePage::font_size("8pt"), Some(8.));
    for value in ["", "7", "65", "1499", "NaN", "+12", "1e1", "8px", "64.1 pt"] {
        assert_eq!(ValuePage::font_size(value), None);
    }
    for size in [8., 14., 64.] {
        assert_eq!(ValuePage::font_size(&size.to_string()), Some(size));
    }
}

#[test]
fn theme_page_prioritizes_merino_and_filters_appearance() {
    for dark in [false, true] {
        let themes = FugueWorkspace::matching_themes(&[], dark, "");
        assert!(themes[0].id.starts_with("merino-"));
        assert!(themes.iter().all(|theme| theme.dark == dark));
    }
    let custom = [10, 2].map(|n| {
        let mut raw = FugueTheme::default_light().raw.clone();
        raw.id = format!("custom-{n}");
        raw.name = format!("A Sample {n}");
        FugueTheme::from(raw)
    });
    let ordered = FugueWorkspace::matching_themes(&custom, false, "");
    let index = |id: &str| ordered.iter().position(|theme| theme.id == id).unwrap();
    assert!(index("custom-2") < index("custom-10"));
    assert!(index("custom-10") < index("lavender-postcard"));
    assert_eq!(
        FugueWorkspace::matching_themes(&[], false, "POSTCARD")[0].id,
        "lavender-postcard"
    );
}

#[test]
fn blink_choices_validate_whole_milliseconds() {
    for (input, ms) in [("0", 0), ("250", 250), (" 750.0 MS ", 750), ("2000 ms", 2000)] {
        assert_eq!(blink_interval(input), Some(ms));
    }
    for input in ["", "2001", "250msms", "500px", "-1", "0.5", "1e3", "+100", "NaN"] {
        assert_eq!(blink_interval(input), None);
    }
}

#[test]
fn palette_aliases_keep_the_shared_keywords_and_translated_titles() {
    for language in [Language::English, Language::SimplifiedChinese] {
        let prefs = FuguePreferences { language, ..Default::default() };
        for (query, expected) in [
            ("rename workspace", AppCommand::RenameSession),
            ("workspace title", AppCommand::RenameSession),
            ("choose machine", AppCommand::NewSessionOnHost),
            ("create host", AppCommand::NewSessionOnHost),
            ("新建 主机", AppCommand::NewSessionOnHost),
            ("ssh session", AppCommand::NewSessionOnHost),
        ] {
            let rows = FugueWorkspace::filtered_palette_items(query, &prefs, &PaneActions::sample());
            assert!(rows.iter().any(|entry| entry.command == expected), "{language:?} {query}");
        }
    }
}

#[test]
fn palette_search_matches_localized_and_english_words() {
    for query in ["split right", "向右 拆分"] {
        let items = FugueWorkspace::filtered_palette_items(
            query,
            &FuguePreferences {
                language: Language::SimplifiedChinese,
                tab_style: TabStyle::Above,
                ..Default::default()
            },
            &PaneActions::sample(),
        );
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].command, AppCommand::SplitColumns);
    }
    let items = FugueWorkspace::filtered_palette_items(
        "Change T",
        &FuguePreferences {
            language: Language::English,
            tab_style: TabStyle::Above,
            ..Default::default()
        },
        &PaneActions::sample(),
    );
    assert_eq!(
        items
            .iter()
            .take(14)
            .map(|item| item.title)
            .collect::<Vec<_>>(),
        [
            "Change Theme",
            "Change Dark Theme",
            "Change Light Theme",
            "Change Terminal Font",
            "Change Tab Icon Count",
            "Change Tab Icon Color",
            "Change Shell Icon Theme",
            "Change Terminal Font Size",
            "Change Terminal Font Style",
            "Change Links That Open Apps",
            "Change Terminal Padding Color",
            "Change Shortcut…",
            "Change Line Height",
            "Change Done Status"
        ]
    );
    let sidebar = FugueWorkspace::filtered_palette_items(
        "Change T",
        &FuguePreferences {
            language: Language::English,
            tab_style: TabStyle::Left,
            ..Default::default()
        },
        &PaneActions::sample(),
    );
    assert!(sidebar
        .iter()
        .any(|item| item.title == "Change Sidebar Text Size"));
    assert!(!items
        .iter()
        .any(|item| item.title == "Change Sidebar Text Size"));
    assert_eq!(items[0].command, AppCommand::ChangeTheme);
    assert_eq!(items[1].command, AppCommand::ChangeThemeFor(true));
    assert_eq!(items[2].command, AppCommand::ChangeThemeFor(false));
    assert!(items
        .iter()
        .any(|item| item.command == AppCommand::ChangeThemeFor(false)));
}

// Let GPUI handle native activation changes while the window still exists.
// On Windows GPUI schedules DestroyWindow after removing the view, which
// otherwise leaves a late WM_ACTIVATE targeting a removed window.
fn close_native(window: &mut Window, cx: &mut gpui::App) {
    #[cfg(windows)]
    {
        use raw_window_handle::{HasWindowHandle, RawWindowHandle};
        use windows_sys::Win32::UI::WindowsAndMessaging::{ShowWindowAsync, SW_HIDE};
        if let Ok(handle) = HasWindowHandle::window_handle(window) {
            if let RawWindowHandle::Win32(win) = handle.as_raw() {
                let view = Window::window_handle(window);
                let hwnd = win.hwnd.get();
                let workspace = if view.downcast::<diagnostics::Diagnostics>().is_some()
                    || view.downcast::<deck::Agents>().is_some()
                    || view.downcast::<about::About>().is_some()
                    || view.downcast::<permissions::Panel>().is_some()
                {
                    // Prefer the workspace that presented this utility in a multi-window session.
                    desktop::workspace(cx)
                } else if view.downcast::<FugueWorkspace>().is_some() {
                    // Give the next workspace focus while the closing HWND can
                    // still process WM_ACTIVATE, including after a tab move.
                    cx.window_stack()
                        .unwrap_or_else(|| cx.windows())
                        .into_iter()
                        .filter(|w| w.window_id() != view.window_id())
                        .find_map(|w| w.downcast::<FugueWorkspace>())
                } else {
                    None
                };
                cx.spawn(async move |cx| {
                    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
                        GetActiveWindow, SetActiveWindow,
                    };
                    // Transfer focus before hiding a utility. SW_HIDE alone can
                    // leave it active until DestroyWindow. Only touch the current
                    // thread's own active window and its live GPUI workspace.
                    let parent_window = if let Some(settings) = view.downcast::<SettingsWindow>() {
                        // The last active workspace can change while Settings is
                        // open. Resolve its actual owner after releasing the
                        // original window borrow. Agents has its own presenter,
                        // while settings opened from the tray have none.
                        let Ok(owner) = settings.update(cx, |settings, _, cx| {
                            if let Some(agents) = settings.agents_parent {
                                return Some(gpui::AnyWindowHandle::from(agents));
                            }
                            if settings.standalone.is_some() {
                                return None;
                            }
                            let id = settings.owner.upgrade()?.read(cx).window_id;
                            cx.windows().into_iter().find(|w| w.window_id() == id)?
                                .downcast::<FugueWorkspace>().map(gpui::AnyWindowHandle::from)
                        }) else { return };
                        owner
                    } else {
                        if view.update(cx, |_, _, _| ()).is_err() {
                            return;
                        }
                        workspace.map(gpui::AnyWindowHandle::from)
                    };
                    if let Some(parent_window) = parent_window {
                        if let Ok(Some(parent)) = parent_window.update(cx, |_, window, _| {
                            match HasWindowHandle::window_handle(window).ok()?.as_raw() {
                                RawWindowHandle::Win32(raw) => Some(raw.hwnd.get()),
                                _ => None,
                            }
                        }) {
                            unsafe {
                                use windows_sys::Win32::UI::WindowsAndMessaging::{
                                    IsIconic, IsWindowVisible,
                                };
                                if GetActiveWindow() == hwnd as *mut _
                                    && IsWindowVisible(parent as *mut _) != 0
                                    && IsIconic(parent as *mut _) == 0
                                {
                                    SetActiveWindow(parent as *mut _);
                                }
                            }
                        }
                    }
                    unsafe {
                        ShowWindowAsync(hwnd as *mut _, SW_HIDE);
                    }
                    // The dispatcher may need more than one frame when another
                    // window receives focus. Bound the wait for a hidden window.
                    let deadline = std::time::Instant::now() + Duration::from_millis(200);
                    loop {
                        cx.background_executor()
                            .timer(Duration::from_millis(16))
                            .await;
                        let closed = view.update(cx, |_, window, _| {
                            if window.is_window_active() && std::time::Instant::now() < deadline {
                                return false;
                            }
                            window.remove_window();
                            true
                        });
                        if !matches!(closed, Ok(false)) {
                            break;
                        }
                    }
                })
                .detach();
                return;
            }
        }
    }
    window.remove_window();
}

fn install_close_handler(window: &Window, cx: &gpui::App) {
    #[cfg(windows)]
    window.on_window_should_close(cx, |window, cx| {
        close_native(window, cx);
        false
    });
}

fn highlighted_command(
    title: SharedString,
    query: &str,
    selected: bool,
    accent: Hsla,
) -> gpui::StyledText {
    let spans = crate::palette_search::highlights(&title, query)
        .into_iter()
        .map(|range| {
            (
                range,
                gpui::HighlightStyle {
                    font_weight: Some(FontWeight::SEMIBOLD),
                    color: (!selected).then_some(accent),
                    ..Default::default()
                },
            )
        });
    gpui::StyledText::new(title).with_highlights(spans)
}
