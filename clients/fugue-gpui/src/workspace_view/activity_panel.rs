//! Horizontal-tab activity popover. See WorkspaceActivity.swift.
use super::sidebar_activity::{age, next_age, now_ms, title};
use super::*;
use crate::notifications::Notifications;
use fugue_protocol::{Group, ProgramStatusRecord};
use std::time::Instant;

const HEADER: f32 = 26.;
const ROW: f32 = 44.;
const MAX_LIST: f32 = 360.;
const WIDTH: f32 = 300.;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) enum Id {
    Tab(Uuid),
    // WorkspaceActivityProjection keys a process by tab, pane and report.
    // A pane can move intact to another tab while the popover is open.
    Process(Uuid, Uuid, String),
}
#[derive(Clone, Debug)]
struct Entry {
    id: Id,
    tab: Uuid,
    pane: Uuid,
    group: Group,
    since: i64,
    label: String,
    program: usize,
    mark: Option<SharedString>,
    counts: Option<(u32, u32)>,
    can_close: bool,
}
#[derive(Default, Clone)]
struct List {
    rows: Vec<Entry>,
    any: bool,
}
impl List {
    fn index(&self, id: Option<&Id>) -> Option<usize> {
        self.rows.iter().position(|row| Some(&row.id) == id)
    }
    // A grouped tab keeps its row ID even when a different split pane
    // takes priority. A process can also move to a different tab.
    fn target(&self, id: &Id, owner: Option<(Uuid, Uuid)>) -> Option<&Entry> {
        self.rows
            .iter()
            .find(|row| &row.id == id && owner.is_none_or(|pair| pair == (row.tab, row.pane)))
    }
    fn top(&self, index: usize) -> f32 {
        let groups = 1 + self.rows[..=index]
            .windows(2)
            .filter(|r| r[0].group != r[1].group)
            .count();
        HEADER * groups as f32 + index as f32 * ROW
    }
    fn height(&self) -> f32 {
        if self.rows.is_empty() {
            40.
        } else {
            (self.top(self.rows.len() - 1) + ROW).min(MAX_LIST)
        }
    }
}
use crate::terminal::status::phase;
fn process_rank(p: Phase) -> u8 {
    match p {
        Phase::Blocked => 0,
        Phase::Error => 1,
        Phase::Done => 2,
        Phase::Working => 3,
        Phase::Idle => 4,
    }
}
fn included(prefs: &Notifications, p: Phase) -> bool {
    if p == Phase::Idle {
        prefs.include_idle_processes
    } else {
        prefs.enabled(p)
    }
}
fn label(r: &ProgramStatusRecord) -> Option<&str> {
    [&r.title, &r.app]
        .into_iter()
        .find(|s| !s.is_empty())
        .map(String::as_str)
}
fn entries(s: &SessionModel, prefs: &Notifications, query: &str) -> List {
    let processes = prefs.show_processes_in_activity;
    let mut rows = Vec::new();
    for tab in &s.tabs {
        let panes = tab.pane_ids();
        let can_close = s.tabs.len() > 1 || panes.len() > 1;
        let mut server_candidates = Vec::new();
        let mut server_activity = false;
        let mut local_target = None;
        let mut latest = i64::MIN;
        let mut local_best = 5;
        let mut local_group = Group::Done;
        for &pid in &panes {
            let Some(p) = s.panes.get(&pid).filter(|p| !p.exit.finished()) else {
                continue;
            };
            let mut records = Vec::new();
            let mut todos = None;
            let mut agent = false;
            let server;
            {
                let raw = p.reports.lock().unwrap();
                let raw = raw.as_ref();
                let activity = p.activity.lock().unwrap();
                // A local summary is derived from these same rows. It is not another process.
                let a = activity
                    .as_ref()
                    .filter(|_| p.local_status.is_none() || raw.is_none());
                server = a.is_some();
                if let Some(a) = a {
                    agent = a.agent.is_some();
                    todos = a
                        .todos
                        .as_ref()
                        .filter(|t| t.done < t.total)
                        .map(|t| (t.done, t.total));
                    // An idle block without an explicit idle report isn't a process.
                    let source = raw
                        .into_iter()
                        .flat_map(|map| map.values())
                        .find(|r| phase(r.state) == Some(a.phase));
                    if included(prefs, a.phase) && (a.phase != Phase::Idle || source.is_some()) {
                        let name = source
                            .and_then(label)
                            .or_else(|| a.agent.as_ref().map(|a| a.as_str()));
                        records.push((String::new(), a.phase, a.since_ms, name.map(str::to_owned)));
                    }
                    // WorkspaceActivityList admits a pane only if a visible
                    // root or child process reports. Once admitted, only its
                    // server root can represent it in the grouped list.
                    if !processes {
                        server_activity |= !records.is_empty() || raw.into_iter().flatten().any(|(id, r)| {
                            !id.is_empty() && phase(r.state).is_some_and(|p| included(prefs, p))
                        });
                    }
                }
                if processes || a.is_none() {
                    for (id, r) in raw.into_iter().flatten() {
                        if id.is_empty() && a.is_some() {
                            continue;
                        }
                        if let Some(phase) = phase(r.state).filter(|p| included(prefs, *p)) {
                            records.push((
                                id.clone(),
                                phase,
                                r.updated_at_ms,
                                label(r).map(str::to_owned),
                            ));
                        }
                    }
                }
            }
            // ProgramStatus.priority orders Done before Working in an individual pane.
            records.sort_by_key(|(_, p, _, _)| process_rank(*p));
            for (key, phase, since, name) in records {
                let label = if processes { name } else { None }
                    .or_else(|| tab.label.clone())
                    .unwrap_or_else(|| p.program_title());
                let group = phase.group().unwrap_or(Group::Done);
                let row = Entry {
                    id: if processes {
                        Id::Process(tab.id, pid, key)
                    } else {
                        Id::Tab(tab.id)
                    },
                    tab: tab.id,
                    pane: pid,
                    group,
                    since,
                    label,
                    can_close,
                    counts: todos,
                    program: crate::program::for_pane(p),
                    mark: p.command_initial(),
                };
                if processes {
                    rows.push(row)
                } else if server {
                    server_candidates.push((
                        (
                            phase.group().map_or(4, |g| g as usize),
                            !agent,
                            std::cmp::Reverse(since),
                        ),
                        row,
                    ));
                } else {
                    latest = latest.max(since);
                    let rank = process_rank(phase);
                    if rank < local_best {
                        local_best = rank;
                        local_group = group;
                    }
                    // The focused pane wins only among reporting panes.
                    // Otherwise the first eligible pane in layout order
                    // owns the label, icon, navigation and Close button.
                    if local_target.is_none() || pid == tab.focused_pane {
                        local_target = Some(row);
                    }
                }
            }
        }
        if server_activity {
            if let Some((_, row)) = server_candidates.into_iter().min_by_key(|(rank, _)| *rank) {
                rows.push(row);
            }
        } else if let Some(mut row) = local_target {
            // State and age are independent of the navigation target.
            row.group = local_group;
            row.since = latest;
            rows.push(row);
        }
    }
    let any = !rows.is_empty();
    let query = query.trim().to_lowercase();
    if !query.is_empty() && !s.name.to_lowercase().contains(&query) {
        rows.retain(|r| {
            r.label.to_lowercase().contains(&query)
                || (query.starts_with('~')
                    && s.panes[&r.pane].short_cwd().to_lowercase().contains(&query))
                || s.panes[&r.pane]
                    .cwd
                    .lock()
                    .unwrap()
                    .to_lowercase()
                    .contains(&query)
        });
    }
    rows.sort_by_key(|r| r.group);
    List { rows, any }
}
// The popover gives keyboard and pointer ownership back immediately.
// During the exit animation draw only the outgoing list, even if the
// terminal reports a status change or the selection is acknowledged.
struct Dismissal {
    session: Uuid,
    since: Instant,
    rows: List,
    // The outgoing filter must not overwrite the restored Find layout.
    filter: settings_line::Line,
}

fn transition(from: f32, to: f32, elapsed: f32) -> f32 {
    let remaining = (1. - elapsed / 0.15).clamp(0., 1.);
    to + (from - to) * remaining.powi(3)
}

#[derive(Default)]
pub(super) struct State {
    pub anchors: HashMap<Id, Uuid>,
    pub query: String,
    rendered_query: String,
    pub filter_focused: bool,
    keyboard_top: Option<f32>,
    pub selected: Option<Id>,
    pub hover: Option<Id>,
    pub scroll: gpui::ScrollHandle,
    pub menu: Option<(Point<Pixels>, usize)>,
    viewport_height: Option<f32>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub elapsed: Option<f32>,
    next_age: Option<i64>,
    opened: Option<Instant>,
    closing: Option<Dismissal>,
    from: f32,
}
impl State {
    fn opacity(&self, now: Instant) -> f32 {
        let (start, to) = if let Some(opened) = self.opened {
            (opened, 1.)
        } else if let Some(close) = &self.closing {
            (close.since, 0.)
        } else {
            return 0.;
        };
        let elapsed = now.saturating_duration_since(start).as_secs_f32();
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let elapsed = self.elapsed.unwrap_or(elapsed);
        transition(self.from, to, elapsed)
    }

    pub fn due(&self) -> bool {
        self.next_age.is_some_and(|at| now_ms() >= at)
    }
    fn reveal(&self, list: &List, i: usize) {
        let top = list.top(i);
        let bottom = top + ROW;
        let current = -f32::from(self.scroll.offset().y);
        let offset = if i == 0 {
            0.
        } else {
            current
                .min(top)
                .max(bottom - self.viewport_height.unwrap_or_else(|| list.height()))
        };
        self.scroll.set_offset(gpui::point(px(0.), px(-offset)));
    }
    // Keep keyboard selection on the same process when a report moves it to
    // another group. Unrelated updates must not undo manual scrolling.
    fn sync_selection(&mut self, list: &List, height: f32) {
        if self.rendered_query != self.query {
            self.rendered_query.clone_from(&self.query);
        }
        let resized = self.viewport_height.replace(height) != Some(height);
        let Some(i) = list.index(self.selected.as_ref()) else {
            self.select(list, 0);
            return;
        };
        let moved = self.keyboard_top.is_some_and(|top| top != list.top(i));
        if moved {
            self.keyboard_top = Some(list.top(i));
        }
        if resized || moved {
            self.reveal(list, i);
        }
    }
    // Enter can arrive in the same frame as opening the panel or
    // committing a filter. Use the first match if that edit invalidated
    // the selection. A disappearing process alone must not redirect Enter.
    fn submitted<'a>(&self, list: &'a List) -> Option<&'a Entry> {
        if let Some(id) = &self.selected {
            let selected = list.target(id, None);
            if selected.is_some() || self.rendered_query == self.query {
                return selected;
            }
        }
        list.rows.first()
    }

    fn select(&mut self, list: &List, delta: i32) {
        if list.rows.is_empty() {
            self.keyboard_top = None;
            self.selected = None;
            return;
        }
        let i = (list.index(self.selected.as_ref()).unwrap_or(0) as i32 + delta)
            .clamp(0, list.rows.len() as i32 - 1) as usize;
        self.selected = Some(list.rows[i].id.clone());
        self.keyboard_top = Some(list.top(i));
        self.reveal(list, i);
    }
}
impl FugueWorkspace {
    pub(super) fn panel_close_anchor(&self, scope: CloseScope) -> Option<(f32, f32)> {
        let CloseScope::Pane(pid) = scope else {
            return None;
        };
        if !self.panel_open() {
            return None;
        }
        let id = self.activity_panel.hover.as_ref()?;
        let key = self.activity_panel.anchors.get(id)?;
        let list = self.panel_list();
        if list.rows.get(list.index(Some(id))?)?.pane != pid {
            return None;
        }
        let rect = self.tab_preview.rows.frame(*key)?;
        Some((rect.center().x.into(), rect.bottom().into()))
    }
    pub(super) fn activity_shown(&self) -> bool {
        if self.prefs.tab_style.is_sidebar() {
            self.activity_sidebar.shown
        } else {
            self.panel_open()
        }
    }
    pub(super) fn panel_open(&self) -> bool {
        self.activity_panel.opened.is_some()
            && !self.prefs.tab_style.is_sidebar()
            && matches!(self.overlay, ActiveOverlay::None)
    }
    pub(super) fn activity_filter_active(&self) -> bool {
        self.window_active
            && self.activity_panel.filter_focused
            && self.activity_panel.menu.is_none()
            && self.close_prompt.is_none()
    }
    pub(super) fn dismiss_activity_panel(&mut self) {
        if self.activity_panel.opened.is_none() {
            return;
        }
        if self.panel_open() && self.window_active && self.activity_motion() {
            let now = Instant::now();
            let rows = self.panel_list();
            let state = &mut self.activity_panel;
            state.from = state.opacity(now);
            state.opened = None;
            state.menu = None;
            state.filter_focused = false;
            self.palette_query.blur();
            state.closing = Some(Dismissal {
                session: self.active_session,
                since: now,
                filter: std::mem::take(&mut self.palette_query),
                rows,
            });
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            {
                state.elapsed = None;
            }
        } else {
            self.activity_panel = State::default();
        }
        self.tab_preview.clear();
        if matches!(self.overlay, ActiveOverlay::None) {
            self.palette_query.blur();
        }
    }
    fn activity_motion(&self) -> bool {
        self.prefs.motion != Motion::Off && !crate::config::reduce_motion()
    }

    pub(super) fn toggle_activity_panel(&mut self, w: &mut Window) {
        if self.panel_open() {
            self.dismiss_activity_panel();
            self.focus_navigation_target(w);
        } else {
            self.blur_find();
            self.tab_preview.clear();
            self.filter_focused = false;
            self.ime_preedit = None;
            self.palette_query = Default::default();
            self.palette_query.focus("", false);
            let now = Instant::now();
            self.activity_panel = State {
                from: self.activity_panel.opacity(now),
                opened: Some(now),
                ..Default::default()
            };
        }
        self.focus_handle.focus(w);
    }
    fn panel_list(&self) -> List {
        self.active_session()
            .map(|s| entries(s, &self.prefs.notifications, &self.activity_panel.query))
            .unwrap_or_default()
    }
    fn choose_activity(&mut self, press: Option<(&Id, Uuid, Uuid)>, w: &mut Window) {
        let list = self.panel_list();
        let target = match press {
            Some((id, tab, pane)) => list.target(id, Some((tab, pane))),
            None => self.activity_panel.submitted(&list),
        };
        let Some(row) = target else { return };
        if let Some(s) = self.active_session_mut() {
            s.focus_in_tab(row.tab, row.pane);
        }
        self.toggle_activity_panel(w);
    }
    fn activity_option(&mut self, i: usize) {
        let n = &mut self.prefs.notifications;
        let flag = if i == 0 {
            &mut n.include_idle_processes
        } else {
            &mut n.show_processes_in_activity
        };
        *flag = !*flag;
        self.prefs.save();
        self.activity_panel.menu = None;
        self.activity_panel.hover = None;
        self.tab_preview.clear();
    }
    pub(super) fn panel_key(
        &mut self,
        k: &gpui::Keystroke,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if let Some((_, i)) = &mut self.activity_panel.menu {
            match k.key.as_str() {
                "up" | "down" => *i = 1 - *i,
                "enter" | "space" => {
                    let i = *i;
                    self.activity_option(i)
                }
                "escape" => self.activity_panel.menu = None,
                _ => {}
            }
            return true;
        }
        let key = k.key.as_str();
        let chord = crate::shortcuts::stroke(k);
        if chord == "ctrl-."
            || self
                .prefs
                .shortcuts
                .lookup(&chord)
                .is_some_and(|a| a.command == AppCommand::ToggleActivity)
        {
            self.toggle_activity_panel(w);
            return true;
        }
        if self
            .palette_query
            .marked(&self.activity_panel.query)
            .is_some()
        {
            if key == "escape" {
                self.palette_query.blur();
            }
            return true;
        }
        if !k.modifiers.control && !k.modifiers.alt && !k.modifiers.platform {
            match key {
                "escape" => {
                    self.toggle_activity_panel(w);
                    return true;
                }
                "up" | "down" => {
                    let list = self.panel_list();
                    self.activity_panel
                        .select(&list, if key == "up" { -1 } else { 1 });
                    self.tab_preview.clear();
                    return true;
                }
                "enter" => {
                    self.choose_activity(None, w);
                    return true;
                }
                _ => {}
            }
        }
        if self
            .palette_query
            .key(&mut self.activity_panel.query, k, false, cx)
            .is_some()
        {
            self.activity_panel.filter_focused = true;
            self.tab_preview.clear();
            return true;
        }
        if k.modifiers.control || k.modifiers.alt || k.modifiers.platform {
            return false;
        }
        if let Some(s) = k.key_char.as_deref().filter(|s| !s.is_empty()) {
            self.activity_panel.filter_focused = true;
            self.palette_query
                .commit(&mut self.activity_panel.query, None, s, false);
            self.tab_preview.clear();
        }
        true
    }
}
// DirectWrite can still use proportional figures with the tnum feature.
// Reserve one cell per digit at 11 pt so progress changes don't shift the
// checklist, slash, or the bar in a hover card.
pub(super) fn todo_counts(done: u32, total: u32) -> impl IntoElement {
    div()
        .flex()
        .flex_shrink_0()
        .text_size(px(11.))
        .font_weight(FontWeight::MEDIUM)
        .children(format!("{done}/{total}").chars().map(|ch| {
            div()
                .w(px(if ch == '/' { 4.5 } else { 7. }))
                .flex_shrink_0()
                .text_center()
                .child(ch.to_string())
        }))
}

pub(super) fn todo_progress(done: u32, total: u32, ink: Hsla) -> impl IntoElement {
    let color = ink.opacity(0.62);
    let check = gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let p = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.15));
            path.move_to(p(0.5, 2.));
            path.line_to(p(1.8, 3.3));
            path.line_to(p(4., 0.7));
            for (x, y, end) in [(5., 2., 11.), (1., 7., 3.), (5., 7., 11.)] {
                path.move_to(p(x, y));
                path.line_to(p(end, y));
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color);
            }
        },
    )
    .w(px(11.))
    .h(px(9.));
    div()
        .flex()
        .items_center()
        .gap(px(3.))
        .flex_shrink_0()
        .text_color(color)
        .child(check)
        .child(todo_counts(done, total))
}
fn filter_icon(ink: Hsla) -> impl IntoElement {
    div()
        .relative()
        .size(px(14.))
        .rounded_full()
        .border_1()
        .border_color(ink)
        .child(
            gpui::canvas(
                |_, _, _| (),
                move |b, _, w, _| {
                    let p = |x, y| b.origin + gpui::point(px(x), px(y));
                    let mut path = gpui::PathBuilder::stroke(px(1.2));
                    for (x, y) in [(3., 4.5), (4.5, 7.), (6., 9.5)] {
                        path.move_to(p(x, y));
                        path.line_to(p(14. - x, y));
                    }
                    if let Ok(path) = path.build() {
                        w.paint_path(path, ink);
                    }
                },
            )
            .absolute()
            .inset_0(),
        )
}
impl FugueWorkspace {
    fn activity_row_hover(
        &self,
        id: Id,
        tab: Uuid,
        anchor: Uuid,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let owner = cx.weak_entity();
        let target = tab_preview::Target {
            session: self.active_session,
            tab,
            activity: Some(anchor),
        };
        let previous = self.activity_panel.hover.as_ref() == Some(&id);
        let keyboard = self.activity_panel.keyboard_top.is_some();
        let enabled =
            self.window_active && self.activity_panel.menu.is_none() && self.close_prompt.is_none();
        let free = self.chrome_press.is_none();
        gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |_, hit, w, cx| {
                if !enabled {
                    return;
                }
                // A live status change or a wheel event can move a different
                // row underneath the pointer without sending WM_MOUSEMOVE.
                // Use the final clipped hitbox, not the unscrolled row frame.
                let hovered = move |w: &Window| {
                    hit.is_hovered(w) && (!cfg!(windows) || w.is_window_hovered())
                };
                let mut last = previous;
                let mut arm = keyboard;
                if free && !cx.has_active_drag() {
                    let over = hovered(w);
                    if previous != over && (!over || !keyboard) {
                        last = over;
                        let owner = owner.clone();
                        let id = id.clone();
                        let point = w.mouse_position();
                        w.defer(cx, move |w, cx| {
                            if w.mouse_position() == point {
                                let _ = owner.update(cx, |v, cx| {
                                    v.set_activity_hover(&id, target, over, cx)
                                });
                            }
                        });
                    }
                }
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() {
                        return;
                    }
                    let over = hovered(w) && e.pressed_button.is_none() && !cx.has_active_drag();
                    if last != over || (arm && over) {
                        arm = false;
                        last = over;
                        let _ =
                            owner.update(cx, |v, cx| v.set_activity_hover(&id, target, over, cx));
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }

    fn set_activity_hover(
        &mut self,
        id: &Id,
        target: tab_preview::Target,
        over: bool,
        cx: &mut Context<Self>,
    ) {
        if !self.panel_open()
            || !self.window_active
            || self.close_prompt.is_some()
            || self.activity_panel.menu.is_some()
            || self.active_session != target.session
            || self.activity_panel.anchors.get(id).copied() != target.activity
        {
            return;
        }
        if over {
            self.activity_panel.keyboard_top = None;
            self.activity_panel.selected = Some(id.clone());
            self.activity_panel.hover = Some(id.clone());
        } else if self.activity_panel.hover.as_ref() == Some(id) {
            self.activity_panel.hover = None;
        }
        self.tab_preview.hover(target, over, Instant::now());
        cx.notify();
    }

    fn activity_row(
        &self,
        row: Entry,
        anchor: Uuid,
        session: String,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let live = self.panel_open();
        let active = self.activity_panel.selected.as_ref() == Some(&row.id);
        let close = row.can_close
            && self.activity_panel.hover.as_ref() == Some(&row.id)
            && self.activity_panel.menu.is_none();
        let text = if active {
            t.accent_on_solid
        } else {
            t.foreground
        };
        let sub = text.opacity(if active { 0.8 } else { 0.5 });
        let sid = self.active_session;
        let (tid, pid) = (row.tab, row.pane);
        let id = row.id;
        let close_id = id.clone();
        div()
            .id(("activity-row", anchor.as_u128() as u64))
            .w_full()
            .relative()
            .flex()
            .items_center()
            .gap(px(9.))
            .h(px(ROW))
            .flex_shrink_0()
            .px(px(10.))
            .rounded(px(10.))
            .when(active, |d| d.bg(t.accent_solid))
            .child(self.single_program_tile(row.program, row.mark, 1.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .w_full()
                            .truncate()
                            .text_size(px(13.))
                            .line_height(px(16.))
                            .text_color(text)
                            .child(row.label),
                    )
                    .child(
                        div()
                            .w_full()
                            .flex()
                            .items_center()
                            .gap(px(6.))
                            .text_size(px(11.))
                            .line_height(px(13.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(sub)
                            .child(div().flex_1().min_w_0().truncate().child(session))
                            .when_some(row.counts, |d, (done, total)| {
                                d.child(
                                    div()
                                        .flex_shrink_0()
                                        .when(close, |d| d.opacity(0.))
                                        .child(todo_progress(done, total, text)),
                                )
                            })
                            .child(
                                div()
                                    .flex_shrink_0()
                                    .when(close, |d| d.opacity(0.))
                                    .child(age(row.since, now_ms())),
                            ),
                    ),
            )
            .when(live, |d| {
                d.cursor_pointer()
                    .child(self.tab_preview.rows.measure(anchor))
                    .child(self.activity_row_hover(id.clone(), tid, anchor, cx))
                    .primary_action(
                        ChromeControl::ActivityRow(anchor, tid, pid),
                        cx,
                        move |v, w, cx| {
                            if v.panel_open()
                                && v.active_session == sid
                                && v.activity_panel.menu.is_none()
                                && v.close_prompt.is_none()
                            {
                                v.choose_activity(Some((&id, tid, pid)), w);
                                cx.notify();
                            }
                        },
                    )
            })
            .when(close, |d| {
                let target = ChromeControl::ActivityClose(anchor, tid, pid);
                d.child(
                    div()
                        .id(("activity-close", anchor.as_u128() as u64))
                        .absolute()
                        .top(px(11.))
                        .right(px(6.))
                        .size(px(22.))
                        .text_color(if active { text } else { t.secondary })
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(find::close_icon())
                        .when(live, |d| {
                            d.child(
                                self.tips
                                    .anchor(target, self.tr("Close Pane"), String::new()),
                            )
                            .primary_action(
                                target,
                                cx,
                                move |v, w, cx| {
                                    if v.panel_open()
                                        && v.active_session == sid
                                        && v.activity_panel.menu.is_none()
                                        && v.close_prompt.is_none()
                                        && v.panel_list()
                                            .target(&close_id, Some((tid, pid)))
                                            .is_some_and(|r| r.can_close)
                                    {
                                        v.tab_preview.clear();
                                        v.request_close(CloseScope::Pane(pid), w, cx);
                                    }
                                },
                            )
                        }),
                )
            })
    }
    fn activity_options(
        &self,
        p: Point<Pixels>,
        selected: usize,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let n = &self.prefs.notifications;
        let options = [
            ("Include idle processes", n.include_idle_processes),
            ("Show each process in tabs", n.show_processes_in_activity),
        ];
        let root = div()
            .absolute()
            .inset_0()
            .occlude()
            .on_any_mouse_down(cx.listener(|v, _, _, cx| {
                v.activity_panel.menu = None;
                cx.stop_propagation();
                cx.notify();
            }));
        root.child(
            div()
                .absolute()
                .left(p.x.min(w.viewport_size().width - px(246.)))
                .top(p.y.min(w.viewport_size().height - px(74.)))
                .w(px(236.))
                .p(px(5.))
                .flex()
                .flex_col()
                .rounded(px(12.))
                .shadow_lg()
                .bg(t.raised_surface)
                .border_1()
                .border_color(t.fg_alpha(0.12))
                .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
                .children(options.into_iter().enumerate().map(|(i, (name, flag))| {
                    div()
                        .id(("activity-option", i))
                        .px(px(6.))
                        .flex()
                        .items_center()
                        .h(px(26.))
                        .gap(px(5.))
                        .text_size(px(13.))
                        .rounded(px(6.))
                        .text_color(t.foreground)
                        .when(selected == i, |d| {
                            d.bg(t.accent_solid).text_color(t.accent_on_solid)
                        })
                        .child(div().w(px(14.)).child(if flag { "✓" } else { "" }))
                        .child(self.tr(name))
                        .on_hover(cx.listener(move |v, on: &bool, _, cx| {
                            if *on {
                                if let Some((_, sel)) = &mut v.activity_panel.menu {
                                    *sel = i;
                                    cx.notify();
                                }
                            }
                        }))
                        .primary_action(ChromeControl::ActivityOption(i), cx, move |v, _, cx| {
                            if v.activity_panel.menu.is_some() {
                                v.activity_option(i);
                                cx.notify();
                            }
                        })
                })),
        )
    }
}
impl FugueWorkspace {
    pub(super) fn render_activity(
        &mut self,
        anchor: Option<gpui::Bounds<Pixels>>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let live = self.panel_open();
        if !live && self.activity_panel.closing.is_none() {
            return None;
        }
        let animate = self.activity_motion();
        let alpha = if animate {
            self.activity_panel.opacity(Instant::now())
        } else if live {
            1.
        } else {
            0.
        };
        if !live
            && (alpha <= 0.
                || !self.window_active
                || self.prefs.tab_style.is_sidebar()
                || !matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
                || self.activity_panel.closing.as_ref()?.session != self.active_session)
        {
            self.activity_panel = State::default();
            return None;
        }
        if !live || alpha < 1. {
            window.request_animation_frame();
        }
        let t = self.theme();
        let list = if live {
            self.panel_list()
        } else {
            self.activity_panel.closing.as_ref()?.rows.clone()
        };
        let session = self
            .active_session()
            .map(|s| s.name.clone())
            .unwrap_or_default();
        let width = f32::from(window.viewport_size().width);
        let mid = anchor.map_or(width - 91., |r| f32::from(r.center().x));
        let left = (mid - WIDTH / 2.).clamp(10., (width - WIDTH - 10.).max(10.));
        // At the standard 32 pt eye, the AppKit surface starts at y=52.
        let top = anchor.map_or(52., |r| f32::from(r.bottom()) + 13.);
        let state = &mut self.activity_panel;
        let height = list
            .height()
            .min((f32::from(window.viewport_size().height) - top - 55.).max(ROW));
        if state.hover.is_some() && list.index(state.hover.as_ref()).is_none() {
            state.hover = None;
            self.tab_preview.clear();
        }
        let now = now_ms();
        state.next_age = list.rows.iter().map(|r| next_age(r.since, now)).min();
        state.sync_selection(&list, height);
        let mut lines = Vec::new();
        let mut last = None;
        if list.rows.is_empty() {
            let label = if list.any {
                "No matching processes"
            } else {
                "No processes are reporting activity"
            };
            lines.push(
                div()
                    .w_full()
                    .h(px(40.))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_color(t.secondary)
                    .text_size(px(12.))
                    .child(self.tr(label))
                    .into_any_element(),
            );
        }
        let mut anchors = std::mem::take(&mut self.activity_panel.anchors);
        for row in list.rows {
            if last != Some(row.group) {
                last = Some(row.group);
                lines.push(
                    div()
                        .w_full()
                        .h(px(HEADER))
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .px(px(12.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_size(px(11.))
                        .text_color(t.fg_alpha(0.5))
                        .child(self.tr(title(row.group)))
                        .into_any_element(),
                );
            }
            let key = anchors.remove(&row.id).unwrap_or_else(Uuid::new_v4);
            self.activity_panel.anchors.insert(row.id.clone(), key);
            lines.push(
                self.activity_row(row, key, session.clone(), cx)
                    .into_any_element(),
            );
        }
        let border = hsla(0., 0., 1., if t.dark { 0.14 } else { 0.54 });
        let editor = self.activity_panel.closing.as_ref()
            .map_or(&self.palette_query, |outgoing| &outgoing.filter);
        let filter = div()
            .mt(px(6.))
            .h(px(30.))
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .px(px(8.))
            .gap(px(6.))
            .rounded_full()
            .bg(t.fg_alpha(0.05))
            .child(filter_icon(t.secondary))
            .child(div().flex_1().min_w_0().h(px(20.)).overflow_hidden().child(
                editor.field(
                    &self.activity_panel.query,
                    self.tr("Filter"),
                    self.activity_filter_active(),
                    false,
                    false,
                    12.,
                    t,
                ),
            ))
            .when(live, |d| {
                d.cursor_text()
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, e: &MouseDownEvent, _, cx| {
                            v.activity_panel.filter_focused = true;
                            v.palette_query.commit_composition(&mut v.activity_panel.query);
                            v.palette_query.down(&v.activity_panel.query, e);
                            cx.stop_propagation();
                            cx.notify();
                        }),
                    )
                    .on_mouse_down(
                        MouseButton::Right,
                        cx.listener(|v, e: &MouseDownEvent, _, cx| {
                            v.tab_preview.clear();
                            v.activity_panel.menu = Some((e.position, 0));
                            cx.stop_propagation();
                            cx.notify();
                        }),
                    )
            });
        let rows = div()
            .w_full()
            .h(px(height))
            .flex_shrink_0()
            .flex()
            .flex_col();
        let viewport = if live {
            rows.id("activity-processes")
                .overflow_y_scroll()
                .track_scroll(&self.activity_panel.scroll)
                .children(lines)
                .into_any_element()
        } else {
            rows.overflow_hidden()
                .child(
                    div()
                        .relative()
                        .top(self.activity_panel.scroll.offset().y)
                        .flex()
                        .flex_col()
                        .flex_shrink_0()
                        .w_full()
                        .children(lines),
                )
                .into_any_element()
        };
        let panel = div()
            .id("activity-popover")
            .absolute()
            .top(px(top - 3. * (1. - alpha)))
            .left(px(left))
            .w(px(WIDTH))
            .pt(px(4.))
            .pb(px(5.))
            .px(px(5.))
            .rounded(px(20.))
            .flex()
            .flex_col()
            .shadow_lg()
            .bg(t.raised_surface)
            .opacity(alpha)
            .when(live, |d| {
                d.occlude()
                    .on_any_mouse_down(|_, _, cx| cx.stop_propagation())
            })
            .child(
                div()
                    .absolute()
                    .inset_0()
                    .rounded(px(20.))
                    .border_1()
                    .border_color(border),
            )
            .child(session_switcher::tip(
                t.raised_surface,
                border,
                mid - left - 14.,
            ))
            .child(viewport)
            .child(filter);
        if !live {
            return Some(panel.into_any_element());
        }
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .on_any_mouse_down(cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    // A second down may arrive before the backdrop has been removed.
                    // Never reopen Activity or dispatch a stale press into another tab.
                    if !v.panel_open() {
                        return;
                    }
                    let strip = v.in_top_strip(e.position);
                    let target = v.tab_at_pointer(e.position);
                    v.toggle_activity_panel(w);
                    match (e.button, target) {
                        (_, Some(id)) if header_context_click(e) => {
                            v.tab_context_down(v.active_session, id, e, w, cx);
                        }
                        (_, None) if strip && header_context_click(e) => v.sidebar_menu(e, w, cx),
                        (MouseButton::Left, Some(id)) => {
                            // The dismissing press can select but cannot lift the tab.
                            let session = v.active_session;
                            if v.press_tab(session, id, e, true) {
                                v.select_pressed_tab(session, id, w);
                            }
                        }
                        // Finish through the usual mouse-up path, which checks the
                        // original tab and the current viewport before closing.
                        (MouseButton::Middle, Some(_)) => v.tab_middle_down(e, w, cx),
                        _ => {}
                    }
                    cx.notify();
                }))
                .child(panel)
                .when_some(self.activity_panel.menu, |d, (p, i)| {
                    d.child(self.activity_options(p, i, window, cx))
                })
                .into_any_element(),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn closing_and_reopening_use_the_current_opacity() {
        let partial = transition(0., 1., 0.025);
        assert!((partial - 0.4213).abs() < 0.001);
        assert_eq!(transition(partial, 0., 0.), partial);
        let remaining = transition(partial, 0., 0.075);
        assert!((remaining - partial / 8.).abs() < 0.001);
        assert!((transition(remaining, 1., 0.) - remaining).abs() < 0.001);
        assert_eq!(transition(partial, 0., 0.15), 0.);
        assert_eq!(transition(remaining, 1., 0.16), 1.);
    }

    fn record(id: &str, state: i32, title: &str) -> ProgramStatusRecord {
        ProgramStatusRecord {
            id: id.into(),
            state,
            kind: 0,
            app: "agent".into(),
            progress: -1,
            message: String::new(),
            title: title.into(),
            updated_at_ms: 321,
            seen: true,
        }
    }
    #[test]
    fn process_records_keep_children_and_replace_only_the_root() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Fugue".into(), pane.clone()).unwrap();
        s.tabs[0].muted = true;
        *pane.cwd.lock().unwrap() = "C:/Projects/Workbench".into();
        *pane.reports.lock().unwrap() = Some(
            [
                record("", 1, "Build"),
                record("check", 3, "Review"),
                record("idle", 0, "Paused"),
                record("tests", 4, "Tests"),
            ]
            .into_iter()
            .map(|r| (r.id.clone(), r))
            .collect(),
        );
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Working;
        a.since_ms = 721;
        *pane.activity.lock().unwrap() = Some(a);
        let mut prefs = Notifications::default();
        let l = entries(&s, &prefs, "");
        assert_eq!(
            l.rows.iter().map(|r| r.label.as_str()).collect::<Vec<_>>(),
            ["Review", "Tests", "Build", "Paused"]
        );
        assert_eq!(l.rows[2].since, 721);
        assert!(!l.rows[2].can_close);
        assert_eq!(l.height(), 280.);
        assert_eq!(entries(&s, &prefs, "  wOrKbeNch ").rows.len(), 4);
        assert_eq!(entries(&s, &prefs, "FUGUE").rows.len(), 4);
        assert_eq!(entries(&s, &prefs, "VieW").rows.len(), 1);
        assert!(entries(&s, &prefs, "absent").any);
        prefs.include_idle_processes = false;
        assert_eq!(entries(&s, &prefs, "").rows.len(), 3);
        prefs.toggle(Some(crate::notifications::Status::Blocked), None);
        assert_eq!(entries(&s, &prefs, "").rows.len(), 2);
        *pane.reports.lock().unwrap() = Some(Default::default());
        *pane.activity.lock().unwrap() = Some(BlockActivity::idle(0));
        assert!(!entries(&s, &Notifications::default(), "").any);
    }
    #[test]
    fn submit_uses_the_new_filter_but_never_follows_a_process_to_another_tab() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Fugue".into(), pane.clone()).unwrap();
        *pane.reports.lock().unwrap() = Some([
            record("build", 1, "Build"), record("check", 3, "Review")
        ].into_iter().map(|r| (r.id.clone(), r)).collect());
        let prefs = Notifications::default();
        let list = entries(&s, &prefs, "");
        let mut state = State::default();
        assert_eq!(state.submitted(&list).unwrap().label, "Review");
        state.sync_selection(&list, list.height());
        state.query = "build".into();
        let filtered = entries(&s, &prefs, &state.query);
        assert_eq!(state.submitted(&filtered).unwrap().label, "Build");
        assert!(state.submitted(&entries(&s, &prefs, "missing")).is_none());
        state.sync_selection(&filtered, filtered.height());
        let original = state.selected.clone().unwrap();
        let owner = (s.tabs[0].id, pane.id);
        s.tabs[0].id = Uuid::new_v4();
        let moved = entries(&s, &prefs, &state.query);
        assert!(state.submitted(&moved).is_none());
        assert!(moved.target(&original, Some(owner)).is_none());
        state.sync_selection(&moved, moved.height());
        assert_ne!(state.selected.as_ref(), Some(&original));
        assert_eq!(state.submitted(&moved).unwrap().tab, s.tabs[0].id);
    }

    #[test]
    fn filter_accepts_displayed_home_and_absolute_paths() {
        let Some(home) = dirs::home_dir() else { return };
        let (pane, _wire) = TerminalPane::fixture_focus();
        let session = SessionModel::local_with_pane("Fugue".into(), pane.clone()).unwrap();
        let cwd = home.join("Workspace").to_string_lossy().into_owned();
        *pane.cwd.lock().unwrap() = cwd.clone();
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Working;
        *pane.activity.lock().unwrap() = Some(a);
        let prefs = Notifications::default();
        assert_eq!(entries(&session, &prefs, &pane.short_cwd()).rows.len(), 1);
        assert_eq!(entries(&session, &prefs, &cwd).rows.len(), 1);
    }
    #[test]
    fn local_group_keeps_focus_and_combines_priority_and_age() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Work".into(), a.clone()).unwrap();
        s.tabs[0].layout =
            s.tabs[0]
                .layout
                .split_leaf(a.id, crate::model::SplitAxis::Columns, b.id);
        s.panes.insert(b.id, b.clone());
        let mut recent = record("build", 1, "Build");
        recent.updated_at_ms = 765;
        *a.reports.lock().unwrap() = Some([("build".into(), recent)].into());
        *b.reports.lock().unwrap() = Some([("done".into(), record("done", 2, "Done"))].into());
        let mut prefs = Notifications::default();
        prefs.show_processes_in_activity = false;
        let list = entries(&s, &prefs, "");
        assert_eq!(list.rows.len(), 1);
        assert_eq!(list.rows[0].pane, a.id);
        assert_eq!(list.rows[0].group, Group::Done);
        assert_eq!(list.rows[0].since, 765);
        s.tabs[0].focused_pane = b.id;
        *a.reports.lock().unwrap() = Some([("q".into(), record("q", 3, "Question"))].into());
        let list = entries(&s, &prefs, "");
        assert_eq!(list.rows[0].pane, b.id);
        assert_eq!(list.rows[0].group, Group::Blocked);
    }

    #[test]
    fn grouped_local_activity_only_targets_a_pane_visible_under_the_current_policy() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Work".into(), a.clone()).unwrap();
        s.tabs[0].layout = s.tabs[0].layout.split_leaf(a.id, SplitAxis::Columns, b.id);
        s.panes.insert(b.id, b.clone());
        *a.reports.lock().unwrap() = Some([("idle".into(), record("idle", 0, "Quiet"))].into());
        *b.reports.lock().unwrap() = Some([("task".into(), record("task", 3, "Review"))].into());
        *b.program_name.lock().unwrap() = "buildtool.exe".into();
        *b.label.lock().unwrap() = Some("Name for pane header only".into());
        let mut prefs = Notifications::default();
        prefs.show_processes_in_activity = false;
        let both = entries(&s, &prefs, "");
        let tab = s.tabs[0].id;
        assert_eq!(both.rows[0].pane, a.id);
        prefs.include_idle_processes = false;
        let visible = entries(&s, &prefs, "");
        assert_eq!(visible.rows.len(), 1);
        assert!(visible.target(&Id::Tab(tab), Some((tab, a.id))).is_none());
        let row = visible.target(&Id::Tab(tab), Some((tab, b.id))).unwrap();
        assert_eq!(row.label, b.program_title());
        assert_eq!(row.program, crate::program::for_pane(&b));
        assert!(row.mark.is_none());
        b.sample_run(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_studio".into(),
            name: " studio".into(),
            agent: Some("codex".into()),
            state: "running".into(),
            ..Default::default()
        }));
        let commands = entries(&s, &prefs, "");
        let marked = &commands.rows[0];
        assert_eq!((marked.tab, marked.pane), (tab, b.id));
        assert_eq!(marked.mark, Some("S".into()));
        assert_eq!(marked.program, crate::program::program("codex"));
        assert_eq!(marked.label, row.label);
        b.sample_run(None);
        assert!(entries(&s, &prefs, "").rows[0].mark.is_none());
        assert!(entries(&s, &prefs, "pane header").rows.is_empty());
        assert_eq!(entries(&s, &prefs, "buildtool").rows.len(), 1);
        *a.reports.lock().unwrap() = None;
        prefs.include_idle_processes = true;
        assert_eq!(entries(&s, &prefs, "").rows[0].pane, b.id);
        s.tabs[0].label = Some("Tab name".into());
        assert_eq!(entries(&s, &prefs, "").rows[0].label, "Tab name");
        prefs.show_processes_in_activity = true;
        assert_eq!(entries(&s, &prefs, "").rows[0].label, "Review");
    }

    #[test]
    fn grouped_server_activity_excludes_legacy_peers_until_server_reports_disappear() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Work".into(), a.clone()).unwrap();
        s.tabs[0].layout = s.tabs[0].layout.split_leaf(a.id, SplitAxis::Columns, b.id);
        s.panes.insert(b.id, b.clone());
        *a.reports.lock().unwrap() = Some([("q".into(), record("q", 3, "Question"))].into());
        let mut act = BlockActivity::idle(123);
        act.phase = Phase::Working;
        *b.activity.lock().unwrap() = Some(act);
        let mut prefs = Notifications::default();
        prefs.show_processes_in_activity = false;
        let list = entries(&s, &prefs, "");
        assert_eq!(list.rows.len(), 1);
        assert_eq!(list.rows[0].pane, b.id);
        assert_eq!(list.rows[0].group, Group::Working);
        *b.activity.lock().unwrap() = Some(BlockActivity::idle(0));
        assert_eq!(entries(&s, &prefs, "").rows[0].pane, a.id);
        *b.reports.lock().unwrap() = Some([("child".into(), record("child", 1, "Build"))].into());
        assert!(entries(&s, &prefs, "").rows.is_empty());
        prefs.show_processes_in_activity = true;
        assert_eq!(entries(&s, &prefs, "").rows.len(), 2);
    }

    #[test]
    fn collapsed_tab_chooses_live_best_pane_and_respects_notification_policy() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Fugue".into(), a.clone()).unwrap();
        s.tabs[0].layout =
            s.tabs[0]
                .layout
                .split_leaf(a.id, crate::model::SplitAxis::Columns, b.id);
        s.panes.insert(b.id, b.clone());
        let mut prefs = Notifications::default();
        for (p, phase) in [(&a, Phase::Working), (&b, Phase::Blocked)] {
            let mut act = BlockActivity::idle(0);
            act.phase = phase;
            *p.activity.lock().unwrap() = Some(act);
        }
        let multi = entries(&s, &prefs, "");
        assert_eq!(multi.rows.len(), 2);
        let mut state = State::default();
        state.select(&multi, -1);
        assert_eq!(state.selected.as_ref(), Some(&multi.rows[0].id));
        state.select(&multi, 99);
        assert_eq!(state.selected.as_ref(), Some(&multi.rows[1].id));
        prefs.show_processes_in_activity = false;
        let single = entries(&s, &prefs, "");
        assert_eq!(single.rows.len(), 1);
        assert_eq!(single.rows[0].id, Id::Tab(s.tabs[0].id));
        assert_eq!(single.rows[0].pane, b.id);
        assert!(single.rows[0].can_close);
        prefs.toggle(Some(crate::notifications::Status::Blocked), None);
        let changed = entries(&s, &prefs, "");
        let id = &single.rows[0].id;
        assert_eq!(changed.target(id, None).unwrap().pane, a.id);
        assert!(changed.target(id, Some((s.tabs[0].id, b.id))).is_none());
        assert!(changed.target(id, Some((Uuid::new_v4(), a.id))).is_none());
        assert!(changed.target(id, Some((s.tabs[0].id, a.id))).is_some());
        a.exit.record(0);
        assert!(!entries(&s, &prefs, "").any);
    }
}
