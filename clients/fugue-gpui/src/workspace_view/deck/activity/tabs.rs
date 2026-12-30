//! Agents sidebar gestures use the terminal tab as their unit. Hit tests
//! always use the original row slots, never an animated preview's position.
use super::*;
use crate::workspace_view::{host_palette, tab_drag};
use gpui::{point, Bounds};
use serde_json::json;
type P = Point<Pixels>;
const LIFT: f32 = 5.;
const RETURN: f32 = 0.22;
const OPEN: Duration = Duration::from_millis(600);
const ESCAPE: f32 = 66.;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Slot {
    tab: Uuid,
    top: f32,
    height: f32,
}
impl Slot {
    fn mid(self) -> f32 {
        self.top + self.height * 0.5
    }
}
#[derive(Clone)]
struct GroupBox {
    section: Section,
    top: f32,
    bottom: f32,
    closed: bool,
    slots: Vec<Slot>,
}
impl GroupBox {
    fn order(&self) -> Vec<Uuid> {
        self.slots.iter().map(|s| s.tab).collect()
    }
    fn slot(&self, tab: Uuid) -> Option<Slot> {
        self.slots.iter().find(|s| s.tab == tab).copied()
    }
    fn sorted_positions(&self, order: &[Uuid]) -> HashMap<Uuid, f32> {
        let Some(first) = self.slots.first() else {
            return HashMap::new();
        };
        let mut top = first.top;
        let mut positions = HashMap::new();
        for tab in order {
            if let Some(s) = self.slot(*tab) {
                positions.insert(*tab, top - s.top);
                top += s.height;
            }
        }
        positions
    }
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum Target {
    Home(usize),
    Other(Section, usize),
    New(f32),
    Away,
}
fn destination(
    source: &GroupBox,
    slot: Slot,
    index: usize,
    groups: &[GroupBox],
    viewport: Bounds<Pixels>,
    origin: P,
    pos: P,
    many: bool,
    compatible: impl Fn(Section) -> bool,
) -> Target {
    let x = f32::from(pos.x);
    let y = f32::from(pos.y);
    if x < 0.
        || x >= f32::from(viewport.right())
        || pos.y < viewport.top()
        || pos.y >= viewport.bottom()
    {
        return Target::Away;
    }
    let Section::Session(host, _) = source.section else {
        return Target::Away;
    };
    let slack = GAP / 2.;
    if let Some(other) = groups
        .iter()
        .find(|g| y >= g.top - slack && y < g.bottom + slack)
    {
        if other.section != source.section {
            if !compatible(other.section) {
                return Target::Away;
            }
            let index = if other.closed {
                other.slots.len()
            } else {
                other.slots.iter().take_while(|s| s.mid() < y).count()
            };
            return Target::Other(other.section, index);
        }
    } else if many {
        let bottom = groups
            .iter()
            .filter(|g| matches!(g.section,Section::Session(h,_) if h==host))
            .map(|g| g.bottom)
            .fold(source.bottom, f32::max);
        if y > bottom + slack && !groups.iter().any(|g| g.top > bottom && y >= g.top) {
            return Target::New(bottom + GAP);
        }
    }
    let mids: Vec<_> = source.slots.iter().map(|s| s.mid()).collect();
    let center = slot.mid() + f32::from(pos.y - origin.y);
    let cross = f32::from(pos.x - origin.x);
    let past = (center - center.clamp(mids[0], *mids.last().unwrap())).abs();
    if cross.hypot(past) > ESCAPE {
        return Target::Away;
    }
    Target::Home(tab_drag::slot(&mids, index, center))
}

fn complete(listed: &[Uuid], all: &[Uuid]) -> Option<Vec<Uuid>> {
    let mut order = listed.iter();
    let visible: HashSet<_> = listed.iter().copied().collect();
    if visible.len() != listed.len() || !listed.iter().all(|id| all.contains(id)) {
        return None;
    }
    all.iter()
        .map(|id| {
            if visible.contains(id) {
                order.next().copied()
            } else {
                Some(*id)
            }
        })
        .collect()
}

fn anchor_index(listed: &[Uuid], index: usize, all: &[Uuid]) -> Option<usize> {
    if let Some(before) = listed.get(index) {
        all.iter().position(|t| t == before)
    } else {
        let after = listed.last()?;
        all.iter().position(|t| t == after).map(|i| i + 1)
    }
}

#[derive(Clone)]
struct Grip {
    key: Key,
    slot: Slot,
    source: GroupBox,
    all: Vec<Uuid>,
    panes: Vec<Uuid>,
    origin: P,
    pos: P,
    lifted: bool,
    target: Target,
    open: Option<(Section, Instant)>,
    title: String,
    icon: usize,
}
impl Grip {
    fn order(&self) -> Vec<Uuid> {
        let mut ids = self.source.order();
        if let Target::Home(to) = self.target {
            ids.retain(|t| *t != self.slot.tab);
            ids.insert(to.min(ids.len()), self.slot.tab);
        }
        ids
    }
    fn preview(&self) -> P {
        let dx = f32::from(self.pos.x - self.origin.x);
        let dy = f32::from(self.pos.y - self.origin.y);
        let x = if matches!(self.target, Target::Home(_)) {
            tab_drag::resistance(dx, true)
        } else {
            dx
        };
        point(px(x), px(self.slot.mid() + dy))
    }
}
struct Settle {
    start: Instant,
    grip: Grip,
    to: f32,
}
struct Shift {
    start: Instant,
    from: f32,
    to: f32,
}
impl Shift {
    fn value(&self) -> f32 {
        let t = self.start.elapsed().as_secs_f32();
        if t >= RETURN {
            self.to
        } else {
            self.from + (self.to - self.from) * Motion::Snappy.progress(t, false)
        }
    }
}

#[derive(Default)]
pub(in crate::workspace_view::deck) struct State {
    grip: Option<Grip>,
    settle: Option<Settle>,
    shifts: HashMap<Uuid, Shift>,
    busy: Option<Grip>,
    suppress_click: bool,
}
impl State {
    pub(super) fn click(&self) -> bool {
        !self.suppress_click
    }

    pub(super) fn hidden(&self, id: Uuid) -> bool {
        self.grip
            .as_ref()
            .filter(|g| g.lifted)
            .or_else(|| self.settle.as_ref().map(|s| &s.grip))
            .or(self.busy.as_ref())
            .is_some_and(|g| g.slot.tab == id)
    }
    pub(super) fn shift(&self, id: Uuid) -> f32 {
        self.shifts.get(&id).map_or(0., Shift::value)
    }
    fn retarget(&mut self, offsets: HashMap<Uuid, f32>, animated: bool) {
        let mut next = HashMap::new();
        let now = Instant::now();
        for id in offsets.keys().chain(self.shifts.keys()) {
            let to = offsets.get(id).copied().unwrap_or(0.);
            let from = if animated { self.shift(*id) } else { to };
            next.insert(
                *id,
                Shift {
                    start: now,
                    from,
                    to,
                },
            );
        }
        self.shifts = next;
    }
    fn settle(&mut self, g: Grip, landed: bool, animated: bool) {
        self.settle = None;
        if !animated || !g.lifted {
            self.shifts.clear();
            return;
        }
        let offsets = if landed {
            g.source.sorted_positions(&g.order())
        } else {
            HashMap::new()
        };
        // On acknowledgement the list has already been reordered. Rebase
        // each row's current translation against its new layout origin.
        let to = g.slot.mid() + offsets.get(&g.slot.tab).copied().unwrap_or(0.);
        for (id, shift) in &mut self.shifts {
            shift.from = shift.value() - offsets.get(id).copied().unwrap_or(0.);
            shift.to = 0.;
            shift.start = Instant::now();
        }
        self.settle = Some(Settle {
            start: Instant::now(),
            grip: g,
            to,
        });
    }
    pub(super) fn tick(&mut self, animate: bool, w: &mut Window) {
        if !animate
            || self
                .settle
                .as_ref()
                .is_some_and(|r| r.start.elapsed().as_secs_f32() >= RETURN)
        {
            self.settle = None;
        }
        if !animate {
            for s in self.shifts.values_mut() {
                s.from = s.to;
            }
        }
        self.shifts
            .retain(|_, s| s.to != 0. || s.start.elapsed().as_secs_f32() < RETURN);
        if self.settle.is_some()
            || self
                .shifts
                .values()
                .any(|s| s.from != s.to && s.start.elapsed().as_secs_f32() < RETURN)
        {
            w.request_animation_frame();
        }
    }
}

impl Agents {
    fn tab_groups(&self) -> Vec<GroupBox> {
        let scroll = self.side.scroll();
        let origin = f32::from(scroll.bounds().top() + scroll.offset().y);
        let mut groups = Vec::new();
        for (section, rows, start) in self.visible_groups(true) {
            let top = origin + start;
            let frame = self.side.frame(section);
            let mut y = top + HEAD;
            let mut slots: Vec<Slot> = Vec::new();
            for (n, i) in rows.iter().enumerate() {
                let row = &self.rows[*i];
                if self.pending.contains(row.key) {
                    continue;
                }
                if let Some(s) = slots.last_mut().filter(|s| s.tab == row.tab) {
                    s.height += NORMAL;
                } else {
                    slots.push(Slot {
                        tab: row.tab,
                        top: y + frame.shift + n as f32 * NORMAL,
                        height: NORMAL,
                    });
                }
            }
            y += rows.len() as f32 * NORMAL * frame.height;
            groups.push(GroupBox {
                section,
                top,
                bottom: y,
                slots,
                closed: self.side.closed.contains(&section),
            });
        }
        groups
    }
    fn animated_tabs(&self) -> bool {
        self.motion != Motion::Off && !crate::config::reduce_motion()
    }
    pub(super) fn can_drag_tabs(&self) -> bool {
        self.sidebar
            && !self.side.active
            && !self.side.filtering()
            && self.slide.is_none()
            && self.search.is_none()
            && self.header.edit.is_none()
            && self.pending.picker.is_none()
            && self.pending.edit.is_none()
            && self.link_menu.is_none()
            && !self.gallery.showing()
            && !self.thread.child.open()
            && self.resize.is_none()
            && self.side.tabs.busy.is_none()
    }
    pub(super) fn press_sidebar_tab(&mut self, key: Key, pos: P, cx: &mut Context<Self>) {
        self.side.tabs.suppress_click = false;
        if !self.can_drag_tabs() || self.pending.contains(key) {
            return;
        }
        let Some(row) = self.rows.iter().find(|r| r.key == key) else {
            return;
        };
        let section = Section::Session(key.host, row.session);
        if self.side.closed.contains(&section)
            || self.side.motion.contains_key(&section)
            || self
                .side
                .motion
                .keys()
                .any(|s| matches!(s, Section::Host(_)))
        {
            return;
        }
        let Some(source) = self.tab_groups().into_iter().find(|g| g.section == section) else {
            return;
        };
        let Some(slot) = source.slot(row.tab) else {
            return;
        };
        let Some(session) = self.drag_session(section, cx) else {
            return;
        };
        let Some(tab) = session.tabs.iter().find(|t| t.id == row.tab) else {
            return;
        };
        let all = session.tabs.iter().map(|t| t.id).collect();
        let panes = tab.pane_ids();
        let index = source.slots.iter().position(|s| s.tab == row.tab).unwrap();
        self.side.tabs.settle = None;
        self.side.tabs.shifts.clear();
        self.side.tabs.grip = Some(Grip {
            key,
            source,
            slot,
            origin: pos,
            pos,
            all,
            panes,
            title: row.title.clone(),
            icon: row.icon,
            lifted: false,
            target: Target::Home(index),
            open: None,
        });
    }
    pub(super) fn drag_window(&self, section: Section) -> Option<WindowHandle<FugueWorkspace>> {
        self.rows
            .iter()
            .find(|r| Section::of(r, false) == Some(section) && !self.pending.contains(r.key))
            .map(|r| r.window)
    }
    fn drag_session<'a>(&self, section: Section, cx: &'a App) -> Option<&'a SessionModel> {
        let Section::Session(host, id) = section else {
            return None;
        };
        self.drag_window(section)?
            .read(cx)
            .ok()?
            .sessions
            .iter()
            .find(|s| s.id == id && s.remote_host_id == host)
    }
    pub(in crate::workspace_view::deck) fn cancel_sidebar_tab(
        &mut self,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(g) = self.side.tabs.grip.take() else {
            return false;
        };
        let animated = self.animated_tabs();
        self.side.tabs.suppress_click = true;
        self.side.tabs.settle(g, false, animated);
        cx.notify();
        true
    }
    pub(in crate::workspace_view::deck) fn update_sidebar_tab(
        &mut self,
        pos: P,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(mut g) = self.side.tabs.grip.take() else {
            return false;
        };
        if !g.lifted && f32::from(pos.x - g.origin.x).hypot(f32::from(pos.y - g.origin.y)) < LIFT {
            self.side.tabs.grip = Some(g);
            return false;
        }
        let groups = self.tab_groups();
        let valid = self.can_drag_tabs()
            && self.drag_session(g.source.section, cx).is_some_and(|s| {
                s.tabs.iter().map(|t| t.id).eq(g.all.iter().copied())
                    && s.tabs
                        .iter()
                        .any(|t| t.id == g.slot.tab && t.pane_ids() == g.panes)
            })
            && groups.iter().any(|h| {
                h.section == g.source.section && !h.closed && h.order() == g.source.order()
            });
        self.side.tabs.suppress_click = true;
        if !valid {
            self.side.tabs.shifts.clear();
            cx.notify();
            return true;
        }
        let index = match g.target {
            Target::Home(i) => i,
            _ => g
                .source
                .order()
                .iter()
                .position(|id| *id == g.slot.tab)
                .unwrap(),
        };
        let source = self.drag_session(g.source.section, cx).unwrap();
        let target = if self.outside_host(g.key.host, pos.y) {
            Target::Away
        } else {
            destination(
                &g.source,
                g.slot,
                index,
                &groups,
                self.side.scroll().bounds(),
                g.origin,
                pos,
                g.all.len() > 1,
                |id| {
                    self.drag_session(id, cx)
                        .is_some_and(|dest| host_palette::compatible(source, dest))
                },
            )
        };
        g.pos = pos;
        g.lifted = true;
        if target != g.target {
            g.target = target;
            let offsets = if matches!(target, Target::Home(_)) {
                g.source.sorted_positions(&g.order())
            } else {
                HashMap::new()
            };
            let animated = self.animated_tabs();
            self.side.tabs.retarget(offsets, animated);
        }
        let collapsed = match target {
            Target::Other(id, _) if self.side.closed.contains(&id) => Some(id),
            _ => None,
        };
        if collapsed != g.open.map(|(id, _)| id) {
            g.open = collapsed.map(|id| (id, Instant::now()));
            if let Some(token) = g.open {
                cx.spawn(async move |weak, cx| {
                    cx.background_executor().timer(OPEN).await;
                    let _ = weak.update(cx, |v, cx| {
                        if v.side.tabs.grip.as_ref().and_then(|g| g.open) == Some(token)
                            && v.side.closed.contains(&token.0)
                        {
                            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                            if std::env::var("FUGUE_GPUI_CAPTURE").as_deref() == Ok("agents-tabs") {
                                let elapsed = token.1.elapsed();
                                eprintln!("Agents session opened after {} ms", elapsed.as_millis());
                                assert!(elapsed + Duration::from_millis(2) >= OPEN);
                            }
                            v.fold(token.0, cx);
                        }
                    });
                })
                .detach();
            }
        }
        self.side.tabs.grip = Some(g);
        cx.notify();
        true
    }
}

struct Plan {
    from: WindowHandle<FugueWorkspace>,
    section: Section,
    tab: Uuid,
    all: Vec<Uuid>,
    order: Option<Vec<Uuid>>,
    to: Option<(WindowHandle<FugueWorkspace>, Uuid)>,
    index: Option<usize>,
    name: Option<String>,
    server: Option<(
        host_palette::Receipt,
        String,
        &'static str,
        serde_json::Value,
    )>,
}
impl Agents {
    fn plan(&self, g: &Grip, cx: &App) -> Option<Plan> {
        let from = self.drag_window(g.source.section)?;
        let source = self.drag_session(g.source.section, cx)?;
        let tab = source.tabs.iter().find(|t| t.id == g.slot.tab)?;
        let mut plan = Plan {
            from,
            section: g.source.section,
            tab: tab.id,
            all: g.all.clone(),
            order: None,
            to: None,
            index: None,
            name: None,
            server: None,
        };
        let mut dest_id = None;
        match g.target {
            Target::Away => return None,
            Target::Home(_) => {
                let order = complete(&g.order(), &g.all)?;
                if order == g.all {
                    return None;
                }
                plan.order = Some(order);
            }
            Target::New(_) => {
                plan.name = Some(tab.display_title(&source.panes));
                dest_id = Some(format!("session:{}", Uuid::new_v4()));
            }
            Target::Other(section, index) => {
                let target = self.drag_session(section, cx)?;
                if !host_palette::compatible(source, target) {
                    return None;
                }
                let listed = self
                    .tab_groups()
                    .into_iter()
                    .find(|s| s.section == section)?
                    .order();
                let all = target.tabs.iter().map(|t| t.id).collect::<Vec<_>>();
                plan.index = anchor_index(&listed, index, &all);
                plan.to = Some((self.drag_window(section)?, target.id));
                dest_id = target.server_session_id.clone();
            }
        }
        if let Some(client) = &source.client {
            let sid = source.server_session_id.clone()?;
            let window = tab.server_window_id.clone()?;
            let dest = dest_id.unwrap_or_else(|| sid.clone());
            let (op, args) = if let Some(order) = &plan.order {
                let names = order
                    .iter()
                    .map(|id| {
                        source
                            .tabs
                            .iter()
                            .find(|t| t.id == *id)?
                            .server_window_id
                            .clone()
                    })
                    .collect::<Option<Vec<_>>>()?;
                (
                    "session.reorder_windows",
                    json!({"session_id":sid,"window_ids":names}),
                )
            } else {
                (
                    "window.move",
                    json!({"window_id":window,"to_session_id":dest,"create":plan.to.is_none(),"focus":true,"label":plan.name,"index":plan.index}),
                )
            };
            plan.server = Some((
                host_palette::Receipt {
                    client: client.clone(),
                    window,
                    dest,
                },
                sid,
                op,
                args,
            ));
        } else if source.server_session_id.is_some() || source.remote_host_id.is_some() {
            return None;
        }
        Some(plan)
    }
    pub(in crate::workspace_view::deck) fn finish_sidebar_tab(
        &mut self,
        pos: P,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.update_sidebar_tab(pos, cx) {
            self.side.tabs.grip = None;
            return false;
        }
        let Some(g) = self.side.tabs.grip.take() else {
            return true;
        };
        let Some(mut plan) = self.plan(&g, cx) else {
            let animated = self.animated_tabs();
            self.side.tabs.settle(g, false, animated);
            cx.notify();
            return true;
        };
        self.side.tabs.busy = Some(g);
        if let Some((receipt, sid, op, args)) = plan.server.take() {
            let client = receipt.client.clone();
            let job = crate::remote::runtime()
                .spawn(async move { client.call_rpc_async(op, args).await });
            cx.spawn(async move |weak, cx| {
                let result = job.await;
                let _ = weak.update(cx, |v, cx| {
                    let success = matches!(result, Ok(Ok(_)));
                    if let Ok(Ok(value)) = result {
                        if let Some(label) = value["label"].as_str().filter(|s| !s.is_empty()) {
                            plan.name = Some(label.to_owned());
                        }
                    }
                    let applied = success && plan.apply(Some(&receipt), cx);
                    if success && !applied {
                        // Structural notifications can win the race against the
                        // reply. Refresh membership rather than moving twice.
                        plan.refresh(&receipt, &sid, cx);
                    }
                    v.end_sidebar_move(plan.order.is_some(), success, cx);
                });
            })
            .detach();
        } else {
            let ok = plan.apply(None, cx);
            self.end_sidebar_move(plan.order.is_some(), ok, cx);
        }
        cx.notify();
        true
    }
    fn end_sidebar_move(&mut self, reorder: bool, ok: bool, cx: &mut Context<Self>) {
        let Some(g) = self.side.tabs.busy.take() else {
            return;
        };
        let selected = self
            .selection
            .is_some_and(|k| k.host == g.key.host && g.panes.contains(&k.pane));
        let animated = self.animated_tabs();
        if reorder || !ok {
            self.side.tabs.settle(g, ok, animated);
        } else {
            self.side.tabs.shifts.clear();
        }
        if !ok {
            self.move_failed(cx);
        }
        self.sync(cx);
        if ok && selected {
            self.show_selection(cx);
        }
        cx.notify();
    }
}

impl Plan {
    fn refresh(&self, r: &host_palette::Receipt, sid: &str, cx: &mut App) {
        let _ = self.from.update(cx, |v, _, cx| {
            v.structures.reattach(&r.client, sid, &v.sessions);
            cx.notify();
        });
        if r.dest != sid {
            let _ = self
                .to
                .map(|t| t.0)
                .unwrap_or(self.from)
                .update(cx, |v, _, cx| {
                    v.structures
                        .discover(&r.client, r.dest.clone(), &v.sessions);
                    cx.notify();
                });
        }
    }
    fn apply(&self, receipt: Option<&host_palette::Receipt>, cx: &mut App) -> bool {
        let Section::Session(host, session) = self.section else {
            return false;
        };
        self.from
            .update(cx, |v, _, cx| {
                let previous = v.focused_pane().map(|p| p.id);
                let Some(s) = v
                    .sessions
                    .iter_mut()
                    .find(|s| s.id == session && s.remote_host_id == host)
                else {
                    return false;
                };
                if !s.tabs.iter().map(|t| t.id).eq(self.all.iter().copied()) {
                    return false;
                }
                if let Some(order) = &self.order {
                    if let Some(r) = receipt {
                        if !s.client.as_ref().is_some_and(|c| Arc::ptr_eq(c, &r.client)) {
                            return false;
                        }
                    } else if s.client.is_some() {
                        return false;
                    }
                    let positions = order
                        .iter()
                        .enumerate()
                        .map(|(i, k)| (*k, i))
                        .collect::<HashMap<_, _>>();
                    s.tabs.sort_by_key(|t| positions[&t.id]);
                } else {
                    let moved = match self.to {
                        Some((other, id)) if other.window_id() != self.from.window_id() => {
                            tab_drag::peer::move_from_agents(
                                v,
                                other.window_id(),
                                self.tab,
                                id,
                                self.index,
                                receipt,
                                cx,
                            )
                        }
                        _ => host_palette::transfer_after(
                            &mut v.sessions,
                            None,
                            self.tab,
                            self.to.map(|t| t.1),
                            self.index,
                            self.name.as_deref(),
                            receipt,
                        ),
                    };
                    let Ok(dest) = moved else {
                        return false;
                    };
                    if v.sessions.is_empty() {
                        v.close_mirror_group(cx);
                    } else if !v.sessions.iter().any(|s| s.id == v.active_session) {
                        v.active_session = dest;
                    }
                    v.follow_pane_change(previous);
                }
                cx.notify();
                true
            })
            .unwrap_or(false)
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn sidebar_drag_overlay(
        &self,
        p: Palette,
        width: f32,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        if !self.sidebar || self.side.active {
            return None;
        }
        let state = &self.side.tabs;
        let live = state.grip.as_ref().filter(|g| g.lifted);
        let g = live.or_else(|| state.settle.as_ref().map(|s| &s.grip))?;
        let mut pos = g.preview();
        let mut over = div().absolute().inset_0();
        if let Some(s) = &state.settle {
            let t = Motion::Snappy.progress(s.start.elapsed().as_secs_f32(), false);
            pos = point(pos.x * (1. - t), pos.y + (px(s.to) - pos.y) * t);
        } else {
            over = over
                .occlude()
                .cursor(gpui::CursorStyle::ClosedHand)
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if e.pressed_button == Some(MouseButton::Left) {
                        v.update_sidebar_tab(e.position, cx);
                    } else {
                        v.cancel_sidebar_tab(cx);
                    }
                    cx.stop_propagation();
                }))
                .on_mouse_up(
                    MouseButton::Left,
                    cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
                        v.finish_sidebar_tab(e.position, cx);
                        cx.stop_propagation();
                    }),
                );
            let accent = p.accent();
            let target = |y, h| {
                div()
                    .absolute()
                    .left(px(4.))
                    .top(px(y))
                    .w(px(width - 8.))
                    .h(px(h))
                    .rounded(px(8.))
                    .bg(accent.opacity(0.12))
                    .border_1()
                    .border_color(accent.opacity(0.45))
            };
            match g.target {
                Target::Other(section, i) => {
                    if let Some(b) = self.tab_groups().into_iter().find(|b| b.section == section) {
                        over = over.child(target(b.top, b.bottom - b.top));
                        if !b.closed && !self.side.motion.contains_key(&section) {
                            let y = b
                                .slots
                                .get(i)
                                .map(|s| s.top)
                                .or_else(|| b.slots.last().map(|s| s.top + s.height));
                            if let Some(y) = y {
                                over = over.child(
                                    div()
                                        .absolute()
                                        .left(px(10.))
                                        .top(px(y - 1.))
                                        .w(px(width - 20.))
                                        .h(px(2.))
                                        .rounded_full()
                                        .bg(accent),
                                );
                            }
                        }
                    }
                }
                Target::New(y) => {
                    over = over.child(
                        target(y, 28.)
                            .border_dashed()
                            .flex()
                            .items_center()
                            .justify_center()
                            .text_size(px(11.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(accent)
                            .child(if self.language.is_chinese() {
                                "新建会话"
                            } else {
                                "New Session"
                            }),
                    )
                }
                _ => {}
            }
        }
        Some(
            over.child(
                div()
                    .absolute()
                    .left(pos.x + px(9.))
                    .top(pos.y - px(NORMAL / 2.))
                    .w(px(width - 18.))
                    .h(px(NORMAL))
                    .rounded_full()
                    .bg(p.raised())
                    .border(px(0.5))
                    .border_color(p.ink.opacity(0.09))
                    .shadow(vec![gpui::BoxShadow {
                        color: hsla(0., 0., 0., if self.theme.dark { 0.45 } else { 0.16 }),
                        offset: point(px(0.), px(3.)),
                        blur_radius: px(8.),
                        spread_radius: px(0.),
                    }])
                    .flex()
                    .items_center()
                    .pl(px(11.))
                    .pr(px(10.))
                    .gap(px(7.))
                    .child(
                        crate::program::tile(g.icon, self.theme.dark, false, true)
                            .size(px(20.))
                            .flex_shrink_0(),
                    )
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .text_size(px(13.))
                            .text_color(p.ink)
                            .child(g.title.clone()),
                    ),
            )
            .into_any_element(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn group(y: f32) -> GroupBox {
        GroupBox {
            section: Section::Session(None, Uuid::new_v4()),
            top: y,
            bottom: y + HEAD + 96.,
            closed: false,
            slots: vec![
                Slot {
                    top: y + HEAD,
                    height: 64.,
                    tab: Uuid::new_v4(),
                },
                Slot {
                    top: y + HEAD + 64.,
                    height: 32.,
                    tab: Uuid::new_v4(),
                },
            ],
        }
    }
    fn at(groups: &[GroupBox], point_at: (f32, f32), many: bool, compatible: bool) -> Target {
        let current = &groups[0];
        let p = |x, y| point(px(x), px(y));
        destination(
            current,
            current.slots[0],
            0,
            groups,
            Bounds::new(p(0., 49.), gpui::size(px(264.), px(690.))),
            p(60., 90.),
            p(point_at.0, point_at.1),
            many,
            |_| compatible,
        )
    }
    #[test]
    fn split_rows_make_room_as_one_tab() {
        let g = group(49.);
        let [a, b] = [g.slots[0].tab, g.slots[1].tab];
        let positions = g.sorted_positions(&[b, a]);
        assert_eq!(positions[&b], -64.);
        assert_eq!(positions[&a], 32.);
        let boxes = [g];
        assert_eq!(at(&boxes, (60., 114.), true, true), Target::Home(0));
        assert_eq!(at(&boxes, (60., 115.), true, true), Target::Home(1));
        assert_eq!(at(&boxes, (127., 120.), true, true), Target::Away);
    }
    #[test]
    fn other_sessions_require_the_same_server_and_honor_midpoints() {
        let mut groups = [group(49.), group(177.)];
        let id = groups[1].section;
        assert_eq!(at(&groups, (72., 235.), true, true), Target::Other(id, 0));
        assert_eq!(at(&groups, (72., 236.), true, true), Target::Other(id, 1));
        assert_eq!(at(&groups, (72., 235.), true, false), Target::Away);
        groups[1].closed = true;
        assert_eq!(at(&groups, (72., 190.), true, true), Target::Other(id, 2));
    }
    #[test]
    fn only_release_below_the_group_inside_the_list_creates_a_session() {
        let groups = [group(49.)];
        assert_eq!(at(&groups, (230., 370.), true, true), Target::New(177.));
        for p in [(65., 40.), (264., 370.), (50., 739.), (-2., 300.)] {
            assert_eq!(at(&groups, p, true, true), Target::Away);
        }
        assert_eq!(at(&groups, (60., 370.), false, true), Target::Away);
    }
    #[test]
    fn unlisted_windows_keep_their_slots_and_insertions_use_live_anchors() {
        let [a, b, c, d] = [1, 2, 3, 4].map(Uuid::from_u128);
        assert_eq!(complete(&[c, a], &[a, b, c, d]), Some(vec![c, b, a, d]));
        assert!(complete(&[a, a], &[a, b, c]).is_none());
        assert!(complete(&[a, d], &[a, b, c]).is_none());
        assert_eq!(anchor_index(&[a, c], 1, &[a, b, c, d]), Some(2));
        assert_eq!(anchor_index(&[a, c], 2, &[a, b, c, d]), Some(3));
        assert_eq!(anchor_index(&[], 0, &[a]), None);
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sidebar_probe(
        &self,
    ) -> (Vec<(f32, Vec<f32>)>, bool, bool, Option<Uuid>) {
        (
            self.tab_groups()
                .iter()
                .map(|g| (g.top + HEAD / 2., g.slots.iter().map(|s| s.mid()).collect()))
                .collect(),
            self.side.tabs.grip.as_ref().is_some_and(|g| g.lifted),
            self.side.tabs.busy.is_some(),
            self.selection.map(|key| key.pane),
        )
    }
}
