//! Agents uses a shared list geometry for arrow navigation, scrolling and
//! rendering. Folding a status group never folds the session it contains.
use super::*;
use fugue_protocol::Group;
mod detail;
mod footer;
mod hosts;
mod menu;
mod reports;
mod sessions;
mod tabs;
use std::collections::HashMap;

const HEAD: f32 = 26.;
const GAP: f32 = 6.;
const NORMAL: f32 = 32.;
const DETAIL: f32 = 46.;

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
enum Section {
    Host(Option<Uuid>),
    Session(Option<Uuid>, Uuid),
    Activity(Group),
}
impl Section {
    fn of(row: &Row, activity: bool) -> Option<Self> {
        if activity {
            // Mute only filters the Activity list. The normal sidebar and
            // Activity button still reflect unread reports in open tabs.
            if row.details.muted {
                return None;
            }
            Some(Self::Activity(row.details.group?))
        } else {
            Some(Self::Session(row.key.host, row.session))
        }
    }
    fn blocked(self) -> bool {
        self == Self::Activity(Group::Blocked)
    }
    fn title(self, row: &Row, zh: bool) -> String {
        match self {
            Self::Session(..) | Self::Host(_) => return row.group.clone(),
            Self::Activity(group) => match (group, zh) {
                (Group::Blocked, true) => "等待中",
                (Group::Blocked, false) => "Blocked",
                (Group::Failed, true) => "出错",
                (Group::Failed, false) => "Failed",
                (Group::Working, true) => "运行中",
                (Group::Working, false) => "Working",
                (Group::Done, true) => "已完成",
                (Group::Done, false) => "Done",
            },
        }
        .into()
    }
}

#[derive(Default, PartialEq, Eq, Clone)]
pub(super) struct Details {
    age: String,
    group: Option<Group>,
    legacy: bool,
    since_ms: i64,
    pub(super) path: String,
    waiting: Option<String>,
    background: bool,
    pub(super) todos: Option<Arc<todos::List>>,
    unseen: bool,
    muted: bool,
}
// Some remote servers do not supply a home directory. Deck uses
// conventional Unix home layouts for display only. Keep the underlying
// directory unchanged for launching agents, copying paths and searching.
pub(super) fn abbreviated_path(path: &str, remote: bool) -> std::borrow::Cow<'_, str> {
    let path = path.trim();
    if remote {
        for base in ["/Users/", "/home/"] {
            if let Some(rest) = path.strip_prefix(base) {
                let user = rest.split('/').next().unwrap_or_default();
                if !user.is_empty() {
                    return format!("~{}", &rest[user.len()..]).into();
                }
            }
        }
        if let Some(rest) = path.strip_prefix("/root") {
            if rest.is_empty() || rest.starts_with('/') {
                return format!("~{rest}").into();
            }
        }
    }
    path.into()
}

fn generic_title(title: &str) -> bool {
    matches!(
        title.to_ascii_lowercase().as_str(),
        "claude"
            | "claude code"
            | "codex"
            | "trae"
            | "traex"
            | "antigravity"
            | "agy"
            | "grok"
            | "grok build"
            | "grok-build"
            | "cursor"
            | "cursor-agent"
            | "shell"
            | "zsh"
            | "bash"
            | "sh"
            | "terminal"
    )
}

pub(super) fn title_path(pane: &TerminalPane, title: &str, short: &str, remote: bool) -> String {
    let title = title.trim();
    let named = pane
        .label
        .lock()
        .unwrap()
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty());
    if named || (!pane.shows_title_directory() && !generic_title(title)) {
        return String::new();
    }
    let path = abbreviated_path(short, remote);
    if path.is_empty() || title.ends_with(path.as_ref()) || title == pane.cwd.lock().unwrap().trim()
    {
        String::new()
    } else {
        path.into_owned()
    }
}

fn age(elapsed: i64) -> String {
    match elapsed.max(0) / 1000 {
        0..=59 => "now".into(),
        n @ 60..=3599 => format!("{}m", n / 60),
        n @ 3600..=86399 => format!("{}h", n / 3600),
        n => format!("{}d", n / 86400),
    }
}
pub(super) fn report(pane: &TerminalPane, muted: bool) -> (Option<Phase>, Details) {
    // Local panes also publish a one-record summary for Terminal. Agents uses
    // all native reports, with Working taking precedence over Done.
    if pane.local_status.is_none() {
        let activity = pane.activity.lock().unwrap();
        if let Some(a) = activity.as_ref() {
            return reports::server(pane.id, a, muted);
        }
    }
    // mark_visible takes reports before activity. Never hold both locks here.
    let records = pane.reports.lock().unwrap();
    reports::legacy(records.as_ref(), muted)
}

// The server owns since_ms. Legacy reports use the first observation of
// this group, even when a heartbeat updates the underlying record.
fn started(reported: i64, previous: Option<(Group, i64)>, group: Group, now: i64) -> i64 {
    previous
        .filter(|&(old, t)| old == group && t > 0)
        .map_or_else(|| if reported > 0 { reported } else { now }, |(_, t)| t)
}
pub(super) fn update_ages(previous: &[Row], rows: &mut [Row]) {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64;
    let prior = std::cell::OnceCell::new();
    for row in rows.iter_mut() {
        let d = &mut row.details;
        let Some(group) = d.group else { continue };
        if d.legacy || d.since_ms <= 0 {
            let times = prior.get_or_init(|| {
                previous
                    .iter()
                    .filter_map(|r| {
                        Some((
                            (r.key, r.details.legacy),
                            (r.details.group?, r.details.since_ms),
                        ))
                    })
                    .collect::<HashMap<_, _>>()
            });
            d.since_ms = started(
                d.since_ms,
                times.get(&(row.key, d.legacy)).copied(),
                group,
                now,
            );
        }
        d.age = age(now.saturating_sub(d.since_ms));
    }
}

const FOLD_DURATION: f32 = 0.38;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Frame {
    height: f32,
    alpha: f32,
    shift: f32,
}
impl Frame {
    fn end(closed: bool) -> Self {
        if closed {
            Self {
                height: 0.,
                alpha: 0.,
                shift: -6.,
            }
        } else {
            Self {
                height: 1.,
                alpha: 1.,
                shift: 0.,
            }
        }
    }
    fn at(self, closed: bool, secs: f32) -> Self {
        if secs >= FOLD_DURATION {
            return Self::end(closed);
        }
        let progress = Motion::Snappy.progress(secs, false);
        let fade = settings_switch::ease_out(secs / 0.15);
        let end = Self::end(closed);
        Self {
            height: self.height + (end.height - self.height) * progress,
            shift: self.shift + (end.shift - self.shift) * progress,
            alpha: self.alpha + (end.alpha - self.alpha) * fade,
        }
    }
}
#[derive(Default)]
pub(super) struct Sidebar {
    pub(super) attention: tab_attention::Timeline,
    foreground: bool,
    dots: crate::chrome::DeckDots,
    animate: bool,
    hovered: Option<(Key, bool)>,
    tabs: tabs::State,
    sessions: sessions::State,
    footer: footer::State,
    hosts: Vec<footer::Host>,
    pinned: HashSet<Key>,
    menu: Option<menu::Menu>,
    retiring_menu: Option<menu::Menu>,
    rename: Option<menu::EditTarget>,
    active: bool,
    closed: HashSet<Section>,
    motion: HashMap<Section, (Instant, Frame)>,
    // Geometry, chevrons and hit testing all use the last displayed frame.
    sampled_at: Option<Instant>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    test_time: Option<Instant>,
    wrapped_notices: HashSet<Option<Uuid>>,
    normal_scroll: ScrollHandle,
    activity_scroll: ScrollHandle,
}
fn path() -> std::path::PathBuf {
    FuguePreferences::config_path().with_file_name("agents-activity.json")
}
impl Sidebar {
    pub(super) fn host_name(&self, id: Uuid) -> Option<&str> {
        self.hosts
            .iter()
            .find(|h| h.id == Some(id))
            .map(|h| h.name.as_str())
    }
    pub(super) fn connected_hosts(&self) -> impl Iterator<Item = Option<Uuid>> + '_ {
        self.hosts
            .iter()
            .filter(|host| host.connected)
            .map(|host| host.id)
    }
    pub(super) fn waiting_for(&self, id: Option<Uuid>) -> bool {
        self.hosts.iter().any(|h| h.id == id && h.connecting)
    }
    pub(super) fn first_live_host(&self, rows: &[Row]) -> Option<Uuid> {
        self.hosts
            .iter()
            .find(|h| {
                h.connected
                    && rows
                        .iter()
                        .any(|r| r.key.host == h.id && r.session_dir.is_some())
            })
            .and_then(|h| h.id)
    }
    pub(super) fn load() -> Self {
        Self {
            pinned: menu::load_pins(&menu::pins_path()),
            active: std::fs::read(path())
                .ok()
                .and_then(|b| serde_json::from_slice(&b).ok())
                .unwrap_or(false),
            ..Default::default()
        }
    }
    fn scroll(&self) -> &ScrollHandle {
        if self.active {
            &self.activity_scroll
        } else {
            &self.normal_scroll
        }
    }
    fn height(&self) -> f32 {
        if self.active {
            DETAIL
        } else {
            NORMAL
        }
    }
    fn groups(&self, rows: &[Row]) -> Vec<(Section, Vec<usize>)> {
        let mut sections: Vec<(Section, Vec<usize>)> = vec![];
        let mut ids = HashMap::new();
        let query = self.footer.query();
        for (index, row) in rows.iter().enumerate() {
            if !footer::matches(
                &query,
                &row.group,
                &row.title,
                row.session_dir.as_deref().unwrap_or(&row.directory),
            ) {
                continue;
            }
            let Some(section) = Section::of(row, self.active) else {
                continue;
            };
            let position = *ids.entry(section).or_insert_with(|| {
                sections.push((section, vec![]));
                sections.len() - 1
            });
            sections[position].1.push(index);
        }
        if self.active {
            // The host headings disappear, but the session list's host order remains.
            if self.hosts.len() > 1 {
                let rank: HashMap<_, _> = self
                    .hosts
                    .iter()
                    .enumerate()
                    .map(|(i, h)| (h.id, i))
                    .collect();
                for (_, items) in &mut sections {
                    items.sort_by_key(|&i| {
                        rank.get(&rows[i].key.host).copied().unwrap_or(usize::MAX)
                    });
                }
            }
            sections.sort_by_key(|(key, _)| match key {
                Section::Activity(g) => Some(*g),
                _ => None,
            });
        }
        sections
    }
    fn now(&self) -> Instant {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if let Some(t) = self.test_time {
            return t;
        }
        Instant::now()
    }
    fn sample_folds(&mut self, now: Instant) {
        self.sampled_at = Some(now);
        self.motion.retain(|_, (start, _)| {
            now.saturating_duration_since(*start).as_secs_f32() < FOLD_DURATION
        });
    }
    fn frame(&self, id: Section) -> Frame {
        let closed = self.closed.contains(&id);
        self.motion.get(&id).map_or_else(
            || Frame::end(closed),
            |(start, from)| {
                let now = self.sampled_at.unwrap_or(*start);
                from.at(closed, now.saturating_duration_since(*start).as_secs_f32())
            },
        )
    }
    fn fold(&mut self, id: Section, animate: bool) {
        self.fold_at(id, animate, self.now());
    }
    fn fold_at(&mut self, id: Section, animate: bool, now: Instant) {
        let mut from = self.frame(id);
        if !self.closed.remove(&id) {
            self.closed.insert(id);
        } else if from.height == 0. {
            from.shift = -14.;
        }
        if animate {
            self.motion.insert(id, (now, from));
        } else {
            self.motion.remove(&id);
        }
    }
    pub(super) fn schedule_attention(&mut self, w: &mut Window, cx: &mut Context<Agents>) {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.test_time.is_some() {
            return;
        }
        self.attention.schedule_deck(w, cx);
    }

    pub(super) fn tick(&mut self, motion: Motion, w: &mut Window) {
        let now = self.now();
        self.attention.begin_deck(now);
        self.dots.begin_frame();
        self.foreground = w.is_window_active();
        self.animate = motion != Motion::Off && !crate::config::reduce_motion();
        self.footer
            .tick(motion, w, &self.normal_scroll, &self.activity_scroll);
        self.tabs.tick(self.animate, w);
        self.tick_menu(now, w);
        if !self.animate {
            self.motion.clear();
        }
        self.sample_folds(now);
        self.sessions.tick(now, self.animate, w);
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if self.test_time.is_some() {
            return;
        }
        if !self.motion.is_empty() {
            w.request_animation_frame();
        }
    }
}
impl Agents {
    fn fold(&mut self, id: Section, cx: &mut Context<Self>) {
        self.side.fold(
            id,
            self.motion != Motion::Off && !crate::config::reduce_motion(),
        );
        cx.notify();
    }
    pub(super) fn fold_selected(&mut self, expand: bool, cx: &mut Context<Self>) {
        if let Some(id) = self
            .current()
            .and_then(|r| Section::of(r, self.side.active))
        {
            if self.side.closed.contains(&id) == expand {
                self.fold(id, cx);
            }
        }
    }
    pub(super) fn show_selection(&mut self, cx: &mut Context<Self>) {
        if self.pending_tab().is_some() && self.side.active {
            self.toggle_activity(cx);
        }
        let Some(selected) = self
            .current()
            .and_then(|row| Section::of(row, self.side.active))
        else {
            return;
        };
        if let Section::Session(host, _) = selected {
            self.expand_host(host, cx);
        }
        if self.side.closed.contains(&selected) {
            self.fold(selected, cx);
        }
        for (id, indices, y) in self.visible_groups(false) {
            let mut top = y + HEAD;
            if !self.side.closed.contains(&id) {
                for index in indices {
                    let height = self.row_height(index);
                    if Some(self.rows[index].key) == self.selection {
                        let scroll = self.side.scroll();
                        let view = scroll.bounds().size.height;
                        if view > px(height) {
                            scroll.set_offset(gpui::point(
                                px(0.),
                                scroll.offset().y.clamp(-px(top), view - px(top + height)),
                            ));
                        }
                        return;
                    }
                    top += height;
                }
            }
        }
    }
    pub(super) fn navigate(&mut self, up: bool, cx: &mut Context<Self>) {
        let mut items = vec![];
        for (id, indices, y) in self.visible_groups(false) {
            let mut top = y + HEAD;
            if !self.side.closed.contains(&id) {
                for index in indices {
                    let height = self.row_height(index);
                    items.push((self.rows[index].key, top, height));
                    top += height;
                }
            }
        }
        let index = items
            .iter()
            .position(|(key, _, _)| Some(*key) == self.selection)
            .map_or(0, |n| if up { n.saturating_sub(1) } else { n + 1 });
        if let Some(&(key, y, height)) = items.get(index) {
            let scroll = self.side.scroll();
            let viewport = scroll.bounds().size.height;
            if viewport > px(height) {
                scroll.set_offset(gpui::point(
                    px(0.),
                    scroll.offset().y.clamp(-px(y), viewport - px(y + height)),
                ));
            }
            self.select(Some(key), cx);
        }
    }
    // A selection hides its badge locally. Only displaying the conversation
    // in the front window may consume it on the server and in its mirrors.
    pub(super) fn mark_conversation_shown(&self, cx: &App) {
        let Some(row) = self.current().filter(|r| r.details.unseen) else {
            return;
        };
        let Ok(workspace) = row.window.read(cx) else {
            return;
        };
        let Some(session) = workspace
            .sessions
            .iter()
            .find(|s| s.id == row.session && s.remote_host_id == row.key.host)
        else {
            return;
        };
        let Some(pane) = session.panes.get(&row.key.pane) else {
            return;
        };
        // A replaced connection may reuse the same pane ID.
        if Weak::ptr_eq(&row.pane, &Arc::downgrade(pane))
            && (pane.block_id.is_none() || session.client.is_some())
        {
            pane.mark_visible(session.client.as_ref());
        }
    }
    pub(super) fn toggle_activity(&mut self, cx: &mut Context<Self>) {
        self.clear_rename();
        self.side.menu = None;
        self.side.active = !self.side.active;
        self.side.hovered = None;
        let path = path();
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let _ = std::fs::write(path, self.side.active.to_string());
        if !self.sidebar {
            self.toggle(cx);
        }
        cx.notify();
    }
    pub(super) fn activity_button(
        &self,
        p: Palette,
        width: f32,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let help = match (self.language.is_chinese(), self.side.active) {
            (true, false) => "显示活动 (Ctrl+.)",
            (true, true) => "隐藏活动 (Ctrl+.)",
            (false, false) => "Show Activity (Ctrl+.)",
            (false, true) => "Hide Activity (Ctrl+.)",
        };
        div()
            .id("agents-activity")
            .deck_help(help)
            .absolute()
            .top(px(12.))
            .left(px(width - 84.25 - 15.))
            .w(px(30.))
            .h(px(26.))
            .occlude()
            .rounded(px(6.))
            .flex()
            .items_center()
            .justify_center()
            .when(self.side.active, |s| s.bg(p.selected))
            .hover(move |s| s.bg(p.hover))
            .child(crate::chrome::toolbar::glyph("◉", p.muted, false))
            .when(
                !self.side.active && self.rows.iter().any(|r| r.details.unseen),
                |s| s.child(tab_attention::deck_mark(true, self.theme.dark, false)),
            )
            .on_click(cx.listener(|v, _, _, cx| v.toggle_activity(cx)))
            .into_any_element()
    }
    fn row_height(&self, index: usize) -> f32 {
        if self.side.active && !self.renaming_row(self.rows[index].key, false) {
            DETAIL
        } else {
            NORMAL
        }
    }
    fn rows_height(&self, indices: &[usize]) -> f32 {
        if self.side.active && self.side.rename.is_some() {
            indices.iter().map(|&i| self.row_height(i)).sum()
        } else {
            self.side.height() * indices.len() as f32
        }
    }
    fn side_row(
        &self,
        index: usize,
        id: Section,
        copy: bool,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let r = &self.rows[index];
        let key = r.key;
        let selected = self.selection == Some(key);
        let renaming = self.renaming_row(key, copy);
        let active = self.side.active && !renaming;
        let caption = match r.split {
            Some((n, count)) if self.language.is_chinese() => {
                format!("{} · 分屏 {n}/{count}", r.title)
            }
            Some((n, count)) => format!("{} · Split {n}/{count}", r.title),
            None => r.title.clone(),
        };
        let slot = detail::Slot::for_row(id, r.details.background, r.phase);
        let (frame, label) = if active {
            let frame = self.side.attention.activity_frame(
                key.pane,
                r.phase,
                r.details.unseen,
                selected,
                self.side.animate,
            );
            (frame, self.activity_label(r, id, caption, selected, p))
        } else {
            let waiting = r
                .details
                .waiting
                .as_deref()
                .unwrap_or(if self.language.is_chinese() {
                    "等待你操作"
                } else {
                    "Waiting for you"
                });
            let frame = self.side.attention.deck_frame(
                key.pane,
                r.phase,
                r.details.unseen,
                selected,
                Some(waiting),
                self.side.animate,
                self.side.foreground,
            );
            let text = if let Some(tab) = self.pending.tab(key).filter(|t| !t.initial_draft) {
                tab.sidebar_caption(self.language.is_chinese(), selected, p)
            } else {
                frame.label(
                    caption,
                    r.details.path.clone(),
                    13.,
                    Default::default(),
                    0.,
                    p.ink,
                    f32::INFINITY,
                )
            };
            let label = div()
                .min_w_0()
                .flex_1()
                .flex()
                .items_center()
                .gap(px(7.))
                .child(text.when(!selected, |s| s.opacity(0.7)))
                .when(self.side.pinned.contains(&key), |s| {
                    s.child(menu::pin(p.tertiary(), 8.5))
                })
                .when_some(
                    r.details.todos.as_ref().filter(|list| list.show_count()),
                    |s, list| s.child(detail::progress(list, selected, p)),
                );
            (frame, label)
        };
        let icon = frame.deck_icon(
            div()
                .size(px(20.))
                .flex_shrink_0()
                .child(self.conversation_tile(r, false, p)),
            self.theme.dark,
            active,
        );
        if renaming {
            return self.tab_name_editor(icon, p, cx);
        }
        let paused = !self.side.animate || self.side.hovered == Some((key, copy));
        let help = match (self.language.is_chinese(), r.split.is_some()) {
            (true, true) => "关闭分屏",
            (false, true) => "Close Pane",
            (true, false) => "关闭标签页",
            (false, false) => "Close Tab",
        };
        div()
            .id((if copy { "agents-pin" } else { "agents-pane" }, index))
            .relative()
            .when(!copy && !active, |s| s.top(px(self.side.tabs.shift(r.tab))))
            .when(!copy && !active && self.side.tabs.hidden(r.tab), |s| {
                s.opacity(0.)
            })
            .capture_any_mouse_down(cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                if header_context_click(e) {
                    v.open_sidebar_menu(key, copy, false, e, w, cx);
                    cx.stop_propagation();
                }
            }))
            .when(!copy, |s| {
                s.on_mouse_down(
                    MouseButton::Left,
                    cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                        v.press_sidebar_tab(key, e.position, cx);
                    }),
                )
            })
            .group("deck-tab")
            .on_hover(cx.listener(move |v, over: &bool, _, cx| {
                let hovered = if *over {
                    Some((key, copy))
                } else {
                    v.side.hovered.filter(|id| *id != (key, copy))
                };
                if hovered != v.side.hovered {
                    v.side.hovered = hovered;
                    cx.notify();
                }
            }))
            .h(px(self.side.height()))
            .w_full()
            .pl(px(11.))
            .pr(px(if active { 12.5 } else { 10. }))
            .rounded_full()
            .flex()
            .items_center()
            .gap(px(7.))
            .when(selected, |s| s.bg(p.selected))
            .when(!selected, |s| s.hover(move |s| s.bg(p.ink.opacity(0.04))))
            .child(icon)
            .child(label)
            .when(!active, |s| {
                s.child(
                    div()
                        .w(px(if slot.working { 30.5 } else { 9.5 }))
                        .flex_shrink_0(),
                )
            })
            .child(
                div()
                    .absolute()
                    .right(px(slot.right))
                    .top(px(slot.top))
                    .size(px(22.))
                    .flex_shrink_0()
                    .when(slot.working, |s| {
                        s.child(
                            div()
                                .absolute()
                                .inset_0()
                                .flex()
                                .items_center()
                                .justify_center()
                                .group_hover("deck-tab", |s| s.opacity(0.))
                                .child(self.side.dots.render(p.ink, paused)),
                        )
                    })
                    .child(
                        div()
                            .id((if copy { "close-pin" } else { "close-agent" }, index))
                            .size(px(22.))
                            .flex()
                            .items_center()
                            .justify_center()
                            .group("deck-tab-close")
                            .opacity(0.)
                            .group_hover("deck-tab", |s| s.opacity(1.))
                            .child(
                                div()
                                    .size(px(20.))
                                    .flex()
                                    .items_center()
                                    .justify_center()
                                    .rounded_full()
                                    .opacity(0.7)
                                    .group_hover("deck-tab-close", move |s| {
                                        s.opacity(1.).bg(p.ink.opacity(0.075))
                                    })
                                    .child(crate::chrome::toolbar::glyph(
                                        "close-pane",
                                        p.ink,
                                        false,
                                    )),
                            )
                            .deck_help(help)
                            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                            .on_click(cx.listener(move |v, _, w, cx| {
                                cx.stop_propagation();
                                v.close_sidebar_row(key, w, cx);
                            })),
                    ),
            )
            .on_click(cx.listener(move |v, _, _, cx| {
                if v.sidebar && (copy || (v.side.tabs.click() && !v.side.closed.contains(&id))) {
                    v.select(Some(key), cx);
                }
            }))
            .into_any_element()
    }
    pub(super) fn list(
        &mut self,
        p: Palette,
        width: f32,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        self.side
            .measure_notices(width, w, self.language.is_chinese());
        let zh = self.language.is_chinese();
        let mut list = div()
            .id("agents-list")
            .absolute()
            .top(px(49.))
            .bottom(px(44.))
            .w(px(width))
            .px(px(9.))
            .pb(px(12.))
            .overflow_y_scroll()
            .track_scroll(self.side.scroll())
            .on_any_mouse_down(cx.listener(|v, e: &MouseDownEvent, w, cx| {
                if header_context_click(e) {
                    v.open_background_actions(e, w, cx);
                    cx.stop_propagation();
                }
            }));
        let pins = self.pinned_rows();
        if !pins.is_empty() {
            list = list.child(
                div()
                    .h(px(HEAD))
                    .pl(px(13.))
                    .flex()
                    .items_center()
                    .gap(px(5.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink.opacity(0.5))
                    .child(menu::pin(p.ink.opacity(0.5), 9.))
                    .child(if zh { "已置顶" } else { "Pinned" }),
            );
            for n in pins {
                let row = &self.rows[n];
                list = list.child(self.side_row(
                    n,
                    Section::Session(row.key.host, row.session),
                    true,
                    p,
                    cx,
                ));
            }
            list = list.child(div().h(px(hosts::HOST_GAP)));
        }
        self.reconcile_session_drag();
        let mut lifted = None;
        let now = self.side.sampled_at.unwrap_or_else(Instant::now);
        let mut next_group = 0;
        for (n, block) in self.blocks(true).into_iter().enumerate() {
            if n > 0 {
                list = list.child(div().h(px(hosts::HOST_GAP)));
            }
            let first_group = next_group;
            next_group += block.groups.len();
            let mut body = div().w_full();
            if let Some(host) = &block.host {
                list = list.child(self.host_heading(
                    n,
                    host,
                    !block.groups.is_empty(),
                    block.frame,
                    width,
                    w,
                    p,
                    cx,
                ));
                if block.frame.height <= 0. {
                    continue;
                }
            }
            if block.offline {
                body = body.child(self.offline_host(n, &self.side.hosts[n], p, cx));
            }
            let mut group_y = block.start() + block.frame.shift;
            let mut groups = block.groups;
            let empty = self.side.active && groups.is_empty();
            if !block.offline && !self.side.active && groups.is_empty() && self.side.filtering() {
                body = body.child(
                    div()
                        .h(px(NORMAL))
                        .px(px(11.))
                        .flex()
                        .items_center()
                        .text_size(px(11.5))
                        .text_color(p.tertiary())
                        .child(if zh {
                            "无匹配线程"
                        } else {
                            "No matching threads"
                        }),
                );
            }
            if empty {
                if let Some(row) = self.current() {
                    groups.push((Section::Session(row.key.host, row.session), vec![]));
                }
            }
            for (ordinal, (id, indices)) in groups.into_iter().enumerate() {
                let i = ordinal + first_group;
                let Some(first) = indices
                    .first()
                    .map(|n| &self.rows[*n])
                    .or_else(|| self.current())
                else {
                    continue;
                };
                let frame = if empty {
                    Frame::end(false)
                } else {
                    self.side.frame(id)
                };
                let mut title = id.title(first, zh);
                if let Some(host) = block.host.as_ref().filter(|h| h.id.is_some()) {
                    if let Some(name) = title.strip_suffix(&format!(" · {}", host.name)) {
                        title = name.to_owned();
                    }
                }
                let session = matches!(id, Section::Session(..));
                let controls = if session { 46. } else { 22. };
                let badge = if id.blocked() { 8. } else { 0. };
                let mut font = w.text_style().font();
                font.weight = FontWeight::MEDIUM;
                let title = caption::middle_with_font(
                    w,
                    &title,
                    11.,
                    width - 22. - 14. - 2. - controls - badge,
                    font,
                );
                let first_key = first.key;
                let head = div()
                    .id(("agents-section", i))
                    .group("deck-folder")
                    .h(px(HEAD))
                    .rounded(px(6.))
                    .relative()
                    .bottom(px(2.))
                    .pr(px(5.))
                    .flex()
                    .items_center()
                    .gap(px(2.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink.opacity(0.5))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .pl(px(13.))
                            .h_full()
                            .flex()
                            .items_center()
                            .gap(px(4.))
                            .when(session && !empty, |s| {
                                s.on_mouse_down(
                                    MouseButton::Left,
                                    cx.listener(move |v, e: &MouseDownEvent, _, _| {
                                        v.press_session(id, e.position);
                                    }),
                                )
                            })
                            .child(div().min_w_0().truncate().child(title))
                            .when(id.blocked(), |s| {
                                s.child(
                                    div()
                                        .size(px(4.))
                                        .flex_shrink_0()
                                        .rounded_full()
                                        .bg(rgb(0xb75056)),
                                )
                            }),
                    )
                    .when(session, |s| {
                        s.child(
                            div()
                                .id(("new-in-session", i))
                                .deck_help(if zh {
                                    "在当前 Session 新建 Tab (Ctrl+T)"
                                } else {
                                    "New Tab in Session (Ctrl+T)"
                                })
                                .size(px(22.))
                                .flex_shrink_0()
                                .flex()
                                .items_center()
                                .justify_center()
                                .opacity(0.)
                                .group_hover("deck-folder", |s| s.opacity(0.5))
                                .hover(|s| s.opacity(1.))
                                .child(session_header::glyph(true, 0., p.ink))
                                .on_click(cx.listener(move |v, _, _, cx| {
                                    cx.stop_propagation();
                                    v.create_pending(false, Some(first_key), cx);
                                })),
                        )
                    })
                    .child(
                        div()
                            .id(("deck-section-fold", i))
                            .deck_help(match (self.side.closed.contains(&id), zh, session) {
                                (true, true, true) => "展开 Session",
                                (false, true, true) => "折叠 Session",
                                (true, false, true) => "Expand Session",
                                (false, false, true) => "Collapse Session",
                                (true, true, false) => "展开分组",
                                (false, true, false) => "折叠分组",
                                (true, false, false) => "Expand group",
                                (false, false, false) => "Collapse group",
                            })
                            .size(px(22.))
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .justify_center()
                            .opacity(0.)
                            .group_hover("deck-folder", |s| s.opacity(0.5))
                            .hover(|s| s.opacity(1.))
                            .child(session_header::glyph(false, frame.height, p.ink))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                cx.stop_propagation();
                                v.fold(id, cx);
                            })),
                    )
                    .when(!empty && matches!(id, Section::Session(..)), |s| {
                        s.capture_any_mouse_down(cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                            if header_context_click(e) {
                                v.open_sidebar_menu(first_key, false, true, e, w, cx);
                                cx.stop_propagation();
                            }
                        }))
                    })
                    .on_click(cx.listener(move |v, e: &gpui::ClickEvent, w, cx| {
                        if v.sidebar && (!session || v.side.sessions.click()) {
                            if !empty && matches!(id, Section::Session(..)) && e.click_count() == 2
                            {
                                v.begin_sidebar_rename(first_key, false, true, w, cx);
                            } else {
                                v.fold(id, cx);
                            }
                        }
                    }));
                let head = if self.renaming_group(id) {
                    // Reserve the hidden buttons exactly as in the display row.
                    div()
                        .h(px(HEAD))
                        .relative()
                        .bottom(px(2.))
                        .pl(px(13.))
                        .pr(px(5. + controls + 2.))
                        .flex()
                        .items_center()
                        .child(self.rename_editor(None, p, cx))
                        .into_any_element()
                } else {
                    head.into_any_element()
                };
                if ordinal != 0 {
                    body = body.child(div().h(px(GAP)));
                    group_y += GAP;
                }
                let height = self.rows_height(&indices);
                let size = HEAD + height * frame.height;
                let mut group = div().w_full().child(head);
                if frame.height > 0. && !indices.is_empty() {
                    let rows = div()
                        .absolute()
                        .top(px(frame.shift))
                        .left_0()
                        .w_full()
                        .h(px(height))
                        .opacity(frame.alpha)
                        .children(
                            indices
                                .into_iter()
                                .map(|n| self.side_row(n, id, false, p, cx)),
                        );
                    group = group.child(
                        div()
                            .relative()
                            .overflow_hidden()
                            .h(px(height * frame.height))
                            .w_full()
                            .child(transition::layer(rows, !self.side.closed.contains(&id))),
                    );
                }
                let dy = self.side.sessions.offset(id, now);
                if self.side.sessions.lifted() == Some(id) {
                    body = body.child(div().h(px(size)));
                    lifted = Some(sessions::card(group, group_y + dy, width, p));
                } else {
                    body = body.child(group.when(dy != 0., |s| s.relative().top(px(dy))));
                }
                group_y += size;
            }
            if empty {
                body = body.child(
                    div()
                        .text_size(px(12.))
                        .text_color(p.tertiary())
                        .px(px(13.))
                        .py(px(8.))
                        .child(match (self.side.filtering(), zh) {
                            (true, true) => "没有匹配的标签页",
                            (true, false) => "No matching tabs",
                            (false, true) => "没有进程在报告活动",
                            (false, false) => "No processes reporting activity",
                        }),
                );
            }
            if let Some(host) = block.host {
                let open = !self.side.closed.contains(&Section::Host(host.id));
                list = list.child(
                    div()
                        .relative()
                        .overflow_hidden()
                        .w_full()
                        .h(px(block.body * block.frame.height))
                        .child(transition::layer(
                            body.absolute()
                                .left_0()
                                .top(px(block.frame.shift))
                                .h(px(block.body))
                                .opacity(block.frame.alpha),
                            open,
                        )),
                );
            } else {
                list = list.child(body);
            }
        }
        list.children(lifted).into_any_element()
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn sidebar_dot_sample(&self) -> Option<u128> {
        self.side.dots.last_sample()
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn activity_report(&self, pane: Uuid) -> (Option<Phase>, bool) {
        let row = self.rows.iter().find(|r| r.key.pane == pane).unwrap();
        (row.phase, row.details.unseen)
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn activity_state(&self) -> (bool, usize, usize) {
        let groups = self.side.groups(&self.rows);
        (
            self.side.active,
            groups.len(),
            groups
                .iter()
                .filter(|(key, _)| !self.side.closed.contains(key))
                .map(|(_, rows)| rows.len())
                .sum(),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn muted_tabs_keep_their_report_in_the_normal_sidebar() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut a = fugue_protocol::BlockActivity::idle(0);
        a.phase = Phase::Blocked;
        a.seen = false;
        *pane.activity.lock().unwrap() = Some(a);
        let (phase, visible) = report(&pane, false);
        assert_eq!(phase, Some(Phase::Blocked));
        assert!(visible.unseen && !visible.muted);
        let (phase, quiet) = report(&pane, true);
        assert_eq!(phase, Some(Phase::Blocked));
        assert!(quiet.muted && quiet.unseen);
        pane.activity.lock().unwrap().as_mut().unwrap().seen = true;
        assert!(!report(&pane, true).1.unseen);
    }
    #[test]
    fn split_reports_keep_first_nonempty_waiting_line() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut a = fugue_protocol::BlockActivity::idle(0);
        a.phase = Phase::Blocked;
        a.blocked = Some(fugue_protocol::BlockedDetail {
            kind: fugue_protocol::BlockedKind::Question,
            detail: None,
            message: "  \n  是否  继续？\n暂存一份".into(),
        });
        *pane.activity.lock().unwrap() = Some(a);
        assert_eq!(
            report(&pane, false).1.waiting.as_deref(),
            Some("是否 继续？")
        );
    }
    #[test]
    fn remote_paths_follow_home_boundaries_and_preserve_local_paths() {
        for (raw, shown) in [
            ("/home/用户/项目", "~/项目"),
            ("/Users/alice", "~"),
            ("/root", "~"),
            ("/root/src", "~/src"),
            ("/rooted/src", "/rooted/src"),
            ("/home//project", "/home//project"),
            ("/srv/home/user", "/srv/home/user"),
            (r"~\work", r"~\work"),
            ("~/src", "~/src"),
        ] {
            assert_eq!(abbreviated_path(raw, true), shown);
            assert_eq!(abbreviated_path(raw, false), raw);
        }
        let (pane, _) = TerminalPane::fixture_focus();
        let raw = "/home/alice/Projects";
        *pane.cwd.lock().unwrap() = raw.into();
        assert_eq!(title_path(&pane, "Terminal", raw, true), "~/Projects");
        assert_eq!(title_path(&pane, "Shell ~/Projects", raw, true), "");
        assert_eq!(title_path(&pane, raw, raw, true), "");
        assert!(generic_title("Claude CODE") && !generic_title("Editor"));
    }

    #[test]
    fn directory_is_suppressed_for_custom_and_repeated_titles() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        *pane.cwd.lock().unwrap() = r"C:\Projects\Meridian".into();
        let path = pane.short_cwd();
        assert_eq!(title_path(&pane, "Terminal", &path, false), path);
        assert!(title_path(&pane, &format!("Terminal {path}"), &path, false).is_empty());
        *pane.label.lock().unwrap() = Some("Build".into());
        assert!(title_path(&pane, "Build", &path, false).is_empty());
    }
    #[test]
    fn missing_report_time_survives_selection_but_resets_when_regrouped() {
        let saved = Some((Group::Working, 1000));
        assert_eq!(started(0, None, Group::Working, 1000), 1000);
        assert_eq!(started(0, saved, Group::Working, 71000), 1000);
        assert_eq!(started(0, saved, Group::Done, 71000), 71000);
        assert_eq!(started(11000, None, Group::Working, 71000), 11000);
        assert_eq!(started(11000, saved, Group::Working, 71000), 1000);
        assert_eq!(started(11000, saved, Group::Failed, 71000), 11000);
    }
    #[test]
    fn compact_age_matches_the_sidebar_boundaries() {
        for (elapsed, label) in [
            (-10, "now"),
            (59999, "now"),
            (60000, "1m"),
            (3600000, "1h"),
            (86400000, "1d"),
        ] {
            assert_eq!(age(elapsed), label);
        }
    }
    #[test]
    fn rows_fade_before_the_spring_settles_and_reverse_in_place() {
        let half = Frame::end(false).at(true, 0.08);
        assert!(half.height > half.alpha && half.shift < 0.);
        assert_eq!(half.at(false, 0.).height, half.height);
        let faded = Frame::end(false).at(true, 0.16);
        assert!(faded.height > 0. && faded.alpha == 0.);
        let mut side = Sidebar::default();
        let key = Section::Activity(Group::Blocked);
        side.fold(key, false);
        assert_eq!(side.frame(key).height, 0.);
        side.fold(key, true);
        assert_eq!(side.motion[&key].1.shift, -14.);
        assert!(!side.closed.contains(&key));
    }
}
