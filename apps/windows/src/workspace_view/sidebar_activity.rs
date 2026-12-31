//! Sidebar activity, following WorkspaceView.sidebar and TabActivityDetail.
use super::*;
use crate::model::TabModel;
use fugue_protocol::Group;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub(super) const ORDER: [Group; 4] = [Group::Blocked, Group::Failed, Group::Working, Group::Done];
pub(super) fn id(group: Group) -> Uuid {
    let n = group as u128 + 1;
    Uuid::from_u128(0x8b1b0b5e_0000_4000_8000_000000000000 | (n << 80) | n)
}
pub(super) fn title(g: Group) -> &'static str {
    match g {
        Group::Blocked => "Blocked",
        Group::Failed => "Failed",
        Group::Working => "Working",
        Group::Done => "Done",
    }
}
pub(super) fn age(since: i64, now: i64) -> String {
    let seconds = now.saturating_sub(since) / 1000;
    if seconds < 60 {
        "now".into()
    } else if seconds < 3600 {
        format!("{}m", seconds / 60)
    } else if seconds < 86400 {
        format!("{}h", seconds / 3600)
    } else {
        format!("{}d", seconds / 86400)
    }
}
// Schedule the next label change relative to the report, not the wall clock.
pub(super) fn next_age(since: i64, now: i64) -> i64 {
    let elapsed = now.saturating_sub(since).max(0);
    let unit = match elapsed {
        0..3_600_000 => 60_000,
        3_600_000..86_400_000 => 3_600_000,
        _ => 86_400_000,
    };
    now.max(since).saturating_add(unit - elapsed % unit)
}
pub(super) fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

#[derive(Default, Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Mode {
    All,
    Session,
    #[default]
    Priority,
}
impl Mode {
    pub fn active(self) -> bool {
        self != Self::All
    }
}

#[derive(Clone, Copy)]
struct Swap {
    from: Mode,
    start: Instant,
    origin: Option<Glide>,
}
#[derive(Default)]
pub(super) struct State {
    pub shown: bool,
    pub hot: Option<Uuid>,
    grouping: Mode,
    pub collapsed: [bool; 4],
    swap: Option<Swap>,
    presented: Option<Glide>,
    next_age: Option<i64>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub elapsed: Option<f32>,
}
impl State {
    pub fn cancel_transition(&mut self) {
        self.swap = None;
        self.presented = None;
    }
    pub fn mode(&self) -> Mode {
        if self.shown {
            self.grouping
        } else {
            Mode::All
        }
    }
    pub fn age_due(&self) -> bool {
        self.next_age.is_some_and(|due| now_ms() >= due)
    }
    pub fn fold_states(&self) -> [(Uuid, bool); 4] {
        ORDER.map(|group| (id(group), self.collapsed[group as usize]))
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Detail {
    pub group: Group,
    since: i64,
    counts: Option<(u32, u32)>,
}
// WorkspaceSessionDomain separates admission, the visible priority group
// and the order of matches for keyboard navigation. An explicit idle
// report is eligible by session but has no priority section.
struct Rollup {
    detail: Option<Detail>,
    filter_rank: u8,
}

fn rollup(
    s: &SessionModel,
    t: &TabModel,
    prefs: &crate::notifications::Notifications,
) -> Option<Rollup> {
    use crate::terminal::status::{phase, priority};
    use std::cmp::Reverse;

    if t.muted {
        return None;
    }
    let mut admitted = false;
    let mut server_rank = None;
    let mut server_best = None;
    let mut local_rank = 4;
    let mut local_best = None;
    for pid in t.pane_ids() {
        let Some(pane) = s.panes.get(&pid).filter(|p| !p.exit.finished()) else {
            continue;
        };
        let reports = pane.reports.lock().unwrap();
        let activity = pane.activity.lock().unwrap();
        // Local PTYs synthesize one activity summary from all reports.
        // That summary can hide another process whose state is enabled.
        if let Some(a) = activity.as_ref().filter(|_| pane.local_status.is_none() || reports.is_none()) {
            let rank = a.phase.group().map_or(4, |g| g as u8);
            server_rank = Some(server_rank.unwrap_or(rank).min(rank));
            let Some(group) = a.phase.group() else {
                admitted |= prefs.include_idle_processes
                    && reports.as_ref().is_some_and(|rows| rows.values().any(|r| r.state == 0));
                continue;
            };
            if !prefs.enabled(a.phase) {
                continue;
            }
            admitted = true;
            let key = (group, a.agent.is_none(), Reverse(a.since_ms));
            if server_best.as_ref().is_none_or(|(best, _)| key < *best) {
                let counts = a.todos.as_ref().filter(|l| l.done < l.total).map(|l| (l.done, l.total));
                server_best = Some((key, Detail { group, since: a.since_ms, counts }));
            }
        } else if let Some(rows) = reports.as_ref() {
            for record in rows.values() {
                let Some(state) = phase(record.state) else { continue };
                local_rank = local_rank.min(priority(record) as u8);
                let Some(group) = state.group() else {
                    admitted |= prefs.include_idle_processes;
                    continue;
                };
                if prefs.enabled(state) {
                    admitted = true;
                    let key = (group, Reverse(record.updated_at_ms));
                    local_best = Some(local_best.unwrap_or(key).min(key));
                }
            }
        }
    }
    if !admitted {
        return None;
    }
    let detail = if server_rank.is_some() {
        server_best.map(|(_, detail)| detail)
    } else {
        local_best.map(|(group, Reverse(since))| Detail { group, since, counts: None })
    };
    Some(Rollup { detail, filter_rank: server_rank.unwrap_or(local_rank) })
}
pub(super) struct Row {
    pub owner: usize,
    pub tab: usize,
    pub detail: Option<Detail>,
    filter_rank: u8,
}
pub(super) struct Section {
    pub session: usize,
    pub kind: Option<Group>,
    pub rows: Vec<Row>,
}
impl Section {
    pub fn step(&self) -> f32 {
        if self.kind.is_some() {
            46.
        } else {
            32.
        }
    }
    fn folded(&self, v: &FugueWorkspace, mode: Mode) -> bool {
        match self.kind {
            Some(group) => v.activity_sidebar.collapsed[group as usize],
            None => {
                !mode.active()
                    && v.filter_query.trim().is_empty()
                    && v.sessions[self.session].collapsed
            }
        }
    }
}
fn matching_rows<'a>(
    owner: usize,
    session: &'a SessionModel,
    query: &'a str,
    mode: Mode,
    prefs: &'a crate::notifications::Notifications,
) -> impl Iterator<Item = Row> + 'a {
    session.tabs.iter().enumerate().filter_map(move |(tab, t)| {
        if !session.matches_filter(t, query) {
            return None;
        }
        let (detail, filter_rank) = if mode.active() {
            let activity = rollup(session, t, prefs)?;
            (if mode == Mode::Priority { activity.detail } else { None }, activity.filter_rank)
        } else {
            (None, 4)
        };
        Some(Row { owner, tab, detail, filter_rank })
    })
}

// WorkspaceModel.sidebarMatchingSessionTabs uses the session store, even
// when a host is hidden or a group is collapsed. Keep the store order
// within a priority and leave the user's presentation choices untouched.
fn filter_targets(
    sessions: &[SessionModel],
    query: &str,
    mode: Mode,
    prefs: &crate::notifications::Notifications,
) -> Vec<(Uuid, Uuid)> {
    let mut rows: Vec<_> = sessions.iter().enumerate()
        .flat_map(|(owner, session)| matching_rows(owner, session, query, mode, prefs))
        .collect();
    if mode == Mode::Priority {
        rows.sort_by_key(|row| row.filter_rank);
    }
    rows.into_iter().map(|row| {
        let session = &sessions[row.owner];
        (session.id, session.tabs[row.tab].id)
    }).collect()
}

fn sections(v: &FugueWorkspace, mode: Mode) -> Vec<sidebar_hosts::Block> {
    let filtering = mode.active() || !v.filter_query.trim().is_empty();
    let mut output = Vec::new();
    let mut buckets: [Vec<Row>; 4] = Default::default();
    for owner in v.session_headers.order(&v.sessions) {
        let sess = &v.sessions[owner];
        if !v.footer.hosts.includes(sess.remote_host_id, true) {
            continue;
        }
        let mut rows = Vec::new();
        for row in matching_rows(owner, sess, &v.filter_query, mode, &v.prefs.notifications) {
            if let Some(detail) = row.detail {
                buckets[detail.group as usize].push(row);
            } else if mode != Mode::Priority {
                rows.push(row);
            }
        }
        if !filtering || !rows.is_empty() {
            output.push(Section {
                session: owner,
                kind: None,
                rows,
            });
        }
    }
    for (group, rows) in ORDER.into_iter().zip(buckets) {
        if !rows.is_empty() {
            output.push(Section {
                session: rows[0].owner,
                kind: Some(group),
                rows,
            });
        }
    }
    sidebar_hosts::blocks(v, mode, output)
}

// WorkspaceModel.submitSidebarFilter keeps a matching tab selected.
// The arrow keys wrap, starting at the relevant end if the current tab
// no longer matches the text.
fn filter_choice<T: Copy + Eq>(rows: &[T], selected: Option<T>, direction: i32) -> Option<T> {
    let current = rows.iter().position(|row| Some(*row) == selected);
    match (direction, current) {
        (_, _) if rows.is_empty() => None,
        (0, Some(_)) => None,
        (-1, None | Some(0)) => rows.last().copied(),
        (-1, Some(i)) => Some(rows[i - 1]),
        (1, Some(i)) => Some(rows[(i + 1) % rows.len()]),
        (0 | 1, None) => rows.first().copied(),
        _ => None,
    }
}

// SwiftUI timing curves use x as time. Invert x before evaluating y.
pub(super) fn curve(t: f32, x1: f32, y1: f32, x2: f32, y2: f32) -> f32 {
    if t <= 0. || t >= 1. {
        return t.clamp(0., 1.);
    }
    let sample = |x: f32, a: f32, b: f32| {
        3. * (1. - x).powi(2) * x * a + 3. * (1. - x) * x * x * b + x * x * x
    };
    let (mut lo, mut hi) = (0., 1.);
    for _ in 0..14 {
        let x = (lo + hi) * 0.5;
        if sample(x, x1, x2) < t {
            lo = x
        } else {
            hi = x
        }
    }
    sample((lo + hi) * 0.5, y1, y2)
}
fn transition(t: f32) -> (bool, f32, f32) {
    let outgoing = t < 0.10;
    let ease = |x| curve(x, 0., 0., 0.58, 1.);
    let alpha = if outgoing {
        1. - ease(t / 0.10)
    } else {
        ease((t - 0.13) / 0.14)
    };
    (outgoing, alpha, curve(t / 0.25, 0.25, 0.46, 0.45, 0.94))
}
// Like TabStripContentGeometry, measure the destination list. The
// selected row glides over these slots without changing the hit map.
fn target_rows(
    v: &FugueWorkspace,
    groups: &[sidebar_hosts::Block],
    mode: Mode,
) -> Vec<Glide> {
    let mut targets = Vec::new();
    let mut y = 0.;
    for (index, block) in groups.iter().enumerate() {
        if block.host.is_some() {
            y += if index == 0 { 24. } else { 34. };
            if block.closed(v) {
                continue;
            }
        }
        for (i, section) in block.groups.iter().enumerate() {
            if i != 0 {
                y += 6.;
            }
            y += 26.;
            if !section.folded(v, mode) {
                for row in &section.rows {
                    let session = &v.sessions[row.owner];
                    targets.push(Glide {
                        owner: session.id,
                        id: session.tabs[row.tab].id,
                        y: y + 1.,
                        height: section.step() - 2.,
                        detail: row.detail,
                    });
                    y += section.step();
                }
            }
        }
    }
    targets
}
#[derive(Clone, Copy)]
pub(super) struct Glide {
    pub owner: Uuid,
    pub id: Uuid,
    pub y: f32,
    pub height: f32,
    pub detail: Option<Detail>,
}
impl Glide {
    fn towards(self, target: Self, progress: f32) -> Option<Self> {
        if self.id != target.id || self.owner != target.owner {
            return None;
        }
        Some(Self {
            y: self.y + (target.y - self.y) * progress,
            height: self.height + (target.height - self.height) * progress,
            ..target
        })
    }
}

pub(super) struct Layout {
    pub mode: Mode,
    pub sections: Vec<sidebar_hosts::Block>,
    pub alpha: f32,
    pub glide: Option<Glide>,
    pub targets: Vec<Glide>,
    pub swapping: bool,
}
impl Layout {
    // NativeTabStrip indexes the visible document across all sessions.
    // Hidden hosts and folded groups must not shift the selected row.
    pub(super) fn tab_order(&self, v: &FugueWorkspace) -> Vec<Uuid> {
        if self.swapping {
            return self.targets.iter().map(|target| target.id).collect();
        }
        self.sections.iter()
            .filter(|block| !block.closed(v))
            .flat_map(|block| &block.groups)
            .filter(|group| !group.folded(v, self.mode))
            .flat_map(|group| &group.rows)
            .map(|row| v.sessions[row.owner].tabs[row.tab].id)
            .collect()
    }
}

impl FugueWorkspace {
    // NativeTabStrip selects on mouse-down during a list swap. A press
    // made here stays selection-only even after the last animated frame.
    pub(super) fn activity_target(&self, row: Glide, cx: &Context<Self>) -> gpui::Div {
        div()
            .absolute()
            .left(px(10.))
            .right(px(10.))
            .top(px(row.y))
            .h(px(row.height))
            .block_mouse_except_scroll()
            .child(self.close_anchors.measure(row.id))
            .on_mouse_down(MouseButton::Left, cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                cx.stop_propagation();
                if v.press_tab(row.owner, row.id, e, true) {
                    v.tab_preview.clear();
                    v.select_pressed_tab(row.owner, row.id, w);
                    cx.notify();
                }
            }))
            .on_mouse_down(MouseButton::Middle, cx.listener(Self::tab_middle_down))
            .capture_any_mouse_down(cx.listener(move |v, e, w, cx| {
                v.tab_context_down(row.owner, row.id, e, w, cx);
            }))
    }

    pub(super) fn activity_layout(&mut self, w: &Window) -> Layout {
        let target = self.activity_sidebar.mode();
        let incoming = sections(self, target);
        let now = now_ms();
        self.activity_sidebar.next_age = incoming
            .iter()
            .flat_map(|block| &block.groups)
            .filter(|section| section.kind.is_some() && !section.folded(self, target))
            .flat_map(|section| section.rows.iter())
            .filter_map(|row| row.detail.map(|d| next_age(d.since, now)))
            .min();
        if let Some(swap) = self.activity_sidebar.swap {
            let elapsed = swap.start.elapsed().as_secs_f32();
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            let elapsed = self.activity_sidebar.elapsed.unwrap_or(elapsed);
            if elapsed < 0.32 && self.prefs.motion != Motion::Off && !crate::config::reduce_motion()
            {
                w.request_animation_frame();
                let (outgoing, alpha, t) = transition(elapsed);
                let targets = target_rows(self, &incoming, target);
                let glide = swap.origin.and_then(|from| {
                    let session = self.active_session()?;
                    if session.id != from.owner || session.selected_tab != from.id {
                        return None;
                    }
                    from.towards(*targets.iter().find(|r| r.id == from.id)?, t)
                });
                self.activity_sidebar.presented = glide;
                return Layout {
                    mode: if outgoing { swap.from } else { target },
                    sections: if outgoing { sections(self, swap.from) } else { incoming },
                    alpha,
                    glide,
                    targets,
                    swapping: true,
                };
            }
            self.activity_sidebar.cancel_transition();
        }
        Layout {
            mode: target,
            sections: incoming,
            alpha: 1.,
            glide: None,
            targets: Vec::new(),
            swapping: false,
        }
    }
    pub(super) fn show_activity(
        &mut self,
        kind: Option<Mode>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.prefs.tab_style.is_sidebar() {
            if kind.is_none() {
                self.toggle_activity_panel(window);
            }
            return;
        }
        if matches!(self.overlay, ActiveOverlay::InlineSession { .. }) {
            self.complete_session_name(true);
        }
        let visible = self.prefs.sidebar_visible;
        if !visible {
            self.execute_command(AppCommand::ToggleSidebar, window, cx);
        }
        let from = self.activity_sidebar.mode();
        if let Some(grouping) = kind {
            self.activity_sidebar.grouping = grouping;
            self.activity_sidebar.shown = true;
        } else {
            self.activity_sidebar.shown = !self.activity_sidebar.shown;
        }
        if self.activity_sidebar.mode() == from {
            return;
        }
        // Release GPUI capture too, including a press still below the lift threshold.
        self.abort_tab_gesture(window, cx);
        let previous = self.activity_sidebar.presented;
        self.activity_sidebar.cancel_transition();
        if visible && self.prefs.motion != Motion::Off && !crate::config::reduce_motion() {
            // Freeze the source at the last painted frame. Reversing a
            // toggle mid-glide must not jump to the old destination.
            let origin = self.active_session().and_then(|s| {
                if from.active() == self.activity_sidebar.mode().active() {
                    return None;
                }
                if let Some(row) = previous.filter(|r| r.id == s.selected_tab && r.owner == s.id) {
                    return Some(row);
                }
                let bounds = self.close_anchors.frame(s.selected_tab)?;
                let scroll = &self.session_headers.scroll;
                Some(Glide {
                    owner: s.id,
                    id: s.selected_tab,
                    y: (bounds.origin.y - scroll.bounds().origin.y - scroll.offset().y).into(),
                    height: bounds.size.height.into(),
                    detail: None,
                })
            });
            self.activity_sidebar.swap = Some(Swap { from, start: Instant::now(), origin });
        }
    }
    pub(super) fn move_filter_selection(&mut self, direction: i32) {
        let mode = self.activity_sidebar.mode();
        let ids = filter_targets(&self.sessions, &self.filter_query, mode, &self.prefs.notifications);
        let selected = self.active_session().map(|s| (s.id, s.selected_tab));
        if let Some((owner, tab)) = filter_choice(&ids, selected, direction) {
            // Even a one-result arrow move restores the full split layout.
            // Return on the current result leaves its zoom untouched.
            if selected == Some((owner, tab)) {
                if let Some(session) = self.active_session_mut() {
                    session.select_tab_unzoomed(tab);
                }
            }
            self.activate_sidebar_tab(owner, tab);
        }
    }
    pub(super) fn activate_sidebar_tab(&mut self, owner: Uuid, id: Uuid) {
        if let Some(s) = self.sessions.iter_mut().find(|s| s.id == owner) {
            if !session_directory::select_row(s, self.active_session, id) {
                return;
            }
            self.active_session = owner;
            self.tab_preview.clear();
        }
    }
}
impl FugueWorkspace {
    pub(super) fn activity_header(
        &self,
        group: Group,
        progress: f32,
        cx: &Context<Self>,
    ) -> gpui::AnyElement {
        let t = self.theme();
        let ink = t.fg_alpha(0.5);
        let id = id(group);
        let available = self.window_active && self.accepts_session_header();
        let show = self.session_headers.hover == Some(id) && available;
        let control = ChromeControl::ActivityFold(id);
        let color = if self.activity_sidebar.hot == Some(id) && self.chrome_press != Some(control) {
            t.foreground
        } else {
            ink
        };
        let label = self.tr(title(group));
        let tip = self.tr(if self.activity_sidebar.collapsed[group as usize] {
            "Expand Session"
        } else {
            "Collapse Session"
        });
        div()
            .id(SharedString::from(format!("activity-group-{group:?}")))
            .relative()
            .w(px(self.prefs.sidebar_width))
            .h(px(26.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap(px(4.))
            .pl(px(if self.prefs.pane_style == PaneStyle::Compact {
                20.
            } else {
                22.
            }))
            .pr(px(14.))
            .text_color(ink)
            .font_weight(FontWeight::MEDIUM)
            .when(caption::latin(label), |d| {
                d.font_family(caption::LATIN_FACE)
            })
            .text_size(px(caption::label_size(label, 11.)))
            .child(div().relative().bottom(px(2.5)).child(label))
            .when(group == Group::Blocked, |d| {
                d.child(
                    div()
                        .relative()
                        .bottom(px(2.5))
                        .size(px(4.))
                        .rounded_full()
                        .bg(rgb(0xb75056)),
                )
            })
            .child(div().flex_1())
            .when(show, |d| {
                d.child(
                    div()
                        .relative()
                        .bottom(px(2.5))
                        .size(px(22.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .child(pane_header::hover_region(
                            self.activity_sidebar.hot == Some(id),
                            cx.listener(move |v, over: &bool, _, cx| {
                                if *over {
                                    v.activity_sidebar.hot = Some(id);
                                } else if v.activity_sidebar.hot == Some(id) {
                                    v.activity_sidebar.hot = None;
                                }
                                cx.notify();
                            }),
                        ))
                        .child(self.tips.anchor(control, tip, String::new()))
                        .child(session_header::glyph(false, progress, color)),
                )
            })
            .when(available, |d| {
                d.child(pane_header::hover_region(
                    show,
                    cx.listener(move |v, over: &bool, _, cx| {
                        if *over {
                            v.session_headers.hover = Some(id);
                        } else if v.session_headers.hover == Some(id) {
                            v.session_headers.hover = None;
                            v.activity_sidebar.hot = None;
                        }
                        cx.notify();
                    }),
                ))
            })
            .primary_action(control, cx, move |v, w, cx| {
                if v.activity_sidebar.mode() != Mode::Priority || !v.accepts_session_header() {
                    return;
                }
                let value = &mut v.activity_sidebar.collapsed[group as usize];
                *value = !*value;
                v.filter_focused = false;
                v.focus_handle.focus(w);
                cx.notify();
            })
            .into_any_element()
    }
    pub(super) fn activity_caption(
        &self,
        detail: Detail,
        session: &SessionModel,
        title: String,
        subtitle: String,
        selected: bool,
        working: bool,
    ) -> gpui::Div {
        let t = self.theme();
        let line = if detail.group == Group::Blocked {
            self.tr("Waiting for you").to_owned()
        } else {
            session.name.clone()
        };
        div()
            .flex_1()
            .min_w_0()
            .overflow_hidden()
            .flex()
            .flex_col()
            .gap(px(2.))
            .pr(px(2.5))
            .child(
                div()
                    .w_full()
                    .h(px(15.))
                    .flex()
                    .items_center()
                    .pr(px(if working { 20. } else { 0. }))
                    .child(tab_attention::activity_title(title, subtitle, 12., selected, t.foreground)),
            )
            .child(
                div()
                    .w_full()
                    .h(px(13.))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::MEDIUM)
                    .line_height(px(13.))
                    .text_color(t.fg_alpha(0.5))
                    .child(tab_attention::activity_label(line, 11., true, t.fg_alpha(0.5)))
                    .when_some(detail.counts, |d, (done, total)| {
                        d.child(activity_panel::todo_progress(done, total, t.foreground))
                    })
                    .child(
                        div()
                            .flex_shrink_0()
                            .text_color(t.fg_alpha(0.42))
                            .child(age(detail.since, now_ms())),
                    ),
            )
    }
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filter_arrows_wrap_across_sessions_and_return_keeps_a_matching_selection() {
        let a = (1, 2);
        let b = (2, 1);
        let hidden = (1, 1);
        let rows = [a, b];
        assert_eq!(filter_choice(&rows, Some(hidden), 1), Some(a));
        assert_eq!(filter_choice(&rows, Some(hidden), -1), Some(b));
        assert_eq!(filter_choice(&rows, Some(hidden), 0), Some(a));
        assert_eq!(filter_choice(&rows, Some(a), -1), Some(b));
        assert_eq!(filter_choice(&rows, Some(b), 1), Some(a));
        assert_eq!(filter_choice(&rows, Some(b), 0), None);
        assert_eq!(filter_choice(&[a], Some(a), 1), Some(a));
        for direction in [-1, 0, 1] {
            assert_eq!(filter_choice(&[], Some(a), direction), None);
        }
    }

    #[test]
    fn filter_targets_keep_folded_sessions_and_stable_priority_order() {
        let prefs = crate::notifications::Notifications::default();
        let mut sessions = vec![];
        let mut expected = vec![];
        for (i, phase) in [Phase::Working, Phase::Blocked, Phase::Working, Phase::Idle]
            .into_iter().enumerate()
        {
            let (pane, _wire) = crate::terminal::TerminalPane::fixture_focus();
            let mut activity = BlockActivity::idle(0);
            activity.phase = phase;
            *pane.activity.lock().unwrap() = Some(activity);
            let mut s = SessionModel::local_with_pane(format!("Build {i}"), pane).unwrap();
            s.collapsed = true;
            s.tabs[0].label = Some("终端".into());
            if i % 2 == 0 {
                s.remote_host_id = Some(Uuid::new_v4());
                s.remote_host_name = Some("Orchard".into());
            }
            expected.push((s.id, s.selected_tab));
            sessions.push(s);
        }
        let targets = |query, mode| filter_targets(&sessions, query, mode, &prefs);
        assert_eq!(targets("", Mode::All), expected);
        assert_eq!(targets("OrCHard 终端", Mode::All), [expected[0], expected[2]]);
        assert_eq!(targets("build", Mode::Session), expected[..3]);
        assert_eq!(targets("build", Mode::Priority), [expected[1], expected[0], expected[2]]);
        assert!(targets("Orchard unknown", Mode::Priority).is_empty());
    }

    #[test]
    fn sidebar_uses_all_legacy_reports_and_dates_the_winning_group() {
        use crate::notifications::{Notifications, Status};
        let (pane, _wire) = crate::terminal::TerminalPane::fixture_focus();
        let s = SessionModel::local_with_pane("Legacy".into(), pane.clone()).unwrap();
        let mut prefs = Notifications::default();
        let report = |id: &str, state, updated_at_ms| {
            (id.to_owned(), fugue_protocol::ProgramStatusRecord {
                id: id.to_owned(),
                state,
                kind: 0,
                progress: -1,
                app: String::new(),
                title: String::new(),
                message: String::new(),
                updated_at_ms,
                seen: true,
            })
        };
        *pane.reports.lock().unwrap() = Some([
            report("complete", 2, 999),
            report("old", 1, 100),
            report("new", 1, 350),
        ].into());
        let summary = |prefs: &Notifications| rollup(&s, &s.tabs[0], prefs).unwrap();
        let visible = summary(&prefs);
        // The legacy keyboard rank favors Done, the visible group favors Working.
        assert_eq!(visible.filter_rank, 2);
        let detail = visible.detail.unwrap();
        assert_eq!((detail.group, detail.since), (Group::Working, 350));
        prefs.toggle(Some(Status::Working), None);
        let detail = summary(&prefs).detail.unwrap();
        assert_eq!((detail.group, detail.since), (Group::Done, 999));
        *pane.reports.lock().unwrap() = Some([report("shell", 0, 0)].into());
        prefs.include_idle_processes = true;
        assert!(summary(&prefs).detail.is_none());
        let sessions = std::slice::from_ref(&s);
        assert_eq!(filter_targets(sessions, "", Mode::Session, &prefs).len(), 1);
        prefs.include_idle_processes = false;
        assert!(filter_targets(sessions, "", Mode::Session, &prefs).is_empty());
        prefs.include_idle_processes = true;
        *pane.activity.lock().unwrap() = Some(BlockActivity::idle(0));
        assert!(summary(&prefs).detail.is_none());
        *pane.reports.lock().unwrap() = None;
        assert!(rollup(&s, &s.tabs[0], &prefs).is_none());
    }

    #[test]
    fn priority_uses_all_live_panes_and_respects_status_and_tab_mute() {
        use crate::notifications::{Channel, Notifications, Status};
        let (a, _wire_a) = crate::terminal::TerminalPane::fixture_focus();
        let (b, _wire_b) = crate::terminal::TerminalPane::fixture_focus();
        let mut s = SessionModel::local_with_pane("Split".into(), a.clone()).unwrap();
        s.panes.insert(b.id, b.clone());
        let mut tab = s.tabs.remove(0);
        tab.layout = tab
            .layout
            .split_leaf(a.id, crate::model::SplitAxis::Columns, b.id);
        let mut prefs = Notifications::default();
        let group = |t: &TabModel, prefs: &Notifications| {
            rollup(&s, t, prefs).and_then(|r| r.detail).map(|d| d.group)
        };
        let mut first = BlockActivity::idle(0);
        first.phase = Phase::Working;
        *a.activity.lock().unwrap() = Some(first);
        let mut second = BlockActivity::idle(0);
        second.phase = Phase::Blocked;
        *b.activity.lock().unwrap() = Some(second);
        prefs.toggle(Some(Status::Blocked), Some(Channel::Tabs));
        assert_eq!(group(&tab, &prefs), Some(Group::Blocked));
        prefs.toggle(Some(Status::Blocked), None);
        assert_eq!(group(&tab, &prefs), Some(Group::Working));
        b.activity.lock().unwrap().as_mut().unwrap().phase = Phase::Error;
        assert_eq!(group(&tab, &prefs), Some(Group::Failed));
        b.exit.record(0);
        assert_eq!(group(&tab, &prefs), Some(Group::Working));
        tab.muted = true;
        assert_eq!(group(&tab, &prefs), None);
        tab.muted = false;
        a.activity.lock().unwrap().as_mut().unwrap().phase = Phase::Idle;
        assert_eq!(group(&tab, &prefs), None);
    }
    #[test]
    fn changing_tab_placement_retains_sidebar_group_and_folds() {
        let mut state = State {
            grouping: Mode::Session,
            shown: true,
            ..Default::default()
        };
        state.collapsed[Group::Failed as usize] = true;
        state.swap = Some(Swap {
            from: Mode::Priority,
            start: Instant::now(),
            origin: None,
        });
        state.cancel_transition();
        assert!(state.swap.is_none());
        assert_eq!(state.mode(), Mode::Session);
        assert!(state.collapsed[Group::Failed as usize]);
        state.shown = false;
        assert_eq!(state.mode(), Mode::All);
        state.shown = true;
        assert_eq!(state.mode(), Mode::Session);
    }

    #[test]
    fn compact_age_matches_tab_activity_detail() {
        for (elapsed, due) in [
            (59_999, 60_000),
            (3_599_999, 3_600_000),
            (3_600_000, 7_200_000),
            (86_400_001, 172_800_000),
        ] {
            assert_eq!(next_age(42_303, 42_303 + elapsed), 42_303 + due);
        }
        for (seconds, label) in [
            (-1, "now"),
            (59, "now"),
            (60, "1m"),
            (3599, "59m"),
            (3600, "1h"),
            (86399, "23h"),
            (86400, "1d"),
        ] {
            assert_eq!(age(0, seconds * 1000), label);
        }
    }
    #[test]
    fn interrupted_glide_starts_at_the_painted_height_and_keeps_its_owner() {
        let start = Glide {
            owner: Uuid::new_v4(), id: Uuid::new_v4(), y: 27., height: 30., detail: None,
        };
        let end = Glide { y: 307., height: 44., ..start };
        let middle = start.towards(end, 0.5).unwrap();
        assert_eq!((middle.y, middle.height), (167., 37.));
        let reversed = middle.towards(start, 0.).unwrap();
        assert_eq!((reversed.y, reversed.height), (middle.y, middle.height));
        let settled = reversed.towards(start, 1.).unwrap();
        assert_eq!((settled.y, settled.height), (start.y, start.height));
        assert!(middle.towards(Glide { owner: Uuid::new_v4(), ..end }, 0.5).is_none());
        assert!(middle.towards(Glide { id: Uuid::new_v4(), ..end }, 0.5).is_none());
    }

    #[test]
    fn fade_gap_and_glide_follow_different_curves() {
        assert_eq!(transition(0.), (true, 1., 0.));
        assert!(transition(0.05).1 < 0.5);
        assert_eq!(transition(0.11).1, 0.);
        assert!(transition(0.11).2 > 0.5);
        assert!(transition(0.20).1 > 0.5);
        assert_eq!(transition(0.32), (false, 1., 1.));
    }
}
