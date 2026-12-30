//! Same target rules as WorkspaceContextMenu.makeTabMenu. A context click
//! must not select a background tab or redirect its commands to the foreground.
use super::*;
pub(super) mod aim;
mod groups;
pub(super) mod toolbar;
use groups::Groups;
use std::time::Instant;

const ROW: f32 = 25.;
const DIVIDER: f32 = 9.;
const PAD: f32 = 5.;
const GAP: f32 = 6.;
pub(super) const HOVER: Duration = Duration::from_millis(160);

#[derive(Clone, Copy, Eq, PartialEq, Debug)]
enum Action {
    Header(Uuid, session_header::Command),
    Offline(Uuid, sidebar_hosts::Command),
    Machine(Option<Uuid>, sidebar_hosts::HeaderCommand),
    Toolbar(toolbar::Command),
    Rename,
    Mute(bool),
    Web,
    Shift(isize),
    Destinations,
    Groups,
    GroupNew,
    GroupBind(usize),
    Unbind,
    Session(host_palette::TabDestination),
    NewSession,
    NewWindow,
    ClosePane,
    CloseTab,
}
impl Action {
    fn branch(self) -> bool {
        matches!(self, Self::Groups | Self::Destinations)
            || matches!(self, Self::Toolbar(cmd) if cmd.branch())
    }
}
struct Row {
    children: Vec<Row>,
    checked: Option<bool>,
    action: Action,
    title: String,
    icon: &'static str,
    key: String,
    enabled: bool,
    section: bool,
}
// Each submenu lays out its own columns. A plain text menu needs no gutter,
// while checked and unchecked siblings must share the same title origin.
fn columns(rows: &[Row]) -> (bool, bool) {
    (
        rows.iter().any(|row| row.checked.is_some()),
        rows.iter().any(|row| !row.icon.is_empty()),
    )
}

impl Row {
    fn new(
        action: Action,
        title: impl Into<String>,
        icon: &'static str,
        enabled: bool,
        section: bool,
    ) -> Self {
        Self {
            action,
            title: title.into(),
            icon,
            enabled,
            section,
            key: String::new(),
            children: Vec::new(),
            checked: None,
        }
    }
    fn key(mut self, key: String) -> Self {
        self.key = key;
        self
    }
}
#[derive(Clone, Copy, Debug, PartialEq)]
struct Target {
    session: Uuid,
    tab: Uuid,
    pane: Uuid,
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum Level {
    Root,
    Child,
    Detail,
}
#[derive(Default)]
struct Nested {
    parent: Option<usize>,
    selected: Option<usize>,
    pending: Option<(Instant, Option<usize>)>,
}
pub(super) struct Menu {
    nested: Nested,
    target: Option<Target>,
    pub(super) press: MenuPress,
    anchor: Point<Pixels>,
    last: Point<Pixels>,
    root: Vec<Row>,
    dest: Vec<Row>,
    groups: Groups,
    branch: Action,
    selected: Option<usize>,
    sub: Option<usize>,
    expanded: bool,
    switch: Option<(Instant, Option<Action>)>,
    travel: Option<aim::Travel>,
    web: Option<String>,
    opened: Instant,
    scroll: [gpui::ScrollHandle; 3],
}
// These menus have fixed row heights. Resolve the offset immediately so
// Right followed by End also works before GPUI has measured the new panel.
pub(super) fn reveal_row(scroll: &gpui::ScrollHandle, top: f32, viewport: Pixels) {
    let height = (f32::from(viewport) - 2. * GAP).max(ROW + 2. * PAD);
    let mut offset = scroll.offset();
    let y = f32::from(offset.y);
    offset.y = px(y.clamp(PAD - top, height - PAD - top - ROW));
    scroll.set_offset(offset);
}

fn offset(rows: &[Row], i: usize) -> f32 {
    PAD + i as f32 * ROW + rows.iter().take(i + 1).filter(|r| r.section).count() as f32 * DIVIDER
}
fn size(rows: &[Row]) -> f32 {
    offset(rows, rows.len()) + PAD
}
fn navigate(rows: &[Row], selected: Option<usize>, back: bool) -> Option<usize> {
    let n = rows.len();
    let start = selected.unwrap_or(if back { 0 } else { n.saturating_sub(1) });
    (1..=n)
        .map(|i| {
            if back {
                (start + n - i) % n
            } else {
                (start + i) % n
            }
        })
        .find(|&i| rows[i].enabled)
}
fn place(x: f32, y: f32, width: f32, height: f32, viewport: gpui::Size<Pixels>) -> (f32, f32) {
    (
        x.min(f32::from(viewport.width) - width - GAP).max(GAP),
        y.min(f32::from(viewport.height) - height - GAP).max(GAP),
    )
}
pub(super) fn web_link(raw: &str, block: &str) -> Option<String> {
    let mut url = url::Url::parse(raw).ok()?;
    if !matches!(url.scheme(), "http" | "https") {
        return None;
    }
    let pairs: Vec<_> = url
        .query_pairs()
        .filter(|(k, _)| k != "pane")
        .map(|(k, v)| (k.into_owned(), v.into_owned()))
        .collect();
    url.query_pairs_mut()
        .clear()
        .extend_pairs(pairs)
        .append_pair(
            "pane",
            &block.trim_start_matches("block:").to_ascii_lowercase(),
        );
    Some(url.into())
}
impl Menu {
    pub(super) fn motion_id(&self) -> menu_motion::Identity {
        menu_motion::Identity {
            opened: self.opened,
            anchor: self.anchor,
            kind: menu_motion::Kind::Tab,
            child: self.expanded.then(|| self.parent()),
            detail: self.nested.parent,
        }
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn pane_target(&self) -> Option<Uuid> {
        self.target.map(|target| target.pane)
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn showing_destinations(&self) -> bool {
        self.expanded
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn selected_title(&self) -> Option<&str> {
        let level = self.level();
        self.rows(level).get(self.selection(level)?).map(|r| r.title.as_str())
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn can_shift(&self) -> bool {
        self.root
            .iter()
            .any(|r| matches!(r.action, Action::Shift(_)) && r.enabled)
    }
    fn level(&self) -> Level {
        if self.nested.parent.is_some() {
            Level::Detail
        } else if self.expanded {
            Level::Child
        } else {
            Level::Root
        }
    }
    fn release(&mut self, button: MouseButton, position: Point<Pixels>) -> bool {
        self.press.release(button, position, self.anchor)
    }

    // Hover keeps the old child visible briefly to allow diagonal travel.
    // If a key arrives in that interval, follow the highlighted row instead
    // of sending the key to a branch the pointer has already left.
    fn keyboard_level(&mut self, position: Point<Pixels>) -> Level {
        self.last = position;
        self.travel = None;
        self.press = MenuPress::Idle;
        if self.expanded && self.selected != Some(self.parent()) {
            self.expand(false, false);
        } else if self.nested.parent.is_some() && self.sub != self.nested.parent {
            self.open_detail(None, false);
        }
        self.switch = None;
        self.nested.pending = None;
        self.level()
    }

    pub(super) fn type_select(&mut self, search: &mut settings_picker::Tracking, text: &str, w: &Window) {
        let level = self.keyboard_level(w.mouse_position());
        let labels: Vec<_> = self.rows(level).iter()
            .map(|row| if row.enabled { row.title.as_str() } else { "" })
            .collect();
        if let Some(i) = search.select_prefix(text, self.selection(level), &labels, Instant::now()) {
            self.set_selection(level, Some(i));
            self.reveal(level, w.viewport_size().height);
        }
    }

    fn set_selection(&mut self, level: Level, index: Option<usize>) {
        match level {
            Level::Root => self.selected = index,
            Level::Child => self.sub = index,
            Level::Detail => self.nested.selected = index,
        }
    }

    fn selection(&self, level: Level) -> Option<usize> {
        match level {
            Level::Root => self.selected,
            Level::Child => self.sub,
            Level::Detail => self.nested.selected,
        }
    }
    fn reveal(&self, level: Level, viewport: Pixels) {
        if let Some(index) = self.selection(level) {
            reveal_row(&self.scroll[level as usize], offset(self.rows(level), index), viewport);
        }
    }
    fn open_detail(&mut self, index: Option<usize>, keyboard: bool) {
        self.travel = None;
        self.scroll[Level::Detail as usize] = Default::default();
        self.nested = Nested {
            parent: index,
            ..Default::default()
        };
        if let Some(i) = index {
            self.sub = Some(i);
            if keyboard {
                self.nested.selected = navigate(self.rows(Level::Detail), None, false);
            }
        }
    }
    fn rows(&self, level: Level) -> &[Row] {
        if level == Level::Root {
            return &self.root;
        }
        if level == Level::Detail {
            return self
                .nested
                .parent
                .map(|i| self.rows(Level::Child)[i].children.as_slice())
                .unwrap_or(&[]);
        }
        match self.branch {
            Action::Groups => &self.groups.rows,
            Action::Toolbar(_) => &self.root[self.parent()].children,
            _ => &self.dest,
        }
    }
    fn parent(&self) -> usize {
        self.root
            .iter()
            .position(|r| r.action == self.branch)
            .unwrap_or(0)
    }
    fn expand(&mut self, show: bool, keyboard: bool) {
        // A newly opened branch starts at the top. Retain the parent's
        // viewport when closing a submenu or switching to its sibling.
        self.scroll[Level::Child as usize] = Default::default();
        self.scroll[Level::Detail as usize] = Default::default();
        self.travel = None;
        self.switch = None;
        self.nested = Default::default();
        self.expanded = show;
        self.sub = None;
        if show {
            self.selected = Some(self.parent());
            if keyboard {
                self.sub = navigate(self.rows(Level::Child), None, false);
            }
        }
    }
    pub(super) fn tick(&mut self, now: Instant) -> bool {
        let changed = self.finish_travel(now);
        if let Some((at, index)) = self.nested.pending {
            if now >= at {
                self.open_detail(index, false);
                return true;
            }
        }
        if let Some((at, branch)) = self.switch {
            if now >= at {
                if let Some(action) = branch {
                    self.branch = action;
                }
                self.expand(branch.is_some(), false);
                return true;
            }
        }
        changed
    }
    fn hover(&mut self, level: Level, i: usize, now: Instant) {
        let index = self.rows(level).get(i).filter(|r| r.enabled).map(|_| i);
        if level == Level::Detail {
            self.switch = None;
            self.selected = Some(self.parent());
            self.sub = self.nested.parent;
            self.nested.pending = None;
            self.nested.selected = index;
        } else if level == Level::Child {
            self.switch = None;
            self.selected = Some(self.parent());
            self.sub = index;
            self.nested.selected = None;
            let show = index.filter(|&i| !self.rows(level)[i].children.is_empty());
            if show == self.nested.parent {
                self.nested.pending = None;
            } else if !self
                .nested
                .pending
                .is_some_and(|(_, pending)| pending == show)
            {
                self.nested.pending = Some((now + HOVER, show));
            }
        } else {
            let closing_detail = self.nested.pending.filter(|(_, row)| row.is_none());
            self.nested.pending = None;
            let branch = index
                .map(|idx| self.root[idx].action)
                .filter(|a| a.branch());
            self.selected = index;
            self.sub = None;
            self.nested.selected = None;
            if self.expanded.then_some(self.branch) == branch {
                self.switch = None;
                if self.nested.parent.is_some() {
                    self.nested.pending = closing_detail.or(Some((now + HOVER, None)));
                }
            } else if self.switch.is_none_or(|(_, pending)| pending != branch) {
                // Keep the old panel mounted during the dwell. Its rows
                // and scroll offset still belong to the original branch.
                self.switch = Some((now + HOVER, branch));
            }
        }
    }
}
impl FugueWorkspace {
    pub(super) fn shift_tab(&mut self, sid: Uuid, tab: Uuid, delta: isize) {
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == sid) else {
            return;
        };
        let Some(to) = s
            .tabs
            .iter()
            .position(|t| t.id == tab)
            .and_then(|i| i.checked_add_signed(delta))
            .and_then(|i| s.tabs.get(i))
            .map(|t| t.id)
        else {
            return;
        };
        if let Err(e) = s.move_tab(tab, to) {
            self.status_toast = Some((e.to_string(), Instant::now()))
        }
    }
    pub(super) fn open_host_header_menu(
        &mut self,
        id: Option<Uuid>,
        title: &str,
        event: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use sidebar_hosts::HeaderCommand::*;
        if !self.accepts_session_header() || self.session_headers.moving() {
            return;
        }
        let mut root = vec![Row::new(Action::Machine(id, Create),
            format!("{} {}", self.tr("New Session on"), title), "session-plus", true, false)];
        if id.is_some() {
            for (cmd, label, glyph, section) in [
                (Edit, "Edit Host…", "edit", false),
                (Reconnect, "Reconnect", "reconnect", true),
                (Disconnect, "Disconnect Host", "disconnect", false),
                (Remove, "Remove Host", "trash", false),
            ] {
                root.push(Row::new(Action::Machine(id, cmd), self.tr(label), glyph, true, section));
            }
        }
        self.filter_focused = false;
        self.footer.dismiss();
        self.host_sections.hover = None;
        self.focus_handle.focus(w);
        self.context_menu(root, event, w, cx);
        cx.notify();
    }

    pub(super) fn open_offline_menu(
        &mut self,
        id: Uuid,
        event: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use sidebar_hosts::Command::*;
        if !self.accepts_session_header() || self.session_headers.moving() {
            return;
        }
        let row = |cmd, label, icon, section| {
            Row::new(
                Action::Offline(id, cmd),
                self.tr(label),
                icon,
                true,
                section,
            )
        };
        let root = vec![
            row(Reconnect, "Reconnect", "reconnect", false),
            row(Edit, "Edit Host…", "edit", false),
            row(Remove, "Remove Host", "trash", true),
        ];
        self.filter_focused = false;
        self.footer.dismiss();
        self.focus_handle.focus(w);
        self.context_menu(root, event, w, cx);
        cx.notify();
    }
    pub(super) fn open_session_menu(
        &mut self,
        id: Uuid,
        event: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use session_header::Command::*;
        if self.close_prompt.is_some() || self.paste_prompt.is_some() {
            return;
        }
        let Some(s) = self.sessions.iter().find(|s| s.id == id) else {
            return;
        };
        let row = |cmd, label, icon, enabled, section| {
            Row::new(
                Action::Header(id, cmd),
                self.tr(label),
                icon,
                enabled,
                section,
            )
        };
        let mut root = vec![
            row(NewTab, "New Tab in Session", "", true, false),
            row(Rename, "Rename Session…", "", true, true),
            row(
                Move(-1),
                "Move Session Up",
                "↑",
                self.can_shift_session(id, -1),
                true,
            ),
            row(
                Move(1),
                "Move Session Down",
                "↓",
                self.can_shift_session(id, 1),
                false,
            ),
        ];
        if s.remote_host_id.is_some() {
            let name = s
                .remote_host_name
                .as_deref()
                .unwrap_or(self.tr("Remote Host"));
            root.push(Row::new(
                Action::Header(id, NewOnHost),
                format!("{} {}", self.tr("New Session on"), name),
                "session-plus",
                true,
                true,
            ));
            root.push(row(EditHost, "Edit Host…", "edit", true, false));
            root.push(row(
                Disconnect,
                "Disconnect Host",
                "disconnect",
                true,
                false,
            ));
            root.push(row(Remove, "Remove Host", "trash", true, false));
        }
        let mut close = row(Close, "Close Session", "", true, true);
        if id == self.active_session {
            close.key = self.prefs.shortcuts.display(AppCommand::CloseSession, "");
        }
        root.push(close);
        self.filter_focused = false;
        self.focus_handle.focus(w);
        self.context_menu(root, event, w, cx);
        cx.notify();
    }
    // Capture a context press before the tab's drag, filtered selection
    // and Close handlers. Keep the row's owner even for an inactive session.
    pub(super) fn tab_context_down(
        &mut self,
        sid: Uuid,
        id: Uuid,
        event: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !header_context_click(event) {
            return;
        }
        cx.stop_propagation();
        let position = event.position;
        if self.close_prompt.is_some()
            || self.paste_prompt.is_some()
            || cx.has_active_drag()
            || self.resizing.is_some()
            || self.pane_drag.pressed()
            || !matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. } | ActiveOverlay::TabMenu(_)
            )
        {
            return;
        }
        let Some(s) = self.sessions.iter().find(|s| s.id == sid) else {
            return;
        };
        let Some(idx) = s.tabs.iter().position(|t| t.id == id) else {
            return;
        };
        let tab = &s.tabs[idx];
        let panes = tab.pane_ids();
        // Resolve the pane once on right-click. The icon order can change
        // while the menu is open, including during a server status request.
        let side = self.prefs.tab_style.is_sidebar();
        let slot = self.badge_slot(Some(tab), side);
        let pid = self.close_anchors.frame(id)
            .and_then(|frame| slot.icon_index(f32::from(position.x - frame.left())))
            .and_then(|index| tab.icon_panes(slot.count).get(index).copied())
            .unwrap_or(tab.focused_pane);
        let target = Target {
            session: sid,
            tab: id,
            pane: pid,
        };
        let current = self.active_session == sid;
        let can_move = !(side && !self.filter_query.trim().is_empty());
        let key = |command| {
            if current {
                self.prefs.shortcuts.display(command, "")
            } else {
                String::new()
            }
        };
        let mut root = vec![
            Row::new(Action::Rename, self.tr("Rename Tab…"), "", true, false),
            Row::new(
                Action::Mute(!tab.muted),
                self.tr(if tab.muted { "Unmute Tab" } else { "Mute Tab" }),
                if tab.muted { "unmute" } else { "mute" },
                true,
                false,
            ),
        ];
        let block = s.panes.get(&pid).and_then(|p| p.block_id.clone());
        let web = self
            .services
            .web()
            .filter(|web| web.enabled && s.remote_host_id.is_none())
            .and_then(|web| web.url.as_deref())
            .and_then(|raw| web_link(raw, block.as_deref()?));
        if web.is_some() {
            root.push(Row::new(
                Action::Web,
                self.tr("Copy Web Shell Link"),
                "link",
                true,
                false,
            ));
        }
        root.extend([
            Row::new(
                Action::Shift(-1),
                self.tr(if side { "Move Tab Up" } else { "Move Tab Left" }),
                if side { "↑" } else { "←" },
                can_move && idx > 0,
                true,
            )
            .key(key(AppCommand::MoveTab(-1))),
            Row::new(
                Action::Shift(1),
                self.tr(if side {
                    "Move Tab Down"
                } else {
                    "Move Tab Right"
                }),
                if side { "↓" } else { "→" },
                can_move && idx + 1 < s.tabs.len(),
                false,
            )
            .key(key(AppCommand::MoveTab(1))),
            Row::new(
                Action::Destinations,
                self.tr("Move Tab to"),
                "",
                true,
                false,
            ),
        ]);
        if panes.len() > 1 {
            let mut row = Row::new(
                Action::ClosePane,
                self.tr("Close Pane"),
                "×",
                s.panes.contains_key(&pid),
                true,
            );
            if s.selected_tab == id && pid == tab.focused_pane {
                row.key = key(AppCommand::ClosePane)
            }
            root.push(row)
        }
        root.push(
            Row::new(
                Action::CloseTab,
                self.tr("Close Tab"),
                "",
                true,
                panes.len() == 1,
            )
            .key(key(AppCommand::CloseTab)),
        );
        let mut dest = Vec::new();
        let mut in_other_windows = false;
        for (target, name) in self.tab_destinations(s, cx) {
            let other = matches!(target, host_palette::TabDestination::Elsewhere(..));
            let divider = other && !in_other_windows && !dest.is_empty();
            dest.push(Row::new(
                Action::Session(target), name.to_owned(),
                if other { "peer-window" } else { "" }, true, divider,
            ));
            in_other_windows = other;
        }
        dest.push(Row::new(
            Action::NewSession,
            self.tr("New Session"),
            "session-plus",
            s.tabs.len() > 1,
            !dest.is_empty(),
        ));
        dest.push(Row::new(
            Action::NewWindow,
            self.tr("New Window"),
            "window",
            self.can_present_tab(tab.id),
            false,
        ));
        let opened = Instant::now();
        let server = s.client.clone();
        self.chrome_press = None;
        self.tab_input.cancel_middle();
        self.tab_input.cancel_press();
        self.tab_preview.clear();
        // The overlay hides Close. Keep tracking the row, since Escape can dismiss
        // the menu without a pointer exit and a second GPUI hover notification.
        self.filter_focused = false;
        self.focus_handle.focus(w);
        self.remember_menu_find();
        self.overlay = ActiveOverlay::TabMenu(Menu {
            press: MenuPress::workspace_context(event.button, w, cx),
            nested: Default::default(),
            target: Some(target),
            anchor: position,
            last: position,
            root,
            dest,
            groups: Groups::default(),
            branch: Action::Destinations,
            selected: None,
            sub: None,
            expanded: false,
            switch: None,
            travel: None,
            web,
            opened,
            scroll: Default::default(),
        });
        cx.notify();
        if let (Some(server), Some(block)) = (server, block) {
            let group_server = server.clone();
            let group_block = block.clone();
            cx.spawn(async move |view, cx| {
                let Some(groups) = cx
                    .background_executor()
                    .spawn(async move { Groups::fetch(&group_server, group_block) })
                    .await
                else {
                    return;
                };
                let _ = view.update(cx, |v, cx| {
                    let ActiveOverlay::TabMenu(m) = &mut v.overlay else {
                        return;
                    };
                    if m.opened != opened || m.selected.is_some() || m.expanded {
                        return;
                    }
                    m.install_groups(groups, v.prefs.language);
                    cx.notify();
                });
            })
            .detach();
            // Query the owner, even if its settings window was never opened.
            // Late replies must never retarget an already highlighted command.
            cx.spawn(async move |view, cx| {
                let status = cx
                    .background_executor()
                    .spawn(async move {
                        let value = server
                            .call_rpc("webshell.status", serde_json::json!({}))
                            .ok()?;
                        serde_json::from_value::<crate::server_settings::Web>(value).ok()
                    })
                    .await;
                let Some(web) = status else { return };
                let link = web
                    .url
                    .as_deref()
                    .filter(|_| web.enabled)
                    .and_then(|raw| web_link(raw, &block));
                let _ = view.update(cx, |v, cx| {
                    let ActiveOverlay::TabMenu(m) = &mut v.overlay else {
                        return;
                    };
                    if m.opened != opened {
                        return;
                    }
                    let had = m.web.is_some();
                    m.web = link;
                    if had == m.web.is_some() {
                        return;
                    }
                    if m.selected.is_some() || m.expanded {
                        return;
                    }
                    if had {
                        m.root.remove(2);
                    } else {
                        m.root.insert(
                            2,
                            Row::new(
                                Action::Web,
                                v.prefs.language.text("Copy Web Shell Link"),
                                "link",
                                true,
                                false,
                            ),
                        );
                    }
                    cx.notify();
                });
            })
            .detach();
        }
    }
    pub(super) fn tab_menu_key(
        &mut self,
        key: &gpui::Keystroke,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::TabMenu(m) = &mut self.overlay else {
            return;
        };
        let level = m.keyboard_level(w.mouse_position());
        match key.key.as_str() {
            "escape" | "left" if level == Level::Detail => m.open_detail(None, false),
            "escape" | "left" if level == Level::Child => m.expand(false, false),
            "escape" => self.dismiss_app_menu(true),
            "right" => {
                if let Some(i) = m
                    .selection(level)
                    .filter(|&i| m.rows(level)[i].action.branch())
                {
                    self.apply_tab_menu(level, i, w, cx);
                }
            }
            "up" | "down" | "home" | "end" => {
                let back = matches!(key.key.as_str(), "up" | "end");
                let prev = if matches!(key.key.as_str(), "home" | "end") {
                    None
                } else {
                    m.selection(level)
                };
                let next = navigate(m.rows(level), prev, back);
                m.set_selection(level, next);
                m.reveal(level, w.viewport_size().height);
            }
            "enter" | "space" => {
                if let Some(i) = m.selection(level) {
                    self.apply_tab_menu(level, i, w, cx);
                }
            }
            _ => {}
        }
        cx.notify();
    }
    fn release_menu_row(
        &mut self,
        level: Level,
        i: usize,
        e: &MouseUpEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::TabMenu(m) = &mut self.overlay else { return };
        if m.release(e.button, e.position) {
            // Hit testing the release also covers a final coalesced move
            // and a row reached during diagonal submenu travel.
            self.apply_tab_menu(level, i, w, cx);
            cx.stop_propagation();
        }
    }

    fn apply_tab_menu(&mut self, level: Level, i: usize, w: &mut Window, cx: &mut Context<Self>) {
        let ActiveOverlay::TabMenu(m) = &mut self.overlay else {
            return;
        };
        let Some(action) = m.rows(level).get(i).filter(|r| r.enabled).map(|r| r.action) else {
            return;
        };
        if action.branch() {
            if level == Level::Child {
                m.open_detail(Some(i), true);
            } else {
                m.branch = action;
                m.expand(true, true);
            }
            m.reveal(m.level(), w.viewport_size().height);
            cx.notify();
            return;
        }
        if let Action::Machine(id, cmd) = action {
            self.dismiss_app_menu(true);
            self.header_command(id, cmd);
            cx.notify();
            return;
        }
        if let Action::Offline(id, cmd) = action {
            self.dismiss_app_menu(true);
            self.offline_command(id, cmd);
            cx.notify();
            return;
        }
        if let Action::Header(id, cmd) = action {
            self.dismiss_app_menu(true);
            self.apply_session_menu(id, cmd, w, cx);
            cx.notify();
            return;
        }
        if let Action::Toolbar(cmd) = action {
            self.dismiss_app_menu(true);
            self.apply_toolbar(cmd, w, cx);
            cx.notify();
            return;
        }
        let Some(Target { session, tab, pane }) = m.target else {
            return;
        };
        let link = m.web.take();
        let groups = std::mem::take(&mut m.groups);
        self.dismiss_app_menu(true);
        cx.notify();
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == session) else {
            return;
        };
        let Some(t) = s.tabs.iter().find(|t| t.id == tab) else {
            return;
        };
        match action {
            Action::Rename => {
                // Renaming a background tab in this session does not select it.
                // Across sessions, first reveal the owner just as a row click does.
                if self.active_session != session {
                    self.activate_sidebar_tab(session, tab);
                }
                self.blur_find();
                self.palette_return = None;
                self.open_value(ValuePage::Tab(tab), w);
            }
            Action::Mute(value) => {
                if let Err(error) = s.set_tab_muted(tab, value) {
                    self.status_toast = Some((error.to_string(), Instant::now()))
                }
            }
            Action::Web => {
                if t.pane_ids().contains(&pane) {
                    if let Some(link) = link {
                        self.copy_text(link, cx)
                    }
                }
            }
            Action::Shift(delta) => {
                if !self.prefs.tab_style.is_sidebar() || self.filter_query.trim().is_empty() {
                    self.shift_tab(session, tab, delta)
                }
            }
            Action::Session(dest) => self.move_to(tab, Some(dest), cx),
            Action::NewSession => self.move_to(tab, None, cx),
            Action::NewWindow => self.present_tab(tab, w, cx),
            Action::ClosePane => {
                let ids = t.pane_ids();
                if ids.len() > 1 && ids.contains(&pane) {
                    self.request_close(CloseScope::Pane(pane), w, cx)
                }
            }
            Action::CloseTab => self.request_close(CloseScope::Tab(tab), w, cx),
            Action::Unbind | Action::GroupNew | Action::GroupBind(_) => {
                if !t.pane_ids().contains(&pane) {
                    return;
                }
                let Some(block) = s.panes.get(&pane).and_then(|p| p.block_id.as_deref()) else {
                    return;
                };
                let Some(client) = s.client.clone() else {
                    return;
                };
                if let Some((method, params)) = groups.request(action, block) {
                    self.send_group_request(client, method, params, cx);
                }
            }
            Action::Header(..)
            | Action::Machine(..)
            | Action::Offline(..)
            | Action::Toolbar(_)
            | Action::Groups
            | Action::Destinations => {
                unreachable!()
            }
        }
    }
    pub(super) fn render_tab_menu(
        &self,
        m: &Menu,
        frame: menu_motion::Frame,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme();
        let live = frame.live;
        let viewport = w.viewport_size();
        let width = if matches!(m.root[0].action, Action::Header(..)) {
            if m.root.len() > 5 {
                278.
            } else {
                225.
            }
        } else if m
            .root
            .iter()
            .any(|r| matches!(r.action, Action::Toolbar(toolbar::Command::Customize)))
        {
            268.
        } else if m.target.is_none() {
            if m.root.len() == 2 {
                176.
            } else {
                208.
            }
        } else if self.tr("Close Tab") == "Close Tab" {
            308.
        } else {
            276.
        };
        let (x, y) = place(
            m.anchor.x.into(),
            m.anchor.y.into(),
            width,
            size(&m.root),
            viewport,
        );
        let child_w = 217.;
        let sub_x = if x + width + child_w > f32::from(viewport.width) - GAP {
            x - child_w + 2.
        } else {
            x + width - 2.
        };
        let (sx, sy) = place(
            sub_x,
            y + offset(&m.root, m.parent()) - PAD + f32::from(m.scroll[Level::Root as usize].offset().y),
            child_w,
            size(m.rows(Level::Child)),
            viewport,
        );
        let detail_w = if matches!(
            m.nested.parent.map(|i| m.rows(Level::Child)[i].action),
            Some(Action::Toolbar(toolbar::Command::PaneButtons))
        ) {
            244.
        } else {
            217.
        };
        let detail_x = if sx + child_w + detail_w > f32::from(viewport.width) - GAP
            || (sx < x && sx >= detail_w + GAP)
        {
            sx - detail_w + 2.
        } else {
            sx + child_w - 2.
        };
        let (dx, dy) = place(
            detail_x,
            sy + offset(m.rows(Level::Child), m.nested.parent.unwrap_or(0)) - PAD
                + f32::from(m.scroll[Level::Child as usize].offset().y),
            detail_w,
            size(m.rows(Level::Detail)),
            viewport,
        );
        let clipped = |level| size(m.rows(level)).min(f32::from(viewport.height) - GAP * 2.);
        let panel = |level: Level| {
            let edge = match level {
                Level::Root if m.expanded => Some(aim::Edge::new(
                    (x, width), (sx, sy, child_w), clipped(Level::Child),
                )),
                Level::Child if m.nested.parent.is_some() => Some(aim::Edge::new(
                    (sx, child_w), (dx, dy, detail_w), clipped(Level::Detail),
                )),
                _ => None,
            };
            let (left, top, width, id) = match level {
                Level::Root => (x, y, width, "tab-actions"),
                Level::Child => (sx, sy, child_w, "tab-destinations"),
                Level::Detail => (dx, dy, detail_w, "tab-detail"),
            };
            let rows = m.rows(level);
            let (has_checks, has_icons) = columns(rows);
            div()
                .absolute()
                .id(id)
                .opacity(frame.alpha[level as usize])
                .when(live, |d| d.occlude())
                .left(px(left))
                .top(px(top))
                .w(px(width))
                .max_h(viewport.height - px(GAP * 2.))
                .map(|d| frame.panel(d, &m.scroll[level as usize]))
                .rounded(px(11.))
                .bg(t.palette_surface())
                .shadow(t.palette_shadow())
                .border_1()
                .border_color(t.border_alpha(0.55))
                .p(px(PAD - 1.))
                .text_size(px(13.))
                .text_color(t.foreground)
                .when(live, |d| d.on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation()))
                .children(rows.iter().enumerate().map(|(i, row)| {
                    let active = m.selection(level) == Some(i);
                    let ink = if active {
                        t.accent_on_solid
                    } else if matches!(
                        row.action,
                        Action::Offline(_, sidebar_hosts::Command::Remove)
                        | Action::Machine(_, sidebar_hosts::HeaderCommand::Remove)
                    ) {
                        rgb(0xe44842).into()
                    } else {
                        t.foreground
                    };
                    let hint = if active { ink } else { t.secondary };
                    div()
                        .when(row.section, |d| {
                            d.child(div().mx(px(7.)).my(px(4.)).h(px(1.)).bg(t.fg_alpha(0.11)))
                        })
                        .child(
                            div()
                                .id((id, i))
                                .h(px(ROW))
                                .rounded(px(6.))
                                .flex()
                                .items_center()
                                .gap(px(6.))
                                .px(px(7.))
                                .text_color(ink)
                                .when(!row.enabled, |d| d.opacity(0.38))
                                .when(active, |d| d.bg(t.accent_solid))
                                .when(has_checks, |d| {
                                    d.child(
                                        div()
                                            .w(px(14.))
                                            .flex_shrink_0()
                                            .when(row.checked == Some(true), |d| d.children(icon("check", ink))),
                                    )
                                })
                                .when(has_icons, |d| {
                                    d.child(
                                        div()
                                            .w(px(17.))
                                            .flex_shrink_0()
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .children(icon(row.icon, ink)),
                                    )
                                })
                                .child(div().flex_1().min_w_0().truncate().child(row.title.clone()))
                                .when(!row.key.is_empty(), |d| {
                                    d.child(
                                        div()
                                            .flex_shrink_0()
                                            .text_size(px(12.))
                                            .text_color(hint)
                                            .child(row.key.clone()),
                                    )
                                })
                                .when(row.action.branch(), |d| {
                                    d.child(
                                        div()
                                            .w(px(14.))
                                            .flex()
                                            .items_center()
                                            .justify_center()
                                            .children(icon("chevron", ink)),
                                    )
                                })
                                .when(live, |d| {
                                    d.on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                                        if let ActiveOverlay::TabMenu(m) = &mut v.overlay {
                                            if e.position == m.last {
                                                return;
                                            }
                                            v.menu_keys = Default::default();
                                            m.point_at(level, i, e.position, edge, Instant::now());
                                            cx.stop_propagation();
                                            cx.notify();
                                        }
                                    }))
                                    .on_mouse_down(MouseButton::Left, cx.listener(|v, _, _w, cx| {
                                        if let ActiveOverlay::TabMenu(m) = &mut v.overlay {
                                            m.press = MenuPress::Primary;
                                            #[cfg(windows)]
                                            v.watch_control_press(_w, cx);
                                        }
                                        cx.stop_propagation();
                                    }))
                                    .on_mouse_up(MouseButton::Left, cx.listener(move |v, e, w, cx| {
                                        v.release_menu_row(level, i, e, w, cx);
                                    }))
                                    .on_mouse_up(MouseButton::Right, cx.listener(move |v, e, w, cx| {
                                        v.release_menu_row(level, i, e, w, cx);
                                    }))
                                }),
                        )
                }))
        };
        let mut layer = div().absolute().id("tab-menu-layer").inset_0();
        if live {
            layer = layer
                .occlude()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let ActiveOverlay::TabMenu(m) = &mut v.overlay {
                        if m.last == e.position {
                            return;
                        }
                        m.last = e.position;
                        v.menu_keys = Default::default();
                        m.travel = None;
                        m.switch = None;
                        m.selected = if m.expanded { Some(m.parent()) } else { None };
                        m.sub = m.nested.parent;
                        m.nested.pending = None;
                        m.nested.selected = None;
                        cx.notify();
                    }
                }));
            for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
                layer = layer.on_mouse_down(
                    button,
                    cx.listener(|v, _, _, cx| {
                        v.dismiss_app_menu(true);
                        cx.stop_propagation();
                        cx.notify();
                    }),
                );
            }
        }
        let mut layer = layer.child(panel(Level::Root));
        if m.expanded {
            layer = layer.child(panel(Level::Child))
        }
        if m.nested.parent.is_some() {
            layer = layer.child(panel(Level::Detail))
        }
        layer.into_any_element()
    }
}
pub(super) fn icon(key: &'static str, ink: Hsla) -> Option<gpui::AnyElement> {
    let path = match key {
        "mention" => "M10.5 5V9C10.5 12.5 15 11.3 15 7.5C15 3.8 12.1 1.5 8.5 1.5C4 1.5 1.3 4.5 1.3 8.2C1.3 12.9 5.6 15.8 10.5 14.2M10.5 7.8C10.5 4.1 5.2 4.2 5.2 8C5.2 12.1 10.5 11.4 10.5 7.8",
        "paperclip" => "M12.9 7.1L6.7 13.3C3.3 16.7 -1.2 12.2 2.2 8.8L9 2C11.9 -0.9 16 3.2 13.1 6.1L6.4 12.8M6.4 12.8C4.6 14.6 2.2 12.2 4 10.4L10.2 4.2",
        "plusminus" => "M2 5H14M8 1V9M2 13H14",
        "slash-circle" => "M12.6 3.4L3.4 12.6M8 1.3C16.9 1.3 16.9 14.7 8 14.7C-0.9 14.7 -0.9 1.3 8 1.3Z",
        "tabs-above" | "tabs-left" | "tabs-right" | "pane-grid" | "pane-compact" => {
            return Some(crate::chrome::toolbar::sized_glyph(key, ink, true, 17.).into_any_element());
        }
        "globe" | "globe-plus" | "◉" | "⌘" | "+" | "◧" | "session-plus" | "◫" | "⬓" | "float"
        | "branch" | "reconnect" | "minimize" => return Some(symbol(key, ink).into_any_element()),
        "zoom" => "M2 6V2H6M2 2L6 6M10 10L14 14M10 14H14V10",
        "paperplane" => "M1 7L15 1L9 15L7 9ZM7 9L15 1",
        "link-plus" => "M6 6L9 3C13 -1 18 4 13 8L12 9M9 10L6 13C2 17 -2 12 3 8L5 6M5.5 10.5L10.5 5.5M13 10V15M10.5 12.5H15.5",
        "return-findings" => "M6.8 4.2L4 7L6.8 9.8M4 7H8.5Q12 7 12 10.5V11",
        "scope" => "M8 2C16 2 16 14 8 14C0 14 0 2 8 2ZM8 0V4M8 12V16M0 8H4M12 8H16M7.5 8H8.5",
        "reset-terminal" => "M2 3V7H6M2 7C3 0 14 0 14 8C14 15 6 16 3 12",
        "restore-pane" => "M1 1L6 6M6 2V6H2M15 15L10 10M14 10H10V14",
        "edit" => "M2 14L3 10L12 1L15 4L6 13ZM10 3L13 6",
        "disconnect" => "M2 2L14 14M5 8H3L5 5M7 3L9 1L8 6H13L11 9M9 11L6 15L7 10",
        "trash" => "M2 4H14M6 4V2H10V4M4 4L5 14H11L12 4M7 7V11M9 7V11",
        "download" => "M8 1C17.3 1 17.3 15 8 15C-1.3 15 -1.3 1 8 1ZM8 4V11M5 8L8 11L11 8",
        "folder" => "M1 4Q1 2 3 2H6L8 4H14Q15 4 15 6V12Q15 14 13 14H3Q1 14 1 12ZM1 6H15",
        "pin" => "M5 2L14 11M6 3L4 7L2 8L8 14L9 12L13 10M5 11L1 15",
        "unpin" => "M6 2L14 10M4 6L2 8L8 14L10 12M5 11L1 15M1 1L15 15",
        "check" => "M2 8L6 12L14 3",
        "mute" => "M2 6H5L9 2V14L5 10H2ZM11.5 4Q14 7 12 10M2 1L15 14",
        "unmute" => "M2 6H5L9 2V14L5 10H2ZM11.5 5Q14 8 11.5 11M13.5 3Q17 8 13.5 13",
        "link" => "M6 6L9 3C13 -1 18 4 13 8L11 10M10 10L7 13C3 17 -2 12 3 8L5 6M5.5 10.5L10.5 5.5",
        "×" => "M3 3L13 13M13 3L3 13",
        "chevron" => "M6 3L11 8L6 13",
        "session-stack" => "M5 1H11M3 3.5H13M2.5 6H13.5Q15 6 15 7.5V13Q15 14.5 13.5 14.5H2.5Q1 14.5 1 13V7.5Q1 6 2.5 6Z",
        "laptop" => "M2 12V4Q2 3 3 3H13Q14 3 14 4V12M1 12H15M2 13H14",
        "change-session" => "M4 6H12L9.5 3.5M12 10H4L6.5 12.5",
        "close-session" => "M5 5L11 11M5 11L11 5",
        "close-window" => "M3 2.75H13Q15 2.75 15 4.75V11.25Q15 13.25 13 13.25H3Q1 13.25 1 11.25V4.75Q1 2.75 3 2.75ZM6 6L10 10M6 10L10 6",
        "peer-window" => "M2.5 2H13.5Q15 2 15 3.5V12.5Q15 14 13.5 14H2.5Q1 14 1 12.5V3.5Q1 2 2.5 2ZM1 5.5H15",
        "window" => "M13 8V3H1V13H7M1 6H13M12 9V15M9 12H15",
        "＋" => "M12 8V2H1V12H7M12 9V15M9 12H15M3 14H7",
        "↑" => "M8 12V4M5 7L8 4L11 7",
        "↓" => "M8 4V12M5 9L8 12L11 9",
        "←" => "M12 8H4M7 5L4 8L7 11",
        "→" => "M4 8H12M9 5L12 8L9 11",
        _ => return None,
    };
    let outline = if key == "return-findings" {
        r#"<circle cx="8" cy="8" r="7.15"/>"#
    } else if matches!(key, "↑" | "↓" | "←" | "→" | "change-session" | "close-session") {
        r#"<rect x="1.25" y="1.25" width="13.5" height="13.5" rx="3"/>"#
    } else {
        ""
    };
    let hex = crate::theme::hex(ink);
    let svg = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 16 16"><g fill="none" stroke="#{hex:06x}" stroke-width="1.35" stroke-linecap="round" stroke-linejoin="round">{outline}<path d="{path}"/></g></svg>"##
    );
    Some(
        server_ui::svg_image(svg.into_bytes())
            .size(px(if key == "chevron" { 12. } else { 15. }))
            .into_any_element(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    fn rows() -> Vec<Row> {
        vec![
            Row::new(Action::Shift(-1), "up", "", false, false),
            Row::new(Action::Shift(1), "down", "", true, false),
            Row::new(Action::Destinations, "Move", "", true, true),
            Row::new(Action::CloseTab, "close", "", false, true),
        ]
    }
    #[test]
    fn menu_columns_are_independent_at_each_level() {
        let mut items = rows();
        assert_eq!(columns(&items), (false, false));
        items[0].checked = Some(false);
        assert_eq!(columns(&items), (true, false));
        items[2].children = rows();
        items[2].children[1].icon = "tabs-left";
        assert_eq!(columns(&items[2].children), (false, true));
        assert_eq!(columns(&items), (true, false));
        items[3].icon = "pane-grid";
        assert_eq!(columns(&items), (true, true));
    }
    #[test]
    fn wraps_around_unavailable_actions() {
        let mut items = rows();
        assert_eq!(navigate(&items, None, false), Some(1));
        assert_eq!(navigate(&items, None, true), Some(2));
        assert_eq!(navigate(&items, Some(2), false), Some(1));
        assert_eq!(navigate(&items, Some(1), true), Some(2));
        for item in &mut items {
            item.enabled = false;
        }
        assert_eq!(navigate(&items, None, true), None);
        assert_eq!(navigate(&[], None, false), None);
    }
    #[test]
    fn menu_geometry_includes_sections_and_viewport_inset() {
        let items = rows();
        assert_eq!(size(&items), 128.);
        assert_eq!(offset(&items, 2), 64.);
        assert_eq!(
            place(
                745.,
                410.,
                288.,
                size(&items),
                gpui::size(px(760.), px(440.))
            ),
            (466., 306.)
        );
    }
    #[test]
    fn keyboard_scroll_keeps_padding_and_moves_only_as_far_as_needed() {
        let scroll = gpui::ScrollHandle::new();
        let height = px(440.);
        reveal_row(&scroll, 514., height);
        assert_eq!(scroll.offset().y, px(-116.));
        reveal_row(&scroll, 489., height);
        assert_eq!(scroll.offset().y, px(-116.));
        reveal_row(&scroll, 80., height);
        assert_eq!(scroll.offset().y, px(-75.));
        reveal_row(&scroll, PAD, height);
        assert_eq!(scroll.offset().y, px(0.));
    }

    #[test]
    fn web_link_uses_original_block_and_preserves_other_queries() {
        let link = web_link(
            "https://example.invalid/s?pane=other&foo=2&pane=old#home",
            "block:A1B2",
        )
        .unwrap();
        assert_eq!(link, "https://example.invalid/s?foo=2&pane=a1b2#home");
        assert_eq!(web_link("file:///local", "block:a"), None);
    }
    fn sample_menu(now: Instant) -> Menu {
        Menu {
            press: MenuPress::Idle,
            nested: Default::default(),
            target: Some(Target {
                session: Uuid::nil(),
                tab: Uuid::nil(),
                pane: Uuid::nil(),
            }),
            anchor: Default::default(),
            last: Default::default(),
            root: rows(),
            dest: rows(),
            groups: Groups::default(),
            branch: Action::Destinations,
            selected: None,
            sub: None,
            expanded: false,
            switch: None,
            travel: None,
            web: None,
            opened: now,
            scroll: Default::default(),
        }
    }
    #[test]
    fn context_release_requires_the_opening_button_and_travel_once() {
        let mut m = sample_menu(Instant::now());
        let p = |x| gpui::point(px(x), px(0.));
        for (button, other) in [(MouseButton::Left, MouseButton::Right),
                                (MouseButton::Right, MouseButton::Left)] {
            m.press = MenuPress::Context(button, None);
            assert!(!m.release(button, p(4.)));
            assert!(!m.release(button, p(45.)));
            m.press = MenuPress::Context(button, None);
            assert!(!m.release(other, p(45.)));
            assert!(m.release(button, p(45.)));
            assert!(!m.release(button, p(45.)));
            m.press = MenuPress::Context(button, None);
            m.keyboard_level(p(40.));
            assert!(!m.release(button, p(45.)));
        }
        m.press = MenuPress::Primary;
        assert!(!m.release(MouseButton::Middle, p(0.)));
        assert!(m.release(MouseButton::Left, p(0.)));
    }

    #[cfg(windows)]
    #[test]
    fn interrupted_context_rejects_queued_up_and_spares_new_input() {
        let mut m = sample_menu(Instant::now());
        let end = gpui::point(px(48.), px(12.));
        for button in [MouseButton::Left, MouseButton::Right] {
            let mut live = None;
            let _cancel = crate::chrome::capture_buttons(1, button, &mut live);
            m.press = MenuPress::Context(button, live);
            let mut next = None;
            let _next = crate::chrome::capture_buttons(2, button, &mut next);
            assert!(!m.release(button, end));
            assert!(m.press.interrupted());
            m.keyboard_level(end);
            assert!(!m.press.interrupted());
            assert!(!m.release(button, end));
            m.press = MenuPress::Context(button, next);
            assert!(m.release(button, end));
        }
    }

    #[test]
    fn diagonal_travel_protects_both_directions_then_commits_the_last_row() {
        let now = Instant::now();
        let p = |x, y| gpui::point(px(x), px(y));
        for (left, start, via, end) in [(400., 170., 235., 320.), (-100., 335., 270., 190.)] {
            let mut m = sample_menu(now);
            m.root.push(Row::new(Action::Groups, "Groups", "", true, false));
            m.expand(true, false);
            m.last = p(start, 155.);
            let edge = Some(aim::Edge::new((100., 300.), (left, 10., 200.), 320.));
            m.point_at(Level::Root, 1, p(via, 135.), edge, now);
            assert_eq!(m.selected, Some(2));
            assert!(m.tracking_row(Level::Root, 1));
            m.point_at(Level::Root, 4, p(end, 120.), edge, now + HOVER);
            assert_eq!(m.selected, Some(2));
            assert!(m.tracking_row(Level::Root, 4));
            assert!(!m.tracking_row(Level::Root, 2));
            assert!(m.tick(now + HOVER * 2));
            assert_eq!(m.selected, Some(4));
            assert_eq!(m.branch, Action::Groups);
            assert!(m.expanded);
        }
    }

    #[test]
    fn moving_away_or_using_keys_cancels_pointer_grace() {
        let now = Instant::now();
        let mut m = sample_menu(now);
        m.expand(true, false);
        let p = |x, y| gpui::point(px(x), px(y));
        m.last = p(200., 150.);
        let edge = Some(aim::Edge::new((100., 300.), (400., 100., 200.), 120.));
        m.point_at(Level::Root, 1, p(310., 128.), edge, now);
        assert!(m.travel.is_some());
        assert!(m.keyboard_level(m.last) == Level::Child);
        assert!(!m.tick(now + HOVER * 3));
        assert!(m.expanded);
        m.point_at(Level::Root, 1, p(321., 100.), edge, now + HOVER * 4);
        assert_eq!(m.selected, Some(1)); // heading above the visible panel
        assert!(m.tick(now + HOVER * 5));
        assert!(!m.expanded);
        m.expand(true, false);
        m.last = p(200., 150.);
        m.point_at(Level::Root, 1, p(310., 128.), edge, now);
        m.point_at(Level::Root, 1, p(280., 127.), edge, now);
        assert_eq!(m.selected, Some(1));
        assert!(m.travel.is_none());
    }

    #[test]
    fn hovering_a_sibling_keeps_the_old_list_until_dwell_or_entry() {
        let now = Instant::now();
        let mut m = sample_menu(now);
        m.root.push(Row::new(Action::Groups, "Groups", "", true, false));
        m.expand(true, false);
        let scroll = &m.scroll[Level::Child as usize];
        scroll.set_offset(gpui::point(px(0.), px(-90.)));
        m.hover(Level::Root, 4, now);
        assert!(m.expanded);
        assert_eq!(m.branch, Action::Destinations);
        m.hover(Level::Child, 1, now + HOVER / 2);
        assert!(!m.tick(now + HOVER));
        assert_eq!(m.scroll[Level::Child as usize].offset().y, px(-90.));
        m.hover(Level::Root, 4, now + HOVER);
        assert!(m.tick(now + HOVER * 2));
        assert_eq!(m.branch, Action::Groups);
        assert_eq!(m.scroll[Level::Child as usize].offset().y, px(0.));
    }

    #[test]
    fn detail_entry_restores_both_ancestors_and_return_closes_only_detail() {
        let now = Instant::now();
        let mut m = sample_menu(now);
        m.dest[1].children = rows();
        m.expand(true, false);
        m.open_detail(Some(1), true);
        m.hover(Level::Root, 1, now);
        m.hover(Level::Detail, 2, now);
        assert!(!m.tick(now + HOVER));
        assert_eq!((m.selected, m.sub, m.nested.selected), (Some(2), Some(1), Some(2)));
        m.hover(Level::Root, 2, now + HOVER);
        m.hover(Level::Root, 2, now + HOVER + HOVER / 2);
        assert!(m.tick(now + HOVER * 2));
        assert!(m.expanded && m.nested.parent.is_none());
    }

    #[test]
    fn moving_between_rows_cancels_delayed_submenu() {
        let now = Instant::now();
        let mut m = sample_menu(now);
        m.hover(Level::Root, 2, now);
        assert!(!m.tick(now + HOVER / 2));
        m.hover(Level::Root, 1, now + HOVER / 2);
        assert!(!m.tick(now + HOVER));
        m.hover(Level::Root, 2, now + HOVER);
        assert!(m.tick(now + HOVER * 2));
        m.hover(Level::Root, 1, now + HOVER * 2);
        m.press = MenuPress::Primary;
        assert!(m.keyboard_level(Default::default()) == Level::Root);
        assert!(m.press == MenuPress::Idle && !m.expanded && m.switch.is_none());
        assert_eq!(m.selected, Some(1));
        m.expand(true, false);
        m.hover(Level::Root, 1, now + HOVER * 2);
        m.hover(Level::Child, 1, now + HOVER * 2);
        assert!(!m.tick(now + HOVER * 3));
        assert!(m.expanded);
        assert_eq!((m.selected, m.sub), (Some(2), Some(1)));
        let child = Level::Child as usize;
        let detail = Level::Detail as usize;
        m.scroll[child].set_offset(gpui::point(px(0.), px(-120.)));
        m.open_detail(Some(1), false);
        m.scroll[detail].set_offset(gpui::point(px(0.), px(-80.)));
        m.open_detail(None, false);
        assert_eq!(m.scroll[detail].offset().y, px(0.));
        assert_eq!(m.scroll[child].offset().y, px(-120.));
        m.expand(false, false);
        m.expand(true, true);
        assert_eq!(m.sub, Some(1));
        assert_eq!(m.scroll[child].offset().y, px(0.));
    }
}
