//! Shared titlebar controls and customization menus. Slot zero is nearest
//! the outside edge of the top strip, or the inside edge of a sidebar.
use super::*;
use crate::config::{PaneButton, TabButton};
use TabButton::{Activity, CommandPalette, NewTab};
const HOLD: Duration = Duration::from_millis(350);
const PRIORITY: [TabButton; 3] = [NewTab, CommandPalette, Activity];

impl TabButton {
    fn overflow_title(self) -> &'static str {
        match self {
            Activity => "Activity",
            CommandPalette => "Command palette",
            NewTab => "New tab",
        }
    }
    fn info(self) -> (&'static str, &'static str, AppCommand, &'static str) {
        match self {
            Activity => ("Activity", "◉", AppCommand::ToggleActivity, "Ctrl+."),
            CommandPalette => (
                "Command Palette",
                "⌘",
                AppCommand::OpenCommandPalette,
                "Ctrl+Shift+P",
            ),
            NewTab => ("New Tab", "+", AppCommand::NewTab, "Ctrl+T"),
        }
    }
}
impl PaneButton {
    fn info(self) -> (&'static str, &'static str, AppCommand) {
        use PaneButton::*;
        match self {
            SplitRight => ("Split Right", "◫", AppCommand::SplitColumns),
            SplitDown => ("Split Down", "⬓", AppCommand::SplitRows),
            FloatPane => ("Float Pane", "float", AppCommand::ToggleFloating),
            ZoomPane => ("Zoom Pane", "zoom", AppCommand::ZoomPane),
            MinimizeFloating => (
                "Minimize Floating Window",
                "minimize",
                AppCommand::MinimizeFloating,
            ),
            ClosePane => ("Close Pane", "×", AppCommand::ClosePane),
        }
    }
    pub(in crate::workspace_view) fn hides(self, cmd: AppCommand) -> bool {
        self.info().2 == cmd
    }
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Button {
    Tab(TabButton),
    Sidebar,
    Overflow,
}
impl Button {
    fn id(self) -> Uuid {
        Uuid::from_u128(match self {
            Self::Tab(b) => b as u128,
            Self::Sidebar => 3,
            Self::Overflow => 4,
        })
    }
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Command {
    Run(AppCommand),
    ForSession(Uuid, AppCommand),
    Theme,
    Customize,
    Hosts,
    Host(Uuid),
    Scheme(Option<bool>),
    Pane(PaneStyle),
    Glass(bool),
    Tint,
    ToggleTab(TabButton),
    TogglePane(PaneButton),
    Schemes,
    Tabs,
    Panes,
    Interface,
    TabButtons,
    PaneButtons,
}
// WorkspaceView.makeWorkspaceHeaderMenu. The strip background has a
// different, shorter menu. Only these three commands show shortcuts here.
const TITLE_ACTIONS: [(AppCommand, &str, &str, &str, bool); 7] = {
    use AppCommand::*;
    [
        (NewTab, "New Tab", "+", "Ctrl+T", false),
        (OpenSessionSwitcher, "Change Session…", "change-session", "", false),
        (NewLocalSession, "New Session", "session-plus", "", false),
        (RenameSession, "Rename Session…", "edit", "", true),
        (CloseSession, "Close Session", "close-session", "", false),
        (NewWindow, "New Window", "window", "Ctrl+N", true),
        (CloseWindow, "Close Window", "close-window", "Ctrl+Shift+W", false),
    ]
};

fn strip_action(cmd: AppCommand, style: TabStyle) -> AppCommand {
    if cmd == AppCommand::NewSession && !style.is_sidebar() {
        AppCommand::NewLocalSession
    } else {
        cmd
    }
}

impl Command {
    fn action(self, current: Uuid) -> Option<AppCommand> {
        match self {
            Self::Run(cmd) => Some(cmd),
            Self::ForSession(owner, cmd) if owner == current => Some(cmd),
            _ => None,
        }
    }

    pub(super) fn branch(self) -> bool {
        matches!(
            self,
            Self::Customize
                | Self::Hosts
                | Self::Schemes
                | Self::Tabs
                | Self::Panes
                | Self::Interface
                | Self::TabButtons
                | Self::PaneButtons
        )
    }
}
fn toggle<T: PartialEq>(list: &mut Vec<T>, item: T) {
    if list.contains(&item) {
        list.retain(|x| *x != item)
    } else {
        list.push(item)
    }
}
fn slots(
    style: TabStyle,
    compact: bool,
    width: f32,
    hidden: &[TabButton],
) -> (Vec<Button>, Vec<TabButton>) {
    let normalized = width + if compact { 12. } else { 0. };
    let budget = if style != TabStyle::Left || normalized >= 227. {
        3
    } else if normalized >= 197. {
        2
    } else {
        1
    };
    let mut visible = PRIORITY
        .into_iter()
        .filter(|b| !hidden.contains(b))
        .collect::<Vec<_>>();
    let mut overflow = if visible.len() > budget {
        visible.split_off(budget - 1)
    } else {
        vec![]
    };
    let mut direct = visible.into_iter().map(Button::Tab).collect::<Vec<_>>();
    if !overflow.is_empty() {
        direct.push(Button::Overflow);
        overflow.reverse();
    }
    (direct, overflow)
}
struct Press {
    owner: Uuid,
    button: Button,
    start: Instant,
    position: Point<Pixels>,
    frame: gpui::Bounds<Pixels>,
}
impl Press {
    fn held(&self, now: Instant) -> bool {
        self.button == Button::Tab(NewTab) && now.duration_since(self.start) >= HOLD
    }
    fn anchor(&self) -> Point<Pixels> {
        self.frame.center() + gpui::point(px(-12.5), px(13.))
    }
}
#[derive(Default)]
pub(in crate::workspace_view) struct State {
    pub(in crate::workspace_view) bounds: close_prompt::Anchors,
    hover: Option<Button>,
    press: Option<Press>,
    pub(in crate::workspace_view) toggle_foreground: Option<gpui::Hsla>,
}
impl State {
    pub(in crate::workspace_view) fn activity_bounds(&self) -> Option<gpui::Bounds<Pixels>> {
        self.bounds.frame(Button::Tab(Activity).id())
    }
    fn pressed_inside(&self, button: Button) -> bool {
        self.press.as_ref().is_some_and(|p| p.button == button && p.frame.contains(&p.position))
    }
    pub(in crate::workspace_view) fn interrupt_press(&mut self) -> bool {
        self.press.take().is_some()
    }
    pub(in crate::workspace_view) fn motion(&mut self, position: Point<Pixels>) -> bool {
        let mut changed = false;
        if let Some(p) = &mut self.press {
            changed = p.frame.contains(&p.position) != p.frame.contains(&position);
            p.position = position;
        }
        self.update_hover(position) || changed
    }
    pub(in crate::workspace_view) fn begin(&mut self, position: Point<Pixels>) {
        // A palette can occlude the workspace's move handler while the
        // pointer leaves the toggle. Consult its last frame before clearing.
        self.update_hover(position);
        self.bounds.clear();
        self.toggle_foreground = None;
    }
    fn update_hover(&mut self, position: Point<Pixels>) -> bool {
        if self.hover.is_some_and(|b| {
            !self
                .bounds
                .frame(b.id())
                .is_some_and(|r| r.contains(&position))
        }) {
            self.hover = None;
            return true;
        }
        false
    }
    fn cancel_if_session_changed(&mut self, session: Uuid) -> bool {
        if self.press.as_ref().is_some_and(|p| p.owner != session) {
            self.cancel();
            return true;
        }
        false
    }
    pub(in crate::workspace_view) fn cancel(&mut self) {
        self.press = None;
        self.hover = None;
    }
}
impl FugueWorkspace {
    fn layout_buttons(&self) -> (Vec<Button>, Vec<TabButton>) {
        let p = &self.prefs;
        slots(
            p.tab_style,
            p.pane_style == PaneStyle::Compact,
            p.sidebar_width,
            &p.hidden_tab_buttons,
        )
    }
    fn toolbar_row(
        &self,
        cmd: Command,
        title: &'static str,
        icon: &'static str,
        checked: Option<bool>,
    ) -> Row {
        let mut r = Row::new(Action::Toolbar(cmd), self.tr(title), icon, true, false);
        r.checked = checked;
        r
    }
    fn tab_button_rows(&self) -> Vec<Row> {
        PRIORITY
            .into_iter()
            .rev()
            .map(|b| {
                let (title, icon, ..) = b.info();
                self.toolbar_row(
                    Command::ToggleTab(b),
                    title,
                    icon,
                    Some(!self.prefs.hidden_tab_buttons.contains(&b)),
                )
            })
            .collect()
    }
    fn customize_rows(&self) -> Vec<Row> {
        use Command::*;
        use PaneButton::*;
        let p = &self.prefs;
        let submenu = |cmd, title, children, section| {
            let mut row = self.toolbar_row(cmd, title, "", None);
            row.section = section;
            row.children = children;
            row
        };
        let schemes = [("Auto", None), ("Light", Some(false)), ("Dark", Some(true))]
            .into_iter()
            .map(|(title, value)| {
                let mut row = self.toolbar_row(
                    Scheme(value),
                    title,
                    "",
                    Some(value == (!p.follow_system).then_some(p.dark_mode)),
                );
                row.section = value == Some(false);
                row
            })
            .collect();
        let tabs = [
            (TabStyle::Above, AppCommand::TabStyleAbove, "tabs-above"),
            (TabStyle::Left, AppCommand::TabStyleLeft, "tabs-left"),
            (TabStyle::Right, AppCommand::TabStyleRight, "tabs-right"),
        ]
        .into_iter()
        .map(|(style, cmd, icon)| {
            self.toolbar_row(Run(cmd), style.label(), icon, Some(style == p.tab_style))
        })
        .collect();
        let panes = [
            (PaneStyle::Comfortable, "pane-grid"),
            (PaneStyle::Compact, "pane-compact"),
        ]
        .into_iter()
        .map(|(style, icon)| {
            self.toolbar_row(Pane(style), style.label(), icon, Some(style == p.pane_style))
        })
        .collect();
        let mut tint = self.toolbar_row(Tint, "Tint with Theme", "", Some(p.tint_with_theme));
        tint.section = true;
        let interface = vec![
            self.toolbar_row(Glass(false), "Classic", "", Some(!p.glass)),
            self.toolbar_row(Glass(true), "Glass", "", Some(p.glass)),
            tint,
        ];
        let buttons = [
            SplitRight,
            SplitDown,
            FloatPane,
            ZoomPane,
            MinimizeFloating,
            ClosePane,
        ]
        .into_iter()
        .map(|b| {
            let (title, icon, _) = b.info();
            let mut row = self.toolbar_row(
                TogglePane(b),
                title,
                icon,
                Some(!p.hidden_pane_buttons.contains(&b)),
            );
            row.enabled = p.show_pane_headers;
            row
        })
        .collect();
        vec![
            self.toolbar_row(Theme, "Change Theme…", "", None),
            submenu(Schemes, "Color Scheme", schemes, true),
            submenu(Tabs, "Tab Style", tabs, false),
            submenu(Panes, "Pane Style", panes, false),
            submenu(Interface, "Interface Style", interface, false),
            submenu(TabButtons, "Tab Buttons", self.tab_button_rows(), true),
            submenu(PaneButtons, "Pane Buttons", buttons, false),
        ]
    }
    fn sidebar_rows(&self) -> Vec<Row> {
        use AppCommand::*;
        let item = |cmd, title, icon, section| {
            // The same shortcut is printed on both menus. Only the
            // sidebar uses createSessionOnCurrentHost in WorkspaceContextMenu.
            let action = strip_action(cmd, self.prefs.tab_style);
            let mut row = self.toolbar_row(Command::ForSession(self.active_session, action), title, icon, None);
            row.section = section;
            row.key(self.prefs.shortcuts.display(cmd, ""))
        };
        let mut rows = vec![item(AppCommand::NewTab, "New Tab", "+", false)];
        if self.prefs.tab_style.is_sidebar() {
            rows.push(item(RenameSession, "Rename Session…", "", true));
            rows.push(item(CloseSession, "Close Session", "", false));
            rows.push(item(NewSession, "New Session", "session-plus", true));
            if !self.remote_hosts.is_empty() {
                let mut hosts =
                    self.toolbar_row(Command::Hosts, "New Session on Host", "globe", None);
                hosts.children.push(self.toolbar_row(
                    Command::Run(NewLocalSession),
                    "This PC",
                    "laptop",
                    None,
                ));
                for host in &self.remote_hosts {
                    let mut name = host.record.display_name();
                    if !host.status.is_connected() {
                        name.push_str(&format!(" ({})", self.tr("Offline")));
                    }
                    hosts.children.push(Row::new(
                        Action::Toolbar(Command::Host(host.record.id)),
                        name,
                        "globe",
                        true,
                        false,
                    ));
                }
                rows.push(hosts);
            }
            rows.push(item(AddRemoteHost, "Add Remote Host…", "globe-plus", false));
        } else {
            rows.push(item(NewSession, "New Session", "session-plus", false));
        }
        rows.push(self.customize_item());
        rows
    }
    fn customize_item(&self) -> Row {
        let mut customize = self.toolbar_row(Command::Customize, "Customize View", "", None);
        customize.section = true;
        customize.children = self.customize_rows();
        customize
    }
    pub(in crate::workspace_view) fn session_title_menu(
        &mut self,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        if !self.toolbar_available() || self.active_session().is_none() {
            return;
        }
        let mut rows = Vec::with_capacity(TITLE_ACTIONS.len() + 1);
        for (cmd, title, icon, default_key, section) in TITLE_ACTIONS {
            let action = Command::ForSession(self.active_session, cmd);
            let mut row = self.toolbar_row(action, title, icon, None);
            row.section = section;
            if !default_key.is_empty() {
                row.key = self.prefs.shortcuts.display(cmd, default_key);
            }
            rows.push(row);
        }
        rows.push(self.customize_item());
        self.filter_focused = false;
        self.focus_handle.focus(w);
        self.context_menu(rows, e, w, cx);
        cx.notify();
    }
    pub(super) fn context_menu(
        &mut self,
        rows: Vec<Row>,
        e: &MouseDownEvent,
        w: &Window,
        cx: &mut Context<Self>,
    ) {
        let press = MenuPress::workspace_context(e.button, w, cx);
        self.toolbar_menu(rows, e.position, e.position, press);
    }
    fn toolbar_menu(
        &mut self,
        root: Vec<Row>,
        anchor: Point<Pixels>,
        last: Point<Pixels>,
        press: MenuPress,
    ) {
        self.toolbar.cancel();
        self.tab_preview.clear();
        self.hovered_tab = None;
        self.remember_menu_find();
        self.overlay = ActiveOverlay::TabMenu(Menu {
            press,
            nested: Default::default(),
            target: None,
            anchor,
            last,
            root,
            dest: vec![],
            groups: Groups::default(),
            branch: Action::Toolbar(Command::TabButtons),
            selected: None,
            sub: None,
            expanded: false,
            switch: None,
            travel: None,
            web: None,
            opened: Instant::now(),
            scroll: Default::default(),
        });
    }
    pub(in crate::workspace_view) fn sidebar_menu(
        &mut self,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if header_context_click(e) {
            self.toolbar_context(Button::Sidebar, e, w, cx);
        }
    }
    fn toolbar_context(
        &mut self,
        b: Button,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        if !self.toolbar_available() {
            return;
        }
        self.filter_focused = false;
        self.focus_handle.focus(w);
        let rows = if matches!(b, Button::Tab(_)) {
            self.tab_button_rows()
        } else {
            self.sidebar_rows()
        };
        self.context_menu(rows, e, w, cx);
        cx.notify();
    }
    fn toolbar_available(&self) -> bool {
        matches!(self.overlay, ActiveOverlay::None)
            && self.close_prompt.is_none()
            && self.paste_prompt.is_none()
    }
    pub(super) fn apply_toolbar(&mut self, cmd: Command, w: &mut Window, cx: &mut Context<Self>) {
        use Command::*;
        if let Some(action) = cmd.action(self.active_session) {
            return self.execute_command(action, w, cx);
        }
        let p = &mut self.prefs;
        match cmd {
            Host(id) => return self.create_session_on_remote_host(id),
            Theme => {
                self.open_settings_page(SettingsTab::Themes);
                return self.execute_command(AppCommand::OpenSettings, w, cx);
            }
            Scheme(dark) => {
                p.follow_system = dark.is_none();
                p.dark_mode = dark.unwrap_or_else(|| crate::config::system_dark(w));
            }
            Pane(style) => p.pane_style = style,
            Glass(value) => p.glass = value,
            Tint => p.tint_with_theme = !p.tint_with_theme,
            ToggleTab(b) => toggle(&mut p.hidden_tab_buttons, b),
            TogglePane(b) => toggle(&mut p.hidden_pane_buttons, b),
            _ => return,
        }
        p.save();
        cx.notify();
    }
    pub(in crate::workspace_view) fn tick_toolbar(&mut self, now: Instant) -> bool {
        if self.toolbar.press.is_none() {
            return false;
        }
        // The native callback invalidates the press before GPUI gets a
        // chance to cancel it. A simultaneous 350 ms timeout must lose.
        #[cfg(windows)]
        if self.control_capture.as_ref().is_some_and(|token| !token.get()) {
            self.toolbar.cancel();
            return true;
        }
        if !self.toolbar_available() || !self.window_active {
            self.toolbar.cancel();
            return true;
        }
        if self.toolbar.cancel_if_session_changed(self.active_session) {
            return true;
        }
        let p = self.toolbar.press.as_ref().unwrap();
        if !p.held(now) {
            return false;
        }
        let p = self.toolbar.press.take().unwrap();
        if !p.frame.contains(&p.position)
            || self.toolbar.bounds.frame(p.button.id()) != Some(p.frame)
        {
            return true;
        }
        self.toolbar_menu(
            vec![
                self.toolbar_row(Command::ForSession(self.active_session, AppCommand::NewTab), "New Tab", "+", None),
                self.toolbar_row(
                    Command::ForSession(self.active_session, AppCommand::NewLocalSession),
                    "New Session",
                    "session-plus",
                    None,
                ),
            ],
            p.anchor(),
            p.position,
            MenuPress::Primary,
        );
        true
    }
    pub(in crate::workspace_view) fn release_toolbar(
        &mut self,
        pos: Point<Pixels>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        self.finish_control_capture(cx);
        if self.tick_toolbar(Instant::now()) {
            // This up crossed the hold deadline before the next frame.
            // Leave the menu open without arming the next release.
            if let ActiveOverlay::TabMenu(m) = &mut self.overlay {
                m.press = MenuPress::Idle;
            }
            cx.notify();
            return;
        }
        let Some(p) = self.toolbar.press.take() else {
            return;
        };
        // Restore the ordinary hover and shortcut tip even on drag-out.
        cx.notify();
        if !p.frame.contains(&pos) || self.toolbar.bounds.frame(p.button.id()) != Some(p.frame) {
            return;
        }
        match p.button {
            Button::Tab(b) => self.execute_command(b.info().2, w, cx),
            Button::Sidebar => self.execute_command(AppCommand::ToggleSidebar, w, cx),
            Button::Overflow => {
                let rows = self
                    .layout_buttons()
                    .1
                    .into_iter()
                    .map(|b| {
                        self.toolbar_row(
                            Command::ForSession(p.owner, b.info().2),
                            b.overflow_title(),
                            "",
                            None,
                        )
                    })
                    .collect::<Vec<_>>();
                if !rows.is_empty() {
                    self.toolbar_menu(rows, p.anchor(), pos, MenuPress::Idle);
                    cx.notify();
                }
            }
        }
    }
    fn toolbar_button(&self, b: Button, top: bool, cx: &Context<Self>) -> impl IntoElement {
        let t = self.theme();
        let activity = b == Button::Tab(Activity);
        let active = activity && self.activity_shown();
        let hovered = self.toolbar.hover == Some(b);
        let pressed = self.toolbar.pressed_inside(b);
        let (mut title, icon, cmd, fallback) = match b {
            Button::Tab(tab) => tab.info(),
            Button::Sidebar => (
                if self.prefs.sidebar_visible {
                    "Hide Sidebar"
                } else {
                    "Show Sidebar"
                },
                if self.prefs.tab_style == TabStyle::Right {
                    "◨"
                } else {
                    "◧"
                },
                AppCommand::ToggleSidebar,
                "Ctrl+/",
            ),
            Button::Overflow => ("Sidebar actions", "…", AppCommand::NewTab, ""),
        };
        if activity {
            title = if active {
                "Hide Activity"
            } else {
                "Show Activity"
            };
        }
        let ink = crate::chrome::toolbar::ink(if b == Button::Sidebar {
            self.toolbar.toggle_foreground.unwrap_or(t.foreground)
        } else {
            t.foreground
        });
        let fg = ink.opacity(if hovered || pressed || active { 1. } else { 0.7 });
        let diameter = match b {
            Button::Overflow => 26.,
            _ if top => 32.,
            _ => 28.,
        };
        let tips = self.toolbar.press.is_none() && self.toolbar_available();
        let glyph = div()
            .size(px(26.))
            .flex()
            .items_center()
            .justify_center()
            .when(b == Button::Overflow, |d| {
                d.flex_row()
                    .gap(px(2.))
                    .children((0..3).map(|_| div().size(px(3.)).rounded_full().bg(fg)))
            })
            .when(b != Button::Overflow, |d| {
                d.child(crate::chrome::toolbar::glyph(icon, fg, top))
            });
        div()
            .id((
                if tips {
                    "workspace-toolbar"
                } else {
                    "pressed-toolbar"
                },
                b.id().as_u128() as usize,
            ))
            .relative()
            .size(px(if top { 32. } else { 30. }))
            .occlude()
            .when(matches!(b, Button::Sidebar | Button::Overflow), |d| d.h(px(26.)))
            .flex_shrink_0()
            .flex()
            .items_center()
            .justify_center()
            .child(self.toolbar.bounds.measure(b.id()))
            .child(
                div()
                    .size(px(diameter))
                    .flex()
                    .items_center()
                    .justify_center()
                    .rounded_full()
                    .when(active || hovered || pressed, |d| {
                        d.bg(ink.opacity(if pressed {
                            0.16
                        } else if active {
                            0.12
                        } else if top {
                            0.05
                        } else {
                            0.075
                        }))
                    })
                    .child(tab_attention::indicator(
                        glyph,
                        activity && !active && self.unseen_activity(),
                        t.dark,
                    )),
            )
            .when(tips, |d| {
                let shortcut = if fallback.is_empty() {
                    String::new()
                } else {
                    self.prefs.shortcuts.display(cmd, fallback)
                };
                d.child(self.tips.anchor((b.id(), cmd), self.tr(title), shortcut))
            })
            .child(pane_header::hover_region(
                hovered,
                cx.listener(move |v, over: &bool, _, cx| {
                    if *over {
                        v.toolbar.hover = Some(b)
                    } else if v.toolbar.hover == Some(b) {
                        v.toolbar.hover = None;
                    }
                    cx.notify();
                }),
            ))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |v, e, w, cx| v.toolbar_context(b, e, w, cx)),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    if e.modifiers.control {
                        v.toolbar_context(b, e, w, cx);
                        return;
                    }
                    if !v.toolbar_available() {
                        return;
                    }
                    if let Some(frame) = v.toolbar.bounds.frame(b.id()) {
                        v.filter_focused = false;
                        v.focus_handle.focus(w);
                        #[cfg(windows)]
                        v.watch_control_press(w, cx);
                        v.toolbar.press = Some(Press {
                            owner: v.active_session,
                            button: b,
                            start: Instant::now(),
                            position: e.position,
                            frame,
                        });
                        cx.notify();
                    }
                }),
            )
    }
    // ChromeTitlebarMetrics.sidebarToggleOrigin is relative to the window.
    // The button stays in place even while the sidebar slides or is clipped.
    pub(in crate::workspace_view) fn sidebar_toggle(
        &self,
        left: bool,
        compact: bool,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        div()
            .absolute()
            .top(px(if compact { 6. } else { 12. }))
            .when(left, |d| d.left(px(if compact { 83.75 } else { 91.75 })))
            .when(!left, |d| d.right(px(if compact { 4.25 } else { 10.25 })))
            .child(self.toolbar_button(Button::Sidebar, false, cx))
    }
    pub(in crate::workspace_view) fn sidebar_toolbar(
        &self,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let compact = self.prefs.pane_style == PaneStyle::Compact;
        let left = self.prefs.tab_style == TabStyle::Left;
        let edge = if compact { 5. } else { 9. };
        let (buttons, _) = self.layout_buttons();
        div()
            .relative()
            .w_full()
            .h(px(if compact { 38. } else { 50. }))
            .flex_shrink_0()
            .flex()
            .items_center()
            .child(
                div()
                    .absolute()
                    .h_full()
                    .flex()
                    .w_full()
                    .child(titlebar_drag_spacer()),
            )
            .children(
                buttons
                    .into_iter()
                    .enumerate()
                    .map(|(i, b)| {
                        let x = edge + 30. * i as f32;
                        div()
                            .absolute()
                            .when(left, |d| {
                                d.right(px(x - 1. + if i > 0 { 0.25 } else { 0. }))
                            })
                            .when(!left, |d| {
                                d.left(px(x - 1. - if i > 0 { 0.25 } else { 0. }))
                            })
                            .child(self.toolbar_button(b, false, cx))
                    })
                    .collect::<Vec<_>>(),
            )
    }
    pub(in crate::workspace_view) fn top_toolbar(&self, cx: &Context<Self>) -> impl IntoElement {
        let buttons = self.layout_buttons().0;
        // An empty toolbar keeps the full side inset. Visible buttons
        // normally extend five points into it.
        div().flex().flex_shrink_0().gap(px(2.))
            .when(buttons.is_empty(), |d| d.w(px(5.)))
            .children(buttons.into_iter().rev().map(|b| self.toolbar_button(b, true, cx)))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn new_session_follows_the_host_only_in_the_sidebar_menu() {
        use AppCommand::{NewSession, NewLocalSession, RenameSession};
        assert_eq!(strip_action(NewSession, TabStyle::Above), NewLocalSession);
        assert_eq!(TITLE_ACTIONS[2].0, NewLocalSession);
        for side in [TabStyle::Left, TabStyle::Right] {
            assert_eq!(strip_action(NewSession, side), NewSession);
            assert_eq!(strip_action(RenameSession, side), RenameSession);
        }
    }

    #[test]
    fn title_menu_is_bound_to_the_original_session() {
        let owner = Uuid::from_u128(1);
        let other = Uuid::from_u128(2);
        for (cmd, _, _, _, _) in TITLE_ACTIONS {
            let action = Command::ForSession(owner, cmd);
            assert_eq!(action.action(owner), Some(cmd));
            assert_eq!(action.action(other), None);
            assert!(!action.branch());
        }
        assert_eq!(Command::Run(AppCommand::NewTab).action(other), Some(AppCommand::NewTab));
    }

    #[test]
    fn sidebar_cutoffs_and_priority() {
        let (_, overflow) = slots(TabStyle::Left, false, 167., &[]);
        assert_eq!(
            overflow.into_iter().map(TabButton::overflow_title).collect::<Vec<_>>(),
            ["Activity", "Command palette", "New tab"]
        );
        for (compact, offset) in [(false, 0.), (true, 12.)] {
            for (width, count, extra) in [
                (227., 3, vec![]),
                (226., 2, vec![Activity, CommandPalette]),
                (197., 2, vec![Activity, CommandPalette]),
                (196., 1, vec![Activity, CommandPalette, NewTab]),
            ] {
                let (buttons, overflow) = slots(TabStyle::Left, compact, width - offset, &[]);
                assert_eq!(buttons.len(), count);
                assert_eq!(overflow, extra);
                if count > 1 {
                    assert_eq!(buttons[0], Button::Tab(NewTab));
                }
            }
        }
        for side in [TabStyle::Above, TabStyle::Right] {
            assert_eq!(slots(side, true, 167., &[]).0.len(), 3);
        }
        assert_eq!(
            slots(TabStyle::Left, false, 197., &[NewTab]),
            (
                vec![Button::Tab(CommandPalette), Button::Tab(Activity)],
                vec![]
            )
        );
        assert_eq!(
            slots(TabStyle::Left, false, 167., &PRIORITY),
            (vec![], vec![])
        );
    }
    #[test]
    fn switching_sessions_cancels_click_and_hold() {
        let owner = Uuid::new_v4();
        for button in [Button::Tab(NewTab), Button::Overflow, Button::Tab(Activity)] {
            let mut state = State::default();
            state.press = Some(Press {
                owner,
                button,
                start: Instant::now(),
                position: Default::default(),
                frame: Default::default(),
            });
            assert!(!state.cancel_if_session_changed(owner));
            assert!(state.press.is_some());
            assert!(state.cancel_if_session_changed(Uuid::new_v4()));
            assert!(state.press.is_none());
        }
    }
    #[test]
    fn the_pressed_face_tracks_only_its_original_button_until_interrupted() {
        let mut state = State::default();
        let start = gpui::point(px(90.), px(12.));
        let button = Button::Sidebar;
        state.press = Some(Press {
            owner: Uuid::new_v4(),
            button,
            start: Instant::now(),
            position: start,
            frame: gpui::Bounds::new(start, gpui::size(px(30.), px(26.))),
        });
        assert!(state.pressed_inside(button));
        assert!(!state.pressed_inside(Button::Tab(NewTab)));
        assert!(!state.motion(gpui::point(px(104.), px(20.))));
        assert!(state.motion(gpui::point(px(141.), px(20.))));
        assert!(!state.pressed_inside(button));
        assert!(state.motion(start));
        assert!(state.pressed_inside(button));
        assert!(state.interrupt_press());
        assert!(!state.interrupt_press());
        assert!(!state.pressed_inside(button));
    }

    #[test]
    fn only_plus_has_an_inclusive_hold_deadline() {
        let start = Instant::now();
        let mut p = Press {
            owner: Uuid::new_v4(),
            button: Button::Tab(NewTab),
            start,
            position: Default::default(),
            frame: Default::default(),
        };
        assert!(!p.held(start + Duration::from_millis(349)));
        assert!(p.held(start + Duration::from_millis(350)));
        p.button = Button::Tab(CommandPalette);
        assert!(!p.held(start + Duration::from_secs(2)));
    }
    #[test]
    fn hidden_buttons_survive_a_preferences_round_trip() {
        let mut p: crate::config::FuguePreferences = serde_json::from_str("{}").unwrap();
        assert!(p.hidden_tab_buttons.is_empty() && p.hidden_pane_buttons.is_empty());
        toggle(&mut p.hidden_tab_buttons, NewTab);
        toggle(&mut p.hidden_pane_buttons, PaneButton::SplitDown);
        let mut restored: crate::config::FuguePreferences =
            serde_json::from_str(&serde_json::to_string(&p).unwrap()).unwrap();
        assert_eq!(restored.hidden_tab_buttons, vec![NewTab]);
        assert!(restored.hidden_pane_buttons[0].hides(AppCommand::SplitRows));
        toggle(&mut restored.hidden_tab_buttons, NewTab);
        assert!(restored.hidden_tab_buttons.is_empty());
    }
}
