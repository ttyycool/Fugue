//! Context actions have their own target. A background click, including on
//! the pinned copy, must never retarget the conversation or the active PTY.
use super::*;
use host_palette::TabDestination;
use std::path::{Path, PathBuf};

pub(super) fn pins_path() -> PathBuf {
    path().with_file_name("agents-pins.json")
}
pub(super) fn load_pins(file: &Path) -> HashSet<Key> {
    std::fs::read(file)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}
fn save_pins(file: &Path, pins: &HashSet<Key>) -> std::io::Result<()> {
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir)?;
    }
    std::fs::write(file, serde_json::to_vec(pins)?)
}
pub(super) fn pin(ink: Hsla, size: f32) -> impl IntoElement {
    let hex = crate::theme::hex(ink);
    let svg = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 16 16"><path fill="#{hex:06x}" d="M8 1Q9 0 10 1L15 6Q16 7 15 8L13 8 9 12 9 15 5.7 11.7 1 15 4.3 10.3 1 7 4 7 8 3Z"/></svg>"##
    );
    server_ui::svg_image(svg.into_bytes())
        .size(px(size))
        .opacity(ink.a)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Action {
    Rename,
    Mute(bool),
    Web,
    Shift(isize),
    Destinations,
    Move(Option<TabDestination>),
    Focus,
    Pin,
    Copy,
    Reveal,
    ClosePane,
    CloseTab,
    NewTab,
    RenameSession,
    ShiftSession(isize),
    CloseSession,
    AddHost,
    CreateOn(Option<Uuid>),
    Reconnect(Uuid),
    EditHost(Uuid),
    Peer(Uuid, bool),
    RemoveHost(Uuid),
}
use Action::*;
struct Item {
    action: Action,
    title: String,
    icon: &'static str,
    divider: bool,
    enabled: bool,
}
impl Item {
    fn new(action: Action, title: impl Into<String>, icon: &'static str) -> Self {
        Self {
            action,
            title: title.into(),
            icon,
            divider: false,
            enabled: true,
        }
    }
    fn group(mut self) -> Self {
        self.divider = true;
        self
    }
    fn enabled(mut self, enabled: bool) -> Self {
        self.enabled = enabled;
        self
    }
}

#[derive(Clone, Copy)]
pub(super) struct EditTarget {
    key: Key,
    session: Uuid,
    tab: Uuid,
    copy: bool,
    group: bool,
}
impl EditTarget {
    fn new(r: &Row, copy: bool, group: bool) -> Self {
        Self {
            key: r.key,
            session: r.session,
            tab: r.tab,
            copy,
            group,
        }
    }
    fn matches(self, r: &Row) -> bool {
        r.session == self.session
            && r.key.host == self.key.host
            && (self.group || (self.key == r.key && self.tab == r.tab))
    }
}
pub(super) struct Menu {
    target: Option<EditTarget>,
    source: Option<(
        SessionSource,
        Vec<(Uuid, server_ui::HostTarget)>,
    )>,
    pos: Point<Pixels>,
    last: Point<Pixels>,
    root: Vec<Item>,
    child: Vec<Item>,
    selected: Option<usize>,
    sub: Option<usize>,
    expanded: bool,
    directory: Option<String>,
    web: Option<String>,
    scroll: [ScrollHandle; 2],
    press: MenuPress,
    search: settings_picker::Tracking,
    fade: [menu_motion::Fade; 2],
    pending: Option<(Instant, bool)>,
    travel: Option<(Instant, Point<Pixels>, Option<usize>)>,
}

impl Menu {
    fn new(pos: Point<Pixels>, press: MenuPress, root: Vec<Item>, child: Vec<Item>) -> Self {
        let mut fade = [menu_motion::Fade::default(); 2];
        fade[0].transition(Instant::now());
        Self {
            target: None,
            source: None,
            pos,
            last: pos,
            root,
            child,
            selected: None,
            sub: None,
            expanded: false,
            directory: None,
            web: None,
            scroll: Default::default(),
            press,
            search: Default::default(),
            fade,
            pending: None,
            travel: None,
        }
    }

    fn parent(&self) -> Option<usize> {
        self.root
            .iter()
            .position(|r| r.enabled && r.action == Destinations)
    }

    fn expand(&mut self, open: bool, now: Instant) {
        self.pending = None;
        self.travel = None;
        if self.expanded != open {
            self.fade[1].transition(now);
            self.expanded = open;
        }
        self.sub = None;
    }

    fn keyboard(&mut self, pos: Point<Pixels>) {
        self.press = MenuPress::Idle;
        self.last = pos;
        self.pending = None;
        self.travel = None;
        if self.expanded && self.selected != self.parent() {
            self.expand(false, Instant::now());
        }
    }

    fn reveal(&self, viewport: Pixels) {
        let child = self.expanded;
        let (items, index) = if child {
            (&self.child, self.sub)
        } else {
            (&self.root, self.selected)
        };
        if let Some(i) = index {
            tab_menu::reveal_row(&self.scroll[child as usize], offset(items, i), viewport);
        }
    }

    fn type_select(&mut self, text: &str, now: Instant) {
        let (items, index) = if self.expanded {
            (&self.child, &mut self.sub)
        } else {
            (&self.root, &mut self.selected)
        };
        let labels: Vec<_> = items
            .iter()
            .map(|r| if r.enabled { r.title.as_str() } else { "" })
            .collect();
        if let Some(i) = self.search.select_prefix(text, *index, &labels, now) {
            *index = Some(i);
        }
    }

    fn hover(&mut self, row: Option<usize>, now: Instant) {
        self.selected = row;
        self.sub = None;
        let open = row.is_some() && row == self.parent();
        if open == self.expanded {
            self.pending = None;
        } else if self.pending.is_none_or(|(_, pending)| pending != open) {
            self.pending = Some((now + tab_menu::HOVER, open));
        }
    }

    fn point_at(
        &mut self,
        child: bool,
        row: Option<usize>,
        pos: Point<Pixels>,
        edge: Option<tab_menu::aim::Edge>,
        now: Instant,
    ) {
        if pos == self.last {
            return;
        }
        let last = std::mem::replace(&mut self.last, pos);
        self.search = Default::default();
        let travel = self.travel.take();
        if child && self.expanded {
            self.selected = self.parent();
            self.sub = row.filter(|&i| self.child[i].enabled);
            self.pending = None;
            return;
        }
        if self.expanded && self.selected == self.parent() && row != self.selected {
            let (start, origin, _) = travel.unwrap_or((now, last, None));
            if now < start + tab_menu::aim::GRACE
                && edge.is_some_and(|e| e.towards(origin, last, pos))
            {
                self.travel = Some((start, origin, row));
                self.pending = None;
                return;
            }
        }
        self.hover(row.filter(|&i| self.root[i].enabled), now);
    }

    fn advance(&mut self, now: Instant, live: bool, animate: bool) -> bool {
        if live {
            if let Some((start, _, row)) = self.travel.filter(|t| now >= t.0 + tab_menu::aim::GRACE)
            {
                self.travel = None;
                self.hover(row.filter(|&i| self.root[i].enabled), start);
            }
            if let Some((deadline, open)) = self.pending.filter(|p| now >= p.0) {
                self.expand(open, deadline);
            }
        }
        let root = self.fade[0].tick(now, live, animate);
        let child = self.fade[1].tick(now, live && self.expanded, animate);
        root || child || (live && (self.pending.is_some() || self.travel.is_some()))
    }
}

impl Sidebar {
    pub(in crate::workspace_view::deck) fn menu_open(&self) -> bool {
        self.menu.is_some()
    }

    pub(in crate::workspace_view::deck) fn reset_menu(&mut self) {
        self.menu = None;
        self.retiring_menu = None;
    }

    fn retire(&mut self, mut menu: Menu) {
        if self.animate && self.foreground {
            let now = Instant::now();
            for fade in &mut menu.fade {
                fade.transition(now);
            }
            self.retiring_menu = Some(menu);
        }
    }

    fn dismiss_menu(&mut self) {
        if let Some(menu) = self.menu.take() {
            self.retire(menu);
        }
    }

    pub(super) fn tick_menu(&mut self, now: Instant, w: &mut Window) {
        if let Some(m) = &mut self.menu {
            self.retiring_menu = None;
            if m.advance(now, true, self.animate) {
                w.request_animation_frame();
            }
        } else if let Some(m) = &mut self.retiring_menu {
            if m.advance(now, false, self.animate) {
                w.request_animation_frame();
            } else {
                self.retiring_menu = None;
            }
        }
    }
}

fn next(rows: &[Item], at: Option<usize>, back: bool) -> Option<usize> {
    let n = rows.len();
    let start = at.unwrap_or(if back { 0 } else { n.saturating_sub(1) });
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
fn text(zh: bool, cn: &'static str, en: &'static str) -> &'static str {
    if zh {
        cn
    } else {
        en
    }
}
fn tab_items(
    zh: bool,
    pinned: bool,
    muted: Option<bool>,
    web: bool,
    dir: bool,
    local: bool,
    split: bool,
    up: bool,
    down: bool,
) -> Vec<Item> {
    let t = |cn, en| text(zh, cn, en);
    let mut rows = vec![Item::new(
        Action::Rename,
        t("重命名标签页…", "Rename Tab…"),
        "",
    )];
    if let Some(muted) = muted {
        rows.push(if muted {
            Item::new(Mute(false), t("取消静音标签页", "Unmute Tab"), "unmute")
        } else {
            Item::new(Mute(true), t("静音标签页", "Mute Tab"), "mute")
        });
    }
    if web {
        rows.push(Item::new(
            Web,
            t("复制 Web Shell 链接", "Copy Web Shell Link"),
            "link",
        ));
    }
    rows.extend([
        Item::new(Shift(-1), t("上移标签页", "Move Tab Up"), "↑")
            .group()
            .enabled(up),
        Item::new(Shift(1), t("下移标签页", "Move Tab Down"), "↓").enabled(down),
        Item::new(Destinations, t("将标签页移到", "Move Tab to"), ""),
        Item::new(
            Focus,
            t("在 Terminal 中聚焦", "Focus in Terminal"),
            "peer-window",
        )
        .group(),
        if pinned {
            Item::new(Pin, t("取消置顶", "Unpin"), "unpin")
        } else {
            Item::new(Pin, t("置顶标签页", "Pin Tab"), "pin")
        },
    ]);
    if dir {
        rows.push(Item::new(
            Copy,
            t("复制工作目录", "Copy Working Directory"),
            "copy",
        ));
        if local {
            rows.push(Item::new(
                Reveal,
                t("在文件资源管理器中显示", "Show in File Explorer"),
                "folder",
            ));
        }
    }
    if split {
        rows.push(Item::new(ClosePane, t("关闭窗格", "Close Pane"), "×").group());
    }
    let close = Item::new(CloseTab, t("关闭标签页", "Close Tab"), "");
    rows.push(if split { close } else { close.group() });
    rows
}
// A context-menu step and a drag operate on the same real sessions.
// A collapsed session still occupies a slot. Draft-only sections, pinned
// copies, shell-only sessions and sessions on other hosts do not.
#[derive(Default)]
struct SessionMoves {
    order: Vec<Uuid>,
    source: Option<usize>,
}
impl SessionMoves {
    fn listed(ids: impl IntoIterator<Item = Uuid>, selected: Uuid) -> Self {
        let mut seen = HashSet::new();
        let order: Vec<_> = ids.into_iter().filter(|id| seen.insert(*id)).collect();
        let source = order.iter().position(|id| *id == selected);
        Self { order, source }
    }
    fn step(&self, delta: isize) -> Option<(usize, usize)> {
        let source = self.source?;
        let dest = source.checked_add_signed(delta)?;
        (dest < self.order.len() && delta.unsigned_abs() == 1).then_some((source, dest))
    }
}
impl Agents {
    fn session_moves(&self, row: &Row) -> SessionMoves {
        if self.side.filtering() || self.side.active {
            return SessionMoves::default();
        }
        SessionMoves::listed(
            self.rows
                .iter()
                .filter(|r| {
                    r.key.host == row.key.host
                        && r.window.window_id() == row.window.window_id()
                        && !self.pending.contains(r.key)
                })
                .map(|r| r.session),
            row.session,
        )
    }
    pub(super) fn pinned_rows(&self) -> Vec<usize> {
        if self.side.active || self.side.filtering() || self.side.pinned.is_empty() {
            return vec![];
        }
        self.rows
            .iter()
            .enumerate()
            .filter_map(|(i, r)| self.side.pinned.contains(&r.key).then_some(i))
            .collect()
    }
    pub(super) fn pinned_height(&self) -> f32 {
        let n = self.pinned_rows().len();
        if n == 0 {
            0.
        } else {
            HEAD + hosts::HOST_GAP + NORMAL * n as f32
        }
    }
    pub(in crate::workspace_view::deck) fn clear_rename(&mut self) {
        self.drop_rename_input();
        self.side.rename = None;
    }
    pub(in crate::workspace_view::deck) fn side_renaming(&self) -> bool {
        self.side.rename.is_some()
    }
    pub(super) fn renaming_row(&self, key: Key, copy: bool) -> bool {
        self.side
            .rename
            .is_some_and(|r| !r.group && r.copy == copy && r.key == key)
    }
    pub(super) fn renaming_group(&self, id: Section) -> bool {
        self.side
            .rename
            .is_some_and(|r| r.group && id == Section::Session(r.key.host, r.session))
    }
    pub(in crate::workspace_view::deck) fn rename_target(&self) -> Option<(Row, bool)> {
        match self.side.rename {
            None => Some((self.current()?.clone(), false)),
            Some(r) => Some((
                self.rows.iter().find(|row| r.matches(row))?.clone(),
                r.group,
            )),
        }
    }
    pub(in crate::workspace_view::deck) fn reconcile_sidebar_menu(&mut self) {
        let live = |target: EditTarget| {
            self.rows.iter().any(|r| {
                target.matches(r) && (target.group || Section::of(r, self.side.active).is_some())
            })
        };
        if self
            .side
            .menu
            .as_ref()
            .and_then(|m| m.target)
            .is_some_and(|t| !live(t))
        {
            self.side.menu = None;
        }
        // An external reorder can leave the same target under an open menu.
        // Recompute both bounds and clear any highlight that is now disabled.
        if let Some(row) = self
            .side
            .menu
            .as_ref()
            .and_then(|m| m.target)
            .filter(|t| t.group)
            .and_then(|t| self.rows.iter().find(|r| t.matches(r)))
        {
            let moves = self.session_moves(row);
            if let Some(m) = self.side.menu.as_mut() {
                for (i, item) in m.root.iter_mut().enumerate() {
                    if let ShiftSession(delta) = item.action {
                        item.enabled = moves.step(delta).is_some();
                        if !item.enabled && m.selected == Some(i) {
                            m.selected = None;
                        }
                    }
                }
            }
        }
        if self.side.rename.is_some_and(|r| !live(r)) {
            self.clear_rename();
        }
    }
    pub(in crate::workspace_view::deck) fn renaming_session(&self) -> bool {
        self.side.rename.is_some_and(|edit| edit.group)
    }
    pub(super) fn tab_name_editor(
        &self,
        icon: gpui::Div,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        div()
            .w_full()
            .h(px(NORMAL))
            .flex()
            .items_center()
            .gap(px(7.))
            // SwiftUI draws the stroke inside the capsule. Account for
            // GPUI's border in the insets to keep icon and text stationary.
            .pl(px(10.))
            .pr(px(9.))
            .rounded_full()
            .border_1()
            .border_color(p.accent())
            .bg(p.raised())
            .child(icon)
            .child(self.rename_editor(None, p, cx))
            .into_any_element()
    }
    pub(super) fn begin_sidebar_rename(
        &mut self,
        key: Key,
        copy: bool,
        group: bool,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(row) = self.rows.iter().find(|r| r.key == key) else {
            return;
        };
        let session = row.window.read(cx).ok().and_then(|v| {
            v.sessions
                .iter()
                .find(|s| s.id == row.session && s.remote_host_id == key.host)
        });
        let title = if group && self.draft_session(row, cx) {
            if self.pending.group_busy(row) {
                return;
            }
            row.group.clone()
        } else if group {
            let Some(s) = session else { return };
            s.name.clone()
        } else {
            session
                .and_then(|s| s.tabs.iter().find(|t| t.id == row.tab)?.label.clone())
                .unwrap_or_else(|| row.title.clone())
        };
        self.side.rename = Some(EditTarget::new(row, copy, group));
        self.start_rename(title, w, cx);
    }
    pub(super) fn open_sidebar_menu(
        &mut self,
        key: Key,
        copy: bool,
        group: bool,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.sidebar || self.slide.is_some() || self.search.is_some() {
            return;
        }
        let Some(row) = self.rows.iter().find(|r| r.key == key) else {
            return;
        };
        let target = EditTarget::new(row, copy, group);
        let zh = self.language.is_chinese();
        let t = |cn, en| text(zh, cn, en);
        let mut child = vec![];
        let mut directory = None;
        let mut web = None;
        let root = if group && self.draft_session(row, cx) {
            draft_group_items(zh, self.pending.group_busy(row))
        } else if !group && self.pending.contains(key) {
            let Some(tab) = self.pending.tab(key) else {
                return;
            };
            if tab.busy() || tab.initial_draft {
                return;
            }
            vec![
                Item::new(Action::Rename, t("重命名标签页…", "Rename Tab…"), ""),
                Item::new(CloseTab, t("关闭标签页", "Close Tab"), "").group(),
            ]
        } else {
            let Ok(owner) = row.window.read(cx) else {
                return;
            };
            let Some(s) = owner
                .sessions
                .iter()
                .find(|s| s.id == row.session && s.remote_host_id == key.host)
            else {
                return;
            };
            if group {
                let moves = self.session_moves(row);
                vec![
                    Item::new(NewTab, t("在会话中新建标签页", "New Tab in Session"), ""),
                    Item::new(RenameSession, t("重命名会话…", "Rename Session…"), "").group(),
                    Item::new(ShiftSession(-1), t("上移会话", "Move Session Up"), "↑")
                        .group()
                        .enabled(moves.step(-1).is_some()),
                    Item::new(ShiftSession(1), t("下移会话", "Move Session Down"), "↓")
                        .enabled(moves.step(1).is_some()),
                    Item::new(CloseSession, t("关闭会话", "Close Session"), "").group(),
                ]
            } else {
                let Some((i, tab)) = s
                    .tabs
                    .iter()
                    .enumerate()
                    .find(|(_, t)| t.id == row.tab && t.pane_ids().contains(&key.pane))
                else {
                    return;
                };
                let Some(pane) = s.panes.get(&key.pane) else {
                    return;
                };
                let local = key.host.is_none();
                directory = pane
                    .cwd
                    .lock()
                    .ok()
                    .map(|d| d.clone())
                    .filter(|d| !d.trim().is_empty())
                    .or_else(|| (!s.cwd.trim().is_empty()).then(|| s.cwd.clone()));
                web = owner
                    .services
                    .web()
                    .filter(|cfg| local && cfg.enabled)
                    .and_then(|cfg| {
                        tab_menu::web_link(cfg.url.as_deref()?, pane.block_id.as_deref()?)
                    });
                for (dest, name) in owner.tab_destinations(s, cx) {
                    child.push(Item::new(Move(Some(dest)), name, ""));
                }
                let new = Item::new(Move(None), t("新建会话", "New Session"), "session-plus")
                    .enabled(s.tabs.len() > 1);
                child.push(if child.is_empty() { new } else { new.group() });
                tab_items(
                    zh,
                    self.side.pinned.contains(&key),
                    s.client
                        .as_ref()
                        .map_or(tab.server_window_id.is_none(), |client| {
                            client.supports_agent_meta()
                        })
                        .then_some(tab.muted),
                    web.is_some(),
                    directory.is_some(),
                    local,
                    tab.pane_ids().len() > 1,
                    !self.side.active && !self.side.filtering() && i > 0,
                    !self.side.active && !self.side.filtering() && i + 1 < s.tabs.len(),
                )
            }
        };
        self.cancel_sidebar_tab(cx);
        self.clear_rename();
        self.focus.focus(w);
        let mut menu = Menu::new(e.position, MenuPress::Context(e.button, None), root, child);
        menu.target = Some(target);
        menu.directory = directory;
        menu.web = web;
        self.side.menu = Some(menu);
        cx.notify();
    }

    pub(super) fn close_sidebar_row(&mut self, key: Key, w: &mut Window, cx: &mut Context<Self>) {
        let Some(row) = self.rows.iter().find(|r| r.key == key).cloned() else {
            return;
        };
        if self.pending.contains(key) {
            self.close_pending(key, cx);
        } else if row.split.is_some() {
            // The inline cross closes just this conversation. Only the
            // explicit Close Tab menu command targets every agent.
            self.workspace_action(&row, ClosePane, w, cx);
        } else {
            self.workspace_action(&row, CloseTab, w, cx);
        }
    }
    fn workspace_action(&mut self, row: &Row, action: Action, agents: &mut Window, cx: &mut Context<Self>) {
        let _ = row.window.update(cx, |owner, terminal, cx| {
            let w = terminal.unwrap_or(agents);
            if owner.destination_blocked() {
                if !crate::agents_app() { hotkey::show(w, cx); }
                return;
            }
            let Some(s) = owner
                .sessions
                .iter_mut()
                .find(|s| s.id == row.session && s.remote_host_id == row.key.host)
            else {
                return;
            };
            let id = s.id;
            if let ShiftSession(delta) = action {
                let moves = self.session_moves(row);
                let Some((source, dest)) = moves.step(delta) else {
                    return;
                };
                if !owner.reorder_deck_session(row.key.host, &moves.order, source, dest) {
                    return;
                }
            } else if action == CloseSession {
                owner.request_close(CloseScope::Session(id), w, cx);
            } else {
                let Some(tab) = s
                    .tabs
                    .iter()
                    .find(|t| t.id == row.tab && t.pane_ids().contains(&row.key.pane))
                else {
                    return;
                };
                if !s
                    .panes
                    .get(&row.key.pane)
                    .is_some_and(|p| row.pane.ptr_eq(&Arc::downgrade(p)))
                {
                    return;
                }
                match action {
                    Mute(value) => {
                        if let Err(e) = s.set_tab_muted(row.tab, value) {
                            owner.status_toast = Some((e.to_string(), Instant::now()));
                        }
                    }
                    Shift(dir) if !self.side.active && !self.side.filtering() => {
                        owner.shift_tab(id, row.tab, dir)
                    }
                    Move(dest) if dest.is_some() || s.tabs.len() > 1 => {
                        owner.move_to(row.tab, dest, cx)
                    }
                    ClosePane if tab.pane_ids().len() > 1 => {
                        owner.request_close(CloseScope::Pane(row.key.pane), w, cx)
                    }
                    CloseTab => owner.request_close(CloseScope::Tab(row.tab), w, cx),
                    _ => return,
                }
            }
            if !crate::agents_app() && owner.close_prompt.is_some() {
                hotkey::show(w, cx);
            }
            cx.notify();
        });
        self.sync(cx);
    }
    fn choose_side(&mut self, child: bool, i: usize, w: &mut Window, cx: &mut Context<Self>) {
        let Some(m) = self.side.menu.as_mut() else {
            return;
        };
        let list = if child { &m.child } else { &m.root };
        let Some(action) = list.get(i).filter(|r| r.enabled).map(|r| r.action) else {
            return;
        };
        cx.notify();
        if action == Destinations {
            m.selected = Some(i);
            m.expand(true, Instant::now());
            m.sub = next(&m.child, None, false);
            m.reveal(w.viewport_size().height);
            return;
        }
        let mut menu = self.side.menu.take().unwrap();
        let handled = self.run_group_action(&menu, action, cx);
        let target = menu.target;
        let group = menu.source.is_some();
        let directory = menu.directory.take();
        let web = menu.web.take();
        self.side.retire(menu);
        if handled {
            return;
        }
        let Some(target) = target else {
            return;
        };
        let Some(row) = self.rows.iter().find(|r| target.matches(r)).cloned() else {
            return;
        };
        match action {
            Rename | RenameSession => {
                if action == RenameSession && group {
                    if self.side.active {
                        self.toggle_activity(cx);
                    }
                    self.reset_host_filter();
                    self.expand_host(row.key.host, cx);
                    self.show_selection(cx);
                }
                self.begin_sidebar_rename(row.key, target.copy, target.group, w, cx)
            }
            NewTab => self.create_pending(false, Some(row.key), cx),
            Pin => {
                let mut pins = self.side.pinned.clone();
                if !pins.remove(&row.key) {
                    pins.insert(row.key);
                }
                if save_pins(&pins_path(), &pins).is_ok() {
                    self.side.pinned = pins;
                } else {
                    self.pin_failed(cx);
                }
            }
            Focus => row.reveal(cx),
            Copy => {
                if let Some(path) = directory {
                    self.copy_preview(
                        gpui::ClipboardItem::new_string(path),
                        inspector::Copied::Directory,
                        cx,
                    )
                }
            }
            Web => {
                if let Some(url) = web {
                    self.copy_preview(
                        gpui::ClipboardItem::new_string(url),
                        inspector::Copied::Link,
                        cx,
                    )
                }
            }
            Reveal if row.key.host.is_none() => {
                if let Some(path) = directory.filter(|p| Path::new(p).is_absolute()) {
                    cx.reveal_path(Path::new(&path));
                }
            }
            CloseSession if self.draft_session(&row, cx) => self.close_draft_session(&row, cx),
            CloseTab if self.pending.contains(row.key) => self.close_pending(row.key, cx),
            _ => self.workspace_action(&row, action, w, cx),
        }
    }
    pub(in crate::workspace_view::deck) fn context_menu_release(
        &self,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        // Installed before the menu opens, so even a release before first
        // paint or outside the window finishes the originating gesture.
        let finish = cx.listener(|v, e: &MouseUpEvent, _, _| {
            if let Some(m) = &mut v.side.menu {
                m.press.finish(e.button);
            }
            if let Some(m) = &mut v.link_menu {
                m.finish_press(e.button);
            }
        });
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                    if phase.bubble() {
                        finish(e, w, cx);
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }

    fn release_side(
        &mut self,
        child: bool,
        i: usize,
        e: &MouseUpEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(m) = &mut self.side.menu else { return };
        if (!child || m.expanded) && m.press.release(e.button, e.position, m.pos) {
            self.choose_side(child, i, w, cx);
            cx.stop_propagation();
        }
    }

    pub(in crate::workspace_view::deck) fn sidebar_menu_text(
        &mut self,
        text: &str,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(m) = &mut self.side.menu else {
            return false;
        };
        m.keyboard(w.mouse_position());
        m.type_select(text, Instant::now());
        m.reveal(w.viewport_size().height);
        cx.notify();
        true
    }

    pub(in crate::workspace_view::deck) fn sidebar_menu_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(m) = self.side.menu.as_mut() else {
            return false;
        };
        cx.stop_propagation();
        let key = e.keystroke.key.as_str();
        let text = e.keystroke.key_char.as_deref().unwrap_or(key);
        let mods = e.keystroke.modifiers;
        if !mods.control
            && !mods.platform
            && !mods.alt
            && key != "space"
            && text.chars().count() == 1
            && !text.chars().any(char::is_control)
        {
            return self.sidebar_menu_text(text, w, cx);
        }
        m.keyboard(w.mouse_position());
        m.search = Default::default();
        match key {
            "escape" | "left" if m.expanded => m.expand(false, Instant::now()),
            "escape" => self.side.dismiss_menu(),
            "up" | "down" | "home" | "end" => {
                let (list, idx) = if m.expanded {
                    (&m.child, &mut m.sub)
                } else {
                    (&m.root, &mut m.selected)
                };
                *idx = next(
                    list,
                    if matches!(key, "home" | "end") {
                        None
                    } else {
                        *idx
                    },
                    matches!(key, "up" | "end"),
                );
                m.reveal(w.viewport_size().height);
            }
            "right" if m.expanded && m.sub.is_none() => {
                m.sub = next(&m.child, None, false);
                m.reveal(w.viewport_size().height);
            }
            "enter" | "space" | "right" => {
                let child = m.expanded;
                if let Some(i) = if child { m.sub } else { m.selected } {
                    if key != "right" || (!child && m.root[i].action == Destinations) {
                        self.choose_side(child, i, w, cx);
                    }
                }
            }
            _ => {}
        }
        cx.notify();
        true
    }
    pub(in crate::workspace_view::deck) fn sidebar_menu(
        &self,
        right: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let live = self.side.menu.is_some();
        let m = self
            .side
            .menu
            .as_ref()
            .or(self.side.retiring_menu.as_ref())?;
        let t = self.theme;
        let viewport = w.viewport_size();
        let width = if m.source.is_some() {
            if self.language.is_chinese() {
                265.
            } else {
                294.
            }
        } else if self.language.is_chinese() {
            208.
        } else {
            230.
        };
        let max_x = f32::from(viewport.width)
            - if self.inspector.web_active() {
                right
            } else {
                0.
            };
        let max_y = f32::from(viewport.height);
        let (x, y) = links::anchor(
            m.pos.x.into(),
            m.pos.y.into(),
            width,
            height(&m.root),
            max_x,
            max_y,
        );
        let mut layer = div().id("agent-side-actions").absolute().inset_0();
        if live {
            layer = layer
                .occlude()
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if let Some(m) = &mut v.side.menu {
                        if m.last != e.position {
                            m.point_at(false, None, e.position, None, Instant::now());
                            cx.notify();
                        }
                    }
                }));
            for button in [MouseButton::Left, MouseButton::Right, MouseButton::Middle] {
                layer = layer.on_mouse_down(
                    button,
                    cx.listener(|v, _, _, cx| {
                        v.side.dismiss_menu();
                        cx.stop_propagation();
                        cx.notify();
                    }),
                );
            }
        }
        let dx = if x + width * 2. + 6. <= max_x {
            x + width - 2.
        } else {
            (x - width + 2.).max(6.)
        };
        let dy = (y + offset(&m.root, m.parent().unwrap_or(0)) - 5.
            + f32::from(m.scroll[0].offset().y))
        .min(max_y - height(&m.child) - 6.)
        .max(6.);
        let edge = m.expanded.then(|| {
            tab_menu::aim::Edge::new(
                (x, width),
                (dx, dy, width),
                height(&m.child).min(max_y - 12.),
            )
        });
        for child in [false, true] {
            let (items, selected, left, top) = if child {
                if !m.expanded && m.fade[1].alpha == 0. {
                    break;
                }
                (&m.child, m.sub, dx, dy)
            } else {
                (&m.root, m.selected, x, y)
            };
            let interactive = live && (!child || m.expanded);
            let frame = menu_motion::Frame {
                live: interactive,
                alpha: [m.fade[0].alpha, m.fade[1].alpha, 0.],
            };
            let mut panel = div()
                .id(if child {
                    "agent-side-child"
                } else {
                    "agent-side-menu"
                })
                .absolute()
                .left(px(left))
                .top(px(top))
                .w(px(width))
                .rounded(px(10.))
                .bg(t.palette_surface())
                .shadow(t.palette_shadow())
                .border_1()
                .border_color(t.border_alpha(0.55))
                .p(px(4.))
                .text_size(px(13.))
                .opacity(frame.alpha[child as usize])
                .max_h(px(max_y - 12.))
                .map(|panel| frame.panel(panel, &m.scroll[child as usize]))
                .when(interactive, |s| {
                    s.occlude()
                        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                        .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                            if let Some(m) = &mut v.side.menu {
                                if m.last != e.position {
                                    m.point_at(child, None, e.position, edge, Instant::now());
                                    cx.notify();
                                }
                                cx.stop_propagation();
                            }
                        }))
                });
            for (i, item) in items.iter().enumerate() {
                let active = item.enabled && selected == Some(i);
                let ink = if active {
                    t.accent_on_solid
                } else if !item.enabled {
                    t.foreground.opacity(0.36)
                } else if matches!(
                    item.action,
                    CloseTab | CloseSession | ClosePane | RemoveHost(_)
                ) {
                    rgb(0xe34941).into()
                } else {
                    t.foreground
                };
                let icon = if item.icon == "computer" {
                    Some(crate::chrome::pane_symbol("computer", ink).into_any_element())
                } else if item.icon == "copy" {
                    Some(about::copy_symbol(false, ink).into_any_element())
                } else {
                    tab_menu::icon(item.icon, ink)
                };
                let row = div()
                    .id((if child { "side-sub" } else { "side-row" }, i))
                    .h(px(25.))
                    .rounded(px(5.))
                    .px(px(7.))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_color(ink)
                    .when(active, |s| s.bg(t.accent_solid))
                    .child(
                        div()
                            .w(px(17.))
                            .flex()
                            .justify_center()
                            .items_center()
                            .children(icon),
                    )
                    .child(
                        div()
                            .min_w_0()
                            .flex_1()
                            .truncate()
                            .child(item.title.clone()),
                    )
                    .when(item.action == Destinations, |s| {
                        s.children(tab_menu::icon("chevron", ink))
                    })
                    .when(interactive, |s| {
                        s.on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                            if let Some(m) = &mut v.side.menu {
                                if m.last != e.position {
                                    m.point_at(child, Some(i), e.position, edge, Instant::now());
                                    cx.notify();
                                }
                                cx.stop_propagation();
                            }
                        }))
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(|v, _, _, cx| {
                                if let Some(m) = &mut v.side.menu {
                                    m.press = MenuPress::Primary;
                                    m.search = Default::default();
                                }
                                cx.stop_propagation();
                            }),
                        )
                        .on_mouse_up(
                            MouseButton::Left,
                            cx.listener(move |v, e, w, cx| {
                                v.release_side(child, i, e, w, cx);
                            }),
                        )
                        .on_mouse_up(
                            MouseButton::Right,
                            cx.listener(move |v, e, w, cx| {
                                v.release_side(child, i, e, w, cx);
                            }),
                        )
                    });
                panel = panel.child(
                    div()
                        .flex_shrink_0()
                        .when(item.divider, |s| {
                            s.child(
                                div()
                                    .h(px(9.))
                                    .px(px(6.))
                                    .flex()
                                    .items_center()
                                    .child(div().h(px(1.)).w_full().bg(t.border_alpha(0.55))),
                            )
                        })
                        .child(row),
                );
            }
            layer = layer.child(panel);
        }
        Some(layer.into_any_element())
    }
}
fn offset(rows: &[Item], i: usize) -> f32 {
    5. + i as f32 * 25. + rows.iter().take(i + 1).filter(|r| r.divider).count() as f32 * 9.
}
fn height(rows: &[Item]) -> f32 {
    offset(rows, rows.len()) + 5.
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sidebar_menu_probe(&self) -> (Vec<String>, Option<String>) {
        let Some(m) = &self.side.menu else {
            return Default::default();
        };
        let (rows, selected) = if m.expanded {
            (&m.child, m.sub)
        } else {
            (&m.root, m.selected)
        };
        (
            rows.iter()
                .filter(|r| r.enabled)
                .map(|r| r.title.clone())
                .collect(),
            selected.and_then(|i| rows.get(i)).map(|r| r.title.clone()),
        )
    }
    pub(in crate::workspace_view) fn filtered_moves_disabled(&self) -> bool {
        self.side.menu.as_ref().is_some_and(|m| {
            let moves: Vec<_> = m
                .root
                .iter()
                .filter(|r| matches!(r.action, Shift(_)))
                .collect();
            moves.len() == 2 && moves.iter().all(|r| !r.enabled)
        })
    }
    pub(in crate::workspace_view) fn sidebar_actions(
        &self,
    ) -> (Vec<String>, bool, bool, Vec<Uuid>) {
        (
            self.side
                .menu
                .as_ref()
                .map(|m| m.root.iter().map(|r| r.title.clone()).collect())
                .unwrap_or_default(),
            self.side.menu.as_ref().is_some_and(|m| m.expanded),
            self.side_renaming(),
            self.pinned_rows()
                .iter()
                .map(|&i| self.rows[i].key.pane)
                .collect(),
        )
    }
}

fn menu_name(s: &str) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let line = s.lines().collect::<Vec<_>>().join(" ");
    let name = line.trim();
    if name.graphemes(true).count() > 24 {
        name.graphemes(true).take(23).collect::<String>() + "…"
    } else {
        name.to_owned()
    }
}

fn draft_group_items(zh: bool, busy: bool) -> Vec<Item> {
    vec![
        Item::new(
            NewTab,
            text(zh, "在会话中新建标签页", "New Tab in Session"),
            "",
        ),
        Item::new(
            RenameSession,
            text(zh, "重命名会话…", "Rename Session…"),
            "",
        )
        .group()
        .enabled(!busy),
        Item::new(CloseSession, text(zh, "关闭会话", "Close Session"), "")
            .group()
            .enabled(!busy),
    ]
}

fn background_items(
    zh: bool,
    session: Option<&str>,
    hosts: &[footer::Host],
) -> (Vec<Item>, Vec<Item>) {
    let t = |a, b| text(zh, a, b);
    let named = session
        .map(|s| format!("「{}」", menu_name(s)))
        .unwrap_or_default();
    let mut root = vec![
        Item::new(NewTab, t("新建标签页", "New Tab"), "+"),
        Item::new(
            RenameSession,
            format!("{}{named}…", t("重命名会话", "Rename Session")),
            "",
        )
        .group()
        .enabled(session.is_some()),
        Item::new(
            CloseSession,
            format!("{}{named}", t("关闭会话", "Close Session")),
            "",
        )
        .enabled(session.is_some()),
        Item::new(CreateOn(None), t("新建会话", "New Session"), "session-plus").group(),
    ];
    let mut child = vec![];
    if hosts.iter().any(|h| h.id.is_some()) {
        root.push(Item::new(
            Destinations,
            t("在指定主机新建会话", "New Session on Host"),
            "globe",
        ));
        for host in hosts {
            let mut title = hosts::host_title(host, zh);
            if host.id.is_some() && !host.connected {
                title.push_str(t(" (离线)", " (Offline)"));
            }
            child.push(Item::new(
                CreateOn(host.id),
                title,
                if host.id.is_some() {
                    "globe"
                } else {
                    "computer"
                },
            ));
        }
    }
    root.push(Item::new(
        AddHost,
        t("添加远程主机…", "Add Remote Host…"),
        "globe-plus",
    ));
    (root, child)
}

fn host_items(
    zh: bool,
    host: &footer::Host,
    include_new: bool,
    editable: bool,
    peer: Option<bool>,
) -> Vec<Item> {
    let t = |a, b| text(zh, a, b);
    let mut rows = vec![];
    if host.connected && include_new {
        rows.push(Item::new(
            CreateOn(host.id),
            format!(
                "{} {}",
                t("新建会话于", "New Session on"),
                hosts::host_title(host, zh)
            ),
            "session-plus",
        ));
    }
    if let Some(id) = host.id {
        rows.extend([
            Item::new(EditHost(id), t("编辑主机…", "Edit Host…"), "edit").enabled(editable),
            Item::new(Reconnect(id), t("重新连接", "Reconnect"), "reconnect")
                .group()
                .enabled(!host.connecting),
            Item::new(
                Peer(id, !peer.unwrap_or(false)),
                t(
                    "允许此主机控制本机的终端",
                    "Allow Control of This PC’s Terminals",
                ),
                if peer == Some(true) { "check" } else { "" },
            )
            .enabled(peer.is_some()),
            Item::new(RemoveHost(id), t("移除主机", "Remove Host"), "trash").enabled(editable),
        ]);
    }
    rows
}

impl Agents {
    fn show_group_actions(
        &mut self,
        target: Option<EditTarget>,
        root: Vec<Item>,
        child: Vec<Item>,
        e: Option<&MouseDownEvent>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if root.is_empty() || !self.sidebar || self.slide.is_some() || self.search.is_some() {
            return;
        }
        let Some(owner) = self.workspace_window(cx) else {
            return;
        };
        let Ok(workspace) = owner.read(cx) else {
            return;
        };
        let targets = workspace
            .remote_hosts
            .iter()
            .map(|h| (h.record.id, server_ui::HostTarget::new(&h.record)))
            .collect();
        self.cancel_sidebar_tab(cx);
        self.dismiss_footer();
        self.clear_rename();
        self.focus.focus(w);
        let (pos, press) = match e {
            Some(event) => (event.position, MenuPress::Context(event.button, None)),
            None => (w.mouse_position(), MenuPress::Idle),
        };
        let mut menu = Menu::new(pos, press, root, child);
        menu.target = target;
        menu.source = Some((owner, targets));
        self.side.menu = Some(menu);
        cx.notify();
    }
    pub(super) fn open_background_actions(
        &mut self,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let row = self.current();
        let name = row
            .and_then(|r| {
                r.window
                    .read(cx)
                    .ok()?
                    .sessions
                    .iter()
                    .find(|s| s.id == r.session && s.remote_host_id == r.key.host)
            })
            .map(|s| s.name.clone())
            .or_else(|| {
                row.filter(|r| self.draft_session(r, cx))
                    .map(|r| r.group.clone())
            });
        let (mut root, child) = background_items(
            self.language.is_chinese(),
            name.as_deref(),
            &self.side.hosts,
        );
        if row.is_some_and(|r| self.pending.group_busy(r)) {
            for item in &mut root {
                if matches!(item.action, RenameSession | CloseSession) {
                    item.enabled = false;
                }
            }
        }
        self.show_group_actions(
            row.map(|r| EditTarget::new(r, false, true)),
            root,
            child,
            Some(e),
            w,
            cx,
        );
    }
    pub(super) fn open_host_actions(
        &mut self,
        id: Option<Uuid>,
        event: Option<&MouseDownEvent>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(host) = self.side.hosts.iter().find(|h| h.id == id) else {
            return;
        };
        let Some(owner) = self.workspace_window(cx).and_then(|w| w.read(cx).ok()) else {
            return;
        };
        let available = owner.registry_client().is_some();
        let shared = id.is_some_and(|id| owner.registry.borrow().shared(id));
        let peer = id
            .filter(|_| shared && available)
            .map(|id| owner.registry.borrow().allows_peer_control(id));
        let root = host_items(
            self.language.is_chinese(),
            host,
            event.is_some(),
            !shared || available,
            peer,
        );
        self.show_group_actions(None, root, vec![], event, w, cx);
    }
    fn run_group_action(&mut self, menu: &Menu, action: Action, cx: &mut Context<Self>) -> bool {
        let Some((owner, targets)) = &menu.source else {
            return false;
        };
        let id = match action {
            AddHost => {
                self.add_remote_host(cx);
                return true;
            }
            CreateOn(None) => {
                self.create_on_host(None, cx);
                return true;
            }
            NewTab if menu.target.is_none() => {
                self.create_pending(false, None, cx);
                return true;
            }
            CreateOn(Some(id)) | Reconnect(id) | EditHost(id) | RemoveHost(id) | Peer(id, _) => id,
            _ => return false,
        };
        let Some((_, target)) = targets.iter().find(|(key, _)| *key == id) else {
            return true;
        };
        // A removed host or a replacement endpoint cannot inherit an open
        // menu's actions. In particular, never toggle a changed permission.
        let valid = owner
            .read(cx)
            .is_ok_and(|v| v.remote_hosts.iter().any(|h| target.matches(&h.record)));
        if !valid {
            return true;
        }
        if matches!(action, CreateOn(_)) {
            self.create_on_host(Some(id), cx);
            return true;
        }
        let _ = owner.update(cx, |v, w, cx| {
            let Some(host) = v.remote_hosts.iter().find(|h| target.matches(&h.record)) else {
                return;
            };
            match action {
                Reconnect(_)
                    if !matches!(
                        host.status,
                        RemoteHostStatus::Connecting | RemoteHostStatus::Reconnecting(_)
                    ) =>
                {
                    v.spawn_remote_connect(host.record.clone(), false)
                }
                EditHost(_) if !v.destination_blocked() => {
                    #[cfg(windows)]
                    if crate::agents_app() {
                        let _ = desktop::companion::open(false, desktop::companion::Destination::EditHost(id));
                        return;
                    }
                    if let Some(w) = w {
                        hotkey::show(w, cx);
                        v.begin_host_edit(id);
                    }
                }
                RemoveHost(_) => v.remove_remote_host(id),
                Peer(_, allow)
                    if v.registry_client().is_some()
                        && v.registry.borrow().shared(id)
                        && v.registry.borrow().allows_peer_control(id) != allow =>
                {
                    v.request_registry(
                        "remote_hosts.update",
                        serde_json::json!({"id":id,"allow_peer_control":allow}),
                    );
                }
                _ => return,
            }
            cx.notify();
        });
        self.sync(cx);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample() -> Menu {
        Menu::new(
            Point::default(),
            MenuPress::Context(MouseButton::Left, None),
            vec![
                Item::new(Destinations, "Move Tab to", ""),
                Item::new(ClosePane, "Close Pane", ""),
            ],
            vec![
                Item::new(NewTab, "Work", "").enabled(false),
                Item::new(NewTab, "Work two", ""),
                Item::new(NewTab, "工作", ""),
            ],
        )
    }

    #[test]
    fn sidebar_hover_delay_survives_motion_off_and_cancels_when_leaving() {
        let mut m = sample();
        let now = Instant::now();
        m.hover(Some(0), now);
        assert!(m.advance(now + tab_menu::HOVER / 2, true, false));
        assert!(!m.expanded);
        m.hover(Some(1), now + tab_menu::HOVER / 2);
        assert!(!m.advance(now + tab_menu::HOVER, true, false));
        assert!(!m.expanded);
        m.hover(Some(0), now + tab_menu::HOVER);
        assert!(!m.advance(now + tab_menu::HOVER * 2, true, false));
        assert!(m.expanded && m.fade[1].alpha == 1.);
        m.expand(false, now + tab_menu::HOVER * 2);
        m.advance(now + tab_menu::HOVER * 2, true, false);
        assert_eq!(m.fade[1].alpha, 0.);
    }

    #[test]
    fn sidebar_travel_tracks_the_parent_until_arrival_or_timeout() {
        let p = |x, y| gpui::point(px(x), px(y));
        let now = Instant::now();
        for (left, start, via) in [(321., 140., 274.), (-135., 268., 140.)] {
            let mut m = sample();
            m.selected = Some(0);
            m.last = p(start, 90.);
            m.expand(true, now);
            let edge = tab_menu::aim::Edge::new((93., 230.), (left, 80., 230.), 124.);
            m.point_at(false, Some(1), p(via, 113.), Some(edge), now);
            assert!(m.travel.is_some() && m.selected == Some(0));
            m.point_at(true, Some(1), p(left + 110., 125.), Some(edge), now);
            assert!(m.travel.is_none() && m.sub == Some(1));
            m.last = p(start, 90.);
            m.point_at(false, Some(1), p(via, 113.), Some(edge), now);
            m.advance(now + tab_menu::aim::GRACE, true, true);
            assert_eq!(m.selected, Some(1));
            assert!(!m.expanded);
        }
    }

    #[test]
    fn keyboard_takes_over_both_levels_and_skips_unavailable_destinations() {
        let mut m = sample();
        let now = Instant::now();
        m.hover(Some(0), now);
        m.keyboard(Point::default());
        assert!(m.pending.is_none() && m.press == MenuPress::Idle);
        m.expand(true, now);
        m.type_select("w", now);
        assert_eq!(m.sub, Some(1));
        m.type_select("工作", now + Duration::from_secs(2));
        assert_eq!(m.sub, Some(2));
        m.hover(Some(1), now);
        m.keyboard(Point::default());
        assert!(!m.expanded && m.selected == Some(1));
    }

    #[test]
    fn dismissal_fades_only_the_snapshot_and_drops_its_input() {
        let mut s = Sidebar {
            animate: true,
            foreground: true,
            ..Default::default()
        };
        let mut m = sample();
        m.advance(Instant::now(), true, false);
        s.menu = Some(m);
        s.dismiss_menu();
        assert!(!s.menu_open());
        let m = s.retiring_menu.as_mut().unwrap();
        let now = Instant::now();
        assert!(m.advance(now + Duration::from_millis(45), false, true));
        assert!(m.fade[0].alpha > 0. && m.fade[0].alpha < 1.);
        assert!(!m.advance(now + Duration::from_millis(130), false, true));
        assert_eq!(m.fade[0].alpha, 0.);
    }

    #[test]
    fn pins_survive_restart_and_are_scoped_to_host_and_pane() {
        let path = std::env::temp_dir().join(format!("agents-{}.json", Uuid::new_v4()));
        let local = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        let remote = Key {
            host: Some(Uuid::new_v4()),
            ..local
        };
        assert!(load_pins(&path).is_empty());
        save_pins(&path, &HashSet::from([local])).unwrap();
        assert!(!load_pins(&path).contains(&remote));
        save_pins(&path, &HashSet::from([remote, local])).unwrap();
        assert_eq!(load_pins(&path), HashSet::from([local, remote]));
        std::fs::write(&path, "{").unwrap();
        assert!(load_pins(&path).is_empty());
        std::fs::remove_file(path).unwrap();
    }
    #[test]
    fn session_steps_skip_duplicate_panes_and_reject_stale_or_filtered_targets() {
        let (a, b, c) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        let sources = [a, a, a, b, b, c];
        let first = SessionMoves::listed(sources, a);
        assert_eq!(first.order, [a, b, c]);
        assert_eq!(first.step(-1), None);
        assert_eq!(first.step(1), Some((0, 1)));
        let middle = SessionMoves::listed(sources, b);
        assert_eq!(middle.step(-1), Some((1, 0)));
        assert_eq!(middle.step(1), Some((1, 2)));
        assert_eq!(SessionMoves::listed(sources, c).step(1), None);
        assert_eq!(SessionMoves::listed(sources, Uuid::new_v4()).step(-1), None);
        assert_eq!(SessionMoves::default().step(1), None);
        assert_eq!(SessionMoves::listed([a], a).step(1), None);
    }
    #[test]
    fn no_agent_meta_omits_mute_without_losing_navigation_or_the_link() {
        let rows = tab_items(false, false, None, true, false, false, false, false, true);
        assert_eq!(
            rows.iter().map(|i| i.action).collect::<Vec<_>>(),
            [
                Rename,
                Web,
                Shift(-1),
                Shift(1),
                Destinations,
                Focus,
                Pin,
                CloseTab
            ]
        );
        assert!(rows[2].divider);
        assert_eq!(next(&rows, Some(1), false), Some(3));
        assert_eq!(next(&rows, Some(3), true), Some(1));
    }
    #[test]
    fn enabled_services_and_split_close_follow_mac_section_order() {
        let items = tab_items(true, true, Some(true), true, true, true, true, true, false);
        assert_eq!(
            items.iter().map(|r| r.action).collect::<Vec<_>>(),
            [
                Rename,
                Mute(false),
                Web,
                Shift(-1),
                Shift(1),
                Destinations,
                Focus,
                Pin,
                Copy,
                Reveal,
                ClosePane,
                CloseTab
            ]
        );
        assert_eq!(
            items
                .iter()
                .filter(|r| r.divider)
                .map(|r| r.action)
                .collect::<Vec<_>>(),
            [Shift(-1), Focus, ClosePane]
        );
        assert_eq!(items[7].title, "取消置顶");
        assert_eq!(next(&items, Some(3), false), Some(5));
    }
    #[test]
    fn filtered_remote_rows_skip_disabled_moves_and_hide_local_actions() {
        let items = tab_items(
            false,
            false,
            Some(false),
            false,
            true,
            false,
            false,
            false,
            false,
        );
        assert_eq!(
            items.iter().map(|r| r.action).collect::<Vec<_>>(),
            [
                Rename,
                Mute(true),
                Shift(-1),
                Shift(1),
                Destinations,
                Focus,
                Pin,
                Copy,
                CloseTab
            ]
        );
        assert_eq!(next(&items, Some(1), false), Some(4));
        assert_eq!(next(&items, Some(4), true), Some(1));
        assert_eq!(next(&items, Some(0), true), Some(8));
        assert_eq!(next(&items, Some(8), false), Some(0));
        assert!(items[8].divider);
    }
}

#[cfg(test)]
mod host_tests {
    use super::*;
    fn host(id: Option<Uuid>) -> footer::Host {
        footer::Host {
            id,
            name: "Studio".into(),
            connected: true,
            connecting: false,
            status: String::new(),
        }
    }
    #[test]
    fn host_actions_distinguish_right_click_from_more_and_registry_access() {
        let id = Uuid::new_v4();
        let mut remote = host(Some(id));
        let rows = host_items(false, &remote, true, true, Some(true));
        assert_eq!(
            rows.iter().map(|r| r.action).collect::<Vec<_>>(),
            [
                CreateOn(Some(id)),
                EditHost(id),
                Reconnect(id),
                Peer(id, false),
                RemoveHost(id)
            ]
        );
        assert_eq!(rows[3].icon, "check");
        let rows = host_items(true, &remote, false, true, Some(false));
        assert_eq!(rows[0].action, EditHost(id));
        assert_eq!(rows[2].action, Peer(id, true));
        remote.connected = false;
        remote.connecting = true;
        let rows = host_items(false, &remote, true, false, None);
        assert_eq!(rows.len(), 4);
        assert!(rows.iter().all(|r| !r.enabled));
        let local = host_items(false, &host(None), true, true, None);
        assert_eq!(local.len(), 1);
        assert_eq!(local[0].action, CreateOn(None));
    }
    #[test]
    fn draft_group_has_no_server_moves_and_keeps_siblings_during_launch() {
        let items = draft_group_items(false, false);
        assert_eq!(
            items.iter().map(|r| r.action).collect::<Vec<_>>(),
            [NewTab, RenameSession, CloseSession]
        );
        assert!(items.iter().all(|r| r.enabled));
        let busy = draft_group_items(true, true);
        assert!(busy[0].enabled && !busy[1].enabled && !busy[2].enabled);
    }
    #[test]
    fn background_names_and_destinations_keep_host_identity() {
        let (rows, child) = background_items(false, None, &[host(None)]);
        assert!(child.is_empty());
        assert!(!rows[1].enabled && !rows[2].enabled);
        let id = Uuid::new_v4();
        let mut remote = host(Some(id));
        remote.connected = false;
        let (rows, child) = background_items(false, Some(" A\nB "), &[host(None), remote]);
        assert_eq!(rows[1].title, "Rename Session「A B」…");
        assert_eq!(rows[4].action, Destinations);
        assert_eq!(child[0].action, CreateOn(None));
        assert_eq!(child[1].action, CreateOn(Some(id)));
        assert_eq!(child[1].title, "Studio (Offline)");
        assert_eq!(menu_name(&"👩‍💻".repeat(25)), "👩‍💻".repeat(23) + "…");
    }
}
