//! SidebarGroupHeader, SidebarCollapsibleRows and SessionDragGeometry.
mod drag;
use super::*;
use crate::chrome::pane_symbol;
pub(super) use drag::Tilt;
use gpui::{Bounds, ScrollHandle};
use std::collections::HashMap;
use std::time::Instant;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum Command {
    NewTab,
    Rename,
    Move(isize),
    NewOnHost,
    EditHost,
    Disconnect,
    Remove,
    Close,
}

pub(super) enum Rejected {
    Title {
        page: ValuePage,
        previous: Option<String>,
        sent: Option<String>,
    },
    Name {
        id: Uuid,
        previous: String,
        sent: String,
    },
    Order {
        previous: Vec<Uuid>,
        sent: Vec<Uuid>,
    },
}

const GAP: f32 = 6.;
const HEADER: f32 = 26.;
const STEP: f32 = 32.;
const LIFT: f32 = 5.;
// Two 22 pt buttons, their gap and the trailing inset. Even the padding
// here lies outside TabReorderInput's session drag handle.
const TRAILING_CONTROLS: f32 = 60.;

#[derive(Clone, Copy, Debug)]
pub(super) struct Frame {
    pub height: f32,
    pub alpha: f32,
    pub offset: f32,
}
impl Frame {
    fn settled(collapsed: bool) -> Self {
        let v = if collapsed { 0. } else { 1. };
        Self {
            height: v,
            alpha: v,
            offset: 0.,
        }
    }
}
pub(super) struct Fold {
    from: Frame,
    collapsed: bool,
    start: Instant,
    motion: Motion,
}
impl Fold {
    pub(super) fn settled(collapsed: bool, now: Instant) -> Self {
        Self {
            start: now,
            motion: Motion::Off,
            from: Frame::settled(collapsed),
            collapsed,
        }
    }
    pub(super) fn update(&mut self, collapsed: bool, motion: Motion, now: Instant, w: &Window) {
        self.retarget(collapsed, motion, now);
        if self.motion != Motion::Off && now.duration_since(self.start).as_secs_f32() < 0.55 {
            w.request_animation_frame();
        }
    }

    fn retarget(&mut self, collapsed: bool, motion: Motion, now: Instant) {
        if self.collapsed != collapsed {
            let mut from = self.sample(now);
            if !collapsed && from.height == 0. {
                from.offset = -14.;
            }
            *self = Fold {
                start: now,
                motion,
                from,
                collapsed,
            };
        }
        if motion == Motion::Off {
            self.motion = Motion::Off;
        }
    }
    pub(super) fn sample(&self, now: Instant) -> Frame {
        let seconds = now.duration_since(self.start).as_secs_f32();
        if self.motion == Motion::Off || seconds >= 0.55 {
            return Frame::settled(self.collapsed);
        }
        let t = self.motion.progress(seconds, false);
        // SidebarCollapsibleRows fades independently of the workspace spring.
        let fade = sidebar_activity::curve(seconds / 0.15, 0., 0., 0.58, 1.);
        let end = Frame::settled(self.collapsed);
        let offset = if self.collapsed { -6. } else { 0. };
        Frame {
            height: (self.from.height + (end.height - self.from.height) * t).max(0.),
            alpha: self.from.alpha + (end.alpha - self.from.alpha) * fade,
            offset: self.from.offset + (offset - self.from.offset) * t,
        }
    }
}
#[derive(Clone, Copy)]
struct Slot {
    id: Uuid,
    y: f32,
    h: f32,
}
#[derive(Clone, Copy, PartialEq, Debug)]
enum Hit {
    Name,
    Plus,
    Chevron,
}
struct Press {
    #[cfg(windows)]
    capture: Option<std::rc::Rc<std::cell::Cell<bool>>>,
    id: Uuid,
    hit: Hit,
    width: f32,
    filtering: bool,
    origin: Point<Pixels>,
    last: Point<Pixels>,
    original: Vec<Slot>,
    order: Vec<Uuid>,
    lift: Option<f32>,
    lean: drag::Lean,
    scroll: f32,
    tick: Instant,
}
impl Press {
    fn lost_capture(&self) -> bool {
        #[cfg(windows)]
        { self.capture.as_ref().is_some_and(|live| !live.get()) }
        #[cfg(not(windows))]
        { false }
    }

    fn valid(&self, view: &FugueWorkspace) -> bool {
        if self.lost_capture() || !view.accepts_session_header()
            || self.width != view.prefs.sidebar_width
            || self.filtering != view.filtering_sessions()
        {
            return false;
        }
        let Some(owner) = view.sessions.iter().find(|s| s.id == self.id) else { return false };
        if !view.remote_hosts.is_empty() && view.host_sections.closed(owner.remote_host_id) {
            return false;
        }
        // Never apply a permutation based on slots from before a server
        // insertion, removal or reorder. Other machines have independent slots.
        self.original.is_empty() || self.original.iter().map(|s| s.id).eq(
            view.sessions.iter()
                .filter(|s| view.remote_hosts.is_empty() || s.remote_host_id == owner.remote_host_id)
                .map(|s| s.id)
        )
    }
}

// Both the lifted preview and the server update must use a complete
// permutation even when the drag contains only one host's visible rows.
fn replace_slots<T: Copy + Eq>(all: &mut [T], ordered: &[T]) {
    let mut next = ordered.iter();
    for item in all {
        if ordered.contains(item) {
            if let Some(value) = next.next() {
                *item = *value;
            }
        }
    }
}

fn position(slots: &[Slot], id: Uuid, dy: f32) -> (Vec<Uuid>, f32) {
    let mut order: Vec<_> = slots.iter().map(|s| s.id).collect();
    let Some(start) = order.iter().position(|sid| *sid == id) else {
        return (order, 0.);
    };
    let dragged = slots[start];
    let top = dragged.y + dy;
    let mut slot = slots[0].y;
    let mut idx = 0;
    for (i, other) in slots.iter().enumerate() {
        if i == start {
            continue;
        }
        let edge = if i < start { top } else { top + dragged.h };
        if edge > other.y + other.h / 2. {
            slot += other.h + GAP;
            idx += 1;
        }
    }
    order.remove(start);
    order.insert(idx, id);
    (order, top - slot)
}
fn speed(distance: f32) -> f32 {
    ((distance - 10.) * 19.).clamp(0., 1500.)
}
pub(super) fn session_label(raw: &str) -> Option<&str> {
    let name = raw.trim();
    if name.chars().count() > 128
        || name
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return None;
    }
    Some(if name.is_empty() { "Session" } else { name })
}
// SidebarGroupHeader places its 22pt controls 2.5pt above the
// row centre. The padding below the icons is part of the group, not a button.
fn hit(frame: Bounds<Pixels>, point: Point<Pixels>) -> Hit {
    let y = f32::from(point.y - frame.center().y) + 2.5;
    let x = f32::from(point.x - frame.right());
    if !(-11.0..11.).contains(&y) {
        return Hit::Name;
    }
    if (-36.0..-14.).contains(&x) {
        Hit::Chevron
    } else if (-60.0..-38.).contains(&x) {
        Hit::Plus
    } else {
        Hit::Name
    }
}

fn same_target(frame: Bounds<Pixels>, point: Point<Pixels>, target: Hit) -> bool {
    point.x >= frame.left() && point.x < frame.right()
        && point.y >= frame.top() && point.y < frame.bottom()
        && hit(frame, point) == target
}

fn can_lift(frame: Bounds<Pixels>, point: Point<Pixels>, mods: gpui::Modifiers) -> bool {
    point.x < frame.right() - px(TRAILING_CONTROLS)
        && !(mods.control || mods.platform || mods.alt || mods.shift)
}

/// Only animate a permutation. A collapsing neighbour already moves its
/// followers by changing its own measured height.
struct Slide {
    slot: f32,
    from: f32,
    started: Instant,
    held: bool,
}
impl Slide {
    fn offset(&self, now: Instant, motion: Motion) -> f32 {
        let time = now.duration_since(self.started).as_secs_f32();
        if self.held {
            self.from
        } else if time >= 0.55 {
            0.
        } else {
            self.from * (1. - motion.progress(time, false))
        }
    }
}
#[derive(Default)]
pub(super) struct State {
    pub(super) hover: Option<Uuid>,
    hot: Option<Hit>,
    order: Vec<Uuid>,
    slides: HashMap<Uuid, Slide>,
    motion: Motion,
    folds: HashMap<Uuid, Fold>,
    press: Option<Press>,
    angle: f32,
    landing: Option<drag::Landing>,
    pub groups: close_prompt::Anchors,
    pub scroll: ScrollHandle,
}
impl State {
    pub fn reset(&mut self) {
        self.hover = None;
        self.hot = None;
        self.press = None;
        self.landing = None;
        self.angle = 0.;
    }
    pub fn begin(
        &mut self,
        sessions: &[SessionModel],
        filtering: bool,
        activity: [(Uuid, bool); 4],
        motion: Motion,
        now: Instant,
        w: &Window,
    ) {
        self.groups.clear();
        self.folds.retain(|id, _| {
            sessions.iter().any(|s| s.id == *id) || activity.iter().any(|(key, _)| key == id)
        });
        let motion = if crate::config::reduce_motion() {
            Motion::Off
        } else {
            motion
        };
        for (id, collapsed) in sessions
            .iter()
            .map(|s| (s.id, !filtering && s.collapsed))
            .chain(activity)
        {
            let fold = self
                .folds
                .entry(id)
                .or_insert_with(|| Fold::settled(collapsed, now));
            fold.update(collapsed, motion, now, w);
        }
        self.motion = motion;
        self.angle = self
            .press
            .as_mut()
            .filter(|p| p.lift.is_some())
            .map_or(0., |p| p.lean.frame(now, motion != Motion::Off, w));
        if self.press.is_some() || filtering || motion == Motion::Off {
            self.landing = None;
        }
        if let Some(landing) = &self.landing {
            if let Some(angle) = landing.sample(now) {
                self.angle = angle;
                w.request_animation_frame();
            } else {
                self.landing = None;
            }
        }
        if filtering || motion == Motion::Off {
            self.slides.clear();
            self.order.clear();
            return;
        }
        let indices = self.order(sessions);
        let order = indices.iter().map(|&i| sessions[i].id).collect::<Vec<_>>();
        let moved = order != self.order
            && order.len() == self.order.len()
            && order.iter().all(|id| self.slides.contains_key(id));
        self.slides.retain(|id, _| order.contains(id));
        let mut slot = 0.;
        for idx in indices {
            let s = &sessions[idx];
            let lift = self.lift(s.id);
            let slide = self.slides.entry(s.id).or_insert(Slide {
                slot,
                from: 0.,
                started: now,
                held: false,
            });
            if let Some(offset) = lift {
                slide.held = true;
                slide.from = offset;
            } else if moved || slide.held {
                slide.from = slide.slot - slot + slide.offset(now, motion);
                slide.held = false;
                slide.started = now;
            }
            slide.slot = slot;
            if !slide.held && slide.offset(now, motion).abs() > 0.02 {
                w.request_animation_frame();
            }
            slot +=
                HEADER + GAP + STEP * s.tabs.len() as f32 * self.folds[&s.id].sample(now).height;
        }
        self.order = order;
    }
    pub fn displacement(&self, id: Uuid, now: Instant) -> f32 {
        self.slides.get(&id).map_or(0., |s| s.offset(now, self.motion))
    }
    pub fn frame(&self, id: Uuid, now: Instant) -> Frame {
        self.folds[&id].sample(now)
    }
    pub fn tilt(&self, id: Uuid, width: f32, height: f32) -> Tilt {
        Tilt::new(
            if self.lift(id).is_some() || self.landing.as_ref().is_some_and(|r| r.id == id) {
                self.angle
            } else {
                0.
            },
            width,
            height,
        )
    }
    pub fn lift(&self, id: Uuid) -> Option<f32> {
        self.press
            .as_ref()
            .filter(|p| p.id == id)
            .and_then(|p| p.lift)
    }
    pub fn order(&self, sessions: &[SessionModel]) -> Vec<usize> {
        let mut indices: Vec<_> = (0..sessions.len()).collect();
        if let Some(p) = self.press.as_ref().filter(|p| p.lift.is_some()) {
            let subset: Vec<_> = p
                .order
                .iter()
                .filter_map(|id| sessions.iter().position(|session| session.id == *id))
                .collect();
            replace_slots(&mut indices, &subset);
        }
        indices
    }
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(crate) fn angle(&self) -> f32 {
        self.angle
    }
    pub fn moving(&self) -> bool {
        self.press.as_ref().is_some_and(|p| p.lift.is_some())
    }
    pub fn tick(&mut self) -> bool {
        let Some(p) = self.press.as_mut().filter(|p| p.lift.is_some()) else {
            return false;
        };
        let now = Instant::now();
        let dt = now.duration_since(p.tick).as_secs_f32().min(0.05);
        p.tick = now;
        let b = self.scroll.bounds();
        let rate = speed((b.top() - p.last.y).into()) - speed((p.last.y - b.bottom()).into());
        if rate == 0. {
            return false;
        }
        let old = self.scroll.offset();
        let y = (old.y + px(rate * dt)).clamp(-self.scroll.max_offset().height, px(0.));
        if y == old.y {
            return false;
        }
        self.scroll.set_offset(gpui::point(old.x, y));
        let last = p.last;
        self.motion(last)
    }
    pub(super) fn pointer_move(&mut self, event: &MouseMoveEvent) -> bool {
        let Some(press) = self.press.as_ref() else { return false };
        if press.lost_capture() || event.pressed_button.is_none() {
            self.reset();
            return true;
        }
        event.pressed_button == Some(MouseButton::Left) && self.motion(event.position)
    }

    fn motion(&mut self, point: Point<Pixels>) -> bool {
        let Some(p) = &mut self.press else {
            return false;
        };
        p.last = point;
        let d = point - p.origin;
        if p.lift.is_none() {
            if f32::from(d.x).hypot(f32::from(d.y)) < LIFT {
                return false;
            }
            // A button tracks until mouse-up, even after leaving and
            // returning. Only a press on the title can lift the group.
            if p.hit != Hit::Name {
                return false;
            }
            if p.original.len() < 2 {
                self.press = None;
                return false;
            }
            self.hover = None;
            self.hot = None;
        }
        p.lean.update(
            f32::from(point.x),
            Instant::now(),
            self.motion != Motion::Off,
        );
        let (order, delta) = position(
            &p.original,
            p.id,
            f32::from(d.y) + p.scroll - f32::from(self.scroll.offset().y),
        );
        p.order = order;
        p.lift = Some(delta);
        true
    }
}
impl FugueWorkspace {
    pub(super) fn filtering_sessions(&self) -> bool {
        (self.prefs.tab_style.is_sidebar() && self.activity_sidebar.shown)
            || !self.filter_query.trim().is_empty()
    }
    fn shift_destination(&self, id: Uuid, dir: isize) -> Option<usize> {
        if self.filtering_sessions() {
            return None;
        }
        let source = self.sessions.iter().position(|s| s.id == id)?;
        let owner = self.sessions[source].remote_host_id;
        let mut i = source;
        while dir != 0 {
            i = i.checked_add_signed(dir)?;
            let next = self.sessions.get(i)?;
            if self.remote_hosts.is_empty() || next.remote_host_id == owner {
                return Some(i);
            }
        }
        None
    }
    pub(super) fn can_shift_session(&self, id: Uuid, dir: isize) -> bool {
        self.shift_destination(id, dir).is_some()
    }
    fn place_sessions(&mut self, ids: &[Uuid]) {
        let mut slots = self
            .sessions
            .iter()
            .enumerate()
            .filter_map(|(i, s)| ids.contains(&s.id).then_some(i))
            .collect::<Vec<_>>();
        let order = ids
            .iter()
            .copied()
            .filter(|id| self.sessions.iter().any(|s| s.id == *id))
            .collect::<Vec<_>>();
        if slots.len() != order.len() {
            return;
        }
        for (idx, id) in slots.drain(..).zip(order) {
            if let Some(src) = self.sessions.iter().position(|s| s.id == id) {
                self.sessions.swap(idx, src);
            }
        }
    }
    pub(super) fn server_order(&mut self, host: Option<Uuid>, ids: &[String]) {
        let matched = ids
            .iter()
            .filter_map(|id| {
                self.sessions
                    .iter()
                    .find(|s| {
                        s.remote_host_id == host
                            && s.server_session_id.as_deref().is_some_and(|key| {
                                key.trim_start_matches("session:")
                                    == id.trim_start_matches("session:")
                            })
                    })
                    .map(|s| s.id)
            })
            .collect::<Vec<_>>();
        self.place_sessions(&matched);
    }
    pub(super) fn reject_session_edit(&mut self, edit: Rejected, error: String) {
        // Never replace newer edits or a different host's slots on a late response.
        match edit {
            Rejected::Title {
                page,
                previous,
                sent,
            } => self.reject_title(page, previous, sent),
            Rejected::Name { id, previous, sent } => {
                if let Some(s) = self
                    .sessions
                    .iter_mut()
                    .find(|s| s.id == id && s.name == sent)
                {
                    s.name = previous;
                }
            }
            Rejected::Order { previous, sent } => {
                if self
                    .sessions
                    .iter()
                    .map(|s| s.id)
                    .filter(|id| sent.contains(id))
                    .eq(sent.iter().copied())
                {
                    self.place_sessions(&previous);
                }
            }
        }
        self.status_toast = Some((error, Instant::now()));
    }
    fn reorder_sessions(&mut self, ids: Vec<Uuid>) {
        if !self.filtering_sessions() {
            self.apply_session_order(ids);
        }
    }

    // Agents has its own filter. The terminal may be showing Activity or a
    // search while Agents is reordering a completely unfiltered host.
    pub(super) fn reorder_deck_session(
        &mut self,
        host: Option<Uuid>,
        before: &[Uuid],
        source: usize,
        dest: usize,
    ) -> bool {
        let slots: Vec<_> = self
            .sessions
            .iter()
            .enumerate()
            .filter_map(|(i, s)| (s.remote_host_id == host && before.contains(&s.id)).then_some(i))
            .collect();
        if source == dest
            || source >= before.len()
            || dest >= before.len()
            || !slots
                .iter()
                .map(|&i| self.sessions[i].id)
                .eq(before.iter().copied())
        {
            return false;
        }
        let mut moved = before.to_vec();
        let id = moved.remove(source);
        moved.insert(dest, id);
        let mut order: Vec<_> = self.sessions.iter().map(|s| s.id).collect();
        for (i, id) in slots.into_iter().zip(moved) {
            order[i] = id;
        }
        self.apply_session_order(order);
        true
    }

    fn apply_session_order(&mut self, ids: Vec<Uuid>) {
        if ids.len() != self.sessions.len() || ids.iter().eq(self.sessions.iter().map(|s| &s.id)) {
            return;
        }
        let next = ids
            .iter()
            .filter_map(|id| self.sessions.iter().find(|s| s.id == *id))
            .collect::<Vec<_>>();
        if next.len() != ids.len() {
            return;
        }
        // Each server orders only its own slots. Crossing another host's group
        // alone changes the local presentation without writing either registry.
        for (i, s) in next.iter().enumerate() {
            let (Some(client), Some(_)) = (&s.client, &s.server_session_id) else {
                continue;
            };
            let host = s.remote_host_id;
            if next[..i].iter().any(|s| {
                s.remote_host_id == host && s.client.is_some() && s.server_session_id.is_some()
            }) {
                continue;
            }
            let members = |m: &&SessionModel| {
                m.remote_host_id == host && m.client.is_some() && m.server_session_id.is_some()
            };
            let order = next
                .iter()
                .copied()
                .filter(members)
                .filter_map(|s| s.server_session_id.as_deref())
                .collect::<Vec<_>>();
            if self
                .sessions
                .iter()
                .filter(members)
                .filter_map(|s| s.server_session_id.as_deref())
                .eq(order.iter().copied())
            {
                continue;
            }
            let previous = self.sessions.iter().filter(members).map(|s| s.id).collect();
            let sent = next.iter().copied().filter(members).map(|s| s.id).collect();
            let tx = self.async_tx.clone();
            client.queue_session_edit(
                "session.reorder",
                serde_json::json!({"session_ids":order}),
                move |e| {
                    let _ = tx.send(AsyncEvent::SessionEditFailed(
                        Rejected::Order { previous, sent },
                        e,
                    ));
                },
            );
        }
        self.place_sessions(&ids);
    }
    pub(super) fn apply_session_menu(
        &mut self,
        id: Uuid,
        cmd: Command,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(idx) = self.sessions.iter().position(|s| s.id == id) else {
            return;
        };
        match cmd {
            Command::NewTab => self.new_session_tab(id, cx),
            Command::Rename => {
                // The menu has just restored the Find editor. Park its
                // selection and undo history before borrowing the input line.
                self.blur_find();
                let session = &mut self.sessions[idx];
                session.collapsed = false;
                let text = session.name.clone();
                self.palette_query = Default::default();
                self.palette_query.focus(&text, true);
                self.filter_focused = false;
                self.focus_handle.focus(w);
                self.overlay = ActiveOverlay::InlineSession { id, text };
            }
            Command::Move(dir) => {
                if let Some(to) = self.shift_destination(id, dir) {
                    let mut ids = self.sessions.iter().map(|s| s.id).collect::<Vec<_>>();
                    ids.swap(idx, to);
                    self.reorder_sessions(ids);
                }
            }
            Command::Close => self.request_close(CloseScope::Session(id), w, cx),
            other => {
                if let Some(host) = self.sessions[idx].remote_host_id {
                    match other {
                        Command::NewOnHost => self.create_session_on_remote_host(host),
                        Command::EditHost => self.begin_host_edit(host),
                        Command::Disconnect => self.disconnect_remote_host(host),
                        Command::Remove => self.remove_remote_host(host),
                        _ => {}
                    }
                }
            }
        }
        cx.notify();
    }
    // Both the command palette and sidebar must release focus immediately,
    // including when a remote rename is waiting for its reply.
    pub(super) fn save_session_label(&mut self, id: Uuid, label: &str) {
        if let Some(session) = self.sessions.iter_mut().find(|s| s.id == id) {
            if session.name != label {
                if let (Some(client), Some(sid)) = (&session.client, &session.server_session_id) {
                    let tx = self.async_tx.clone();
                    let rollback = Rejected::Name {
                        id: session.id,
                        previous: session.name.clone(),
                        sent: label.to_owned(),
                    };
                    client.queue_session_edit(
                        "session.set_label",
                        serde_json::json!({"session_id":sid,"label":label}),
                        move |e| {
                            let _ = tx.send(AsyncEvent::SessionEditFailed(rollback, e));
                        },
                    );
                }
                session.name = label.to_owned();
            }
        }
    }

    pub(super) fn complete_session_name(&mut self, save: bool) {
        let ActiveOverlay::InlineSession { id, text } = &mut self.overlay else {
            return;
        };
        if save {
            self.palette_query.commit_composition(text);
            if let Some(label) = session_label(text) {
                let (id, label) = (*id, label.to_owned());
                self.save_session_label(id, &label);
            }
        }
        self.palette_query.blur();
        self.overlay = ActiveOverlay::None;
    }
    pub(super) fn inline_session_key(
        &mut self,
        key: &gpui::Keystroke,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let ActiveOverlay::InlineSession { text, .. } = &mut self.overlay else {
            return;
        };
        match key.key.as_str() {
            "enter" if self.palette_query.marked(text).is_some() => return,
            "escape" | "enter" | "tab" => {
                self.complete_session_name(key.key != "escape");
                self.focus_navigation_target(window);
            }
            _ => {
                if self.palette_query.key(text, key, false, cx).is_none()
                    && !key.modifiers.control
                    && !key.modifiers.alt
                {
                    if let Some(ch) = &key.key_char {
                        self.palette_query.commit(text, None, ch, false);
                    }
                }
            }
        }
        cx.stop_propagation();
        cx.notify();
    }
    // A pane's Find editor does not block sidebar navigation. Share this
    // admission rule with host sections and priority group headers.
    pub(super) fn accepts_session_header(&self) -> bool {
        self.prefs.sidebar_visible && self.prefs.tab_style.is_sidebar()
            && matches!(self.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
            && self.close_prompt.is_none() && self.paste_prompt.is_none()
            && self.path_panel.is_none() && !self.tab_drag.pressed()
    }

    pub(super) fn reconcile_session_press(&mut self) {
        if self.session_headers.press.as_ref().is_some_and(|p| !p.valid(self)) {
            self.session_headers.reset();
        }
    }

    fn press_session(
        &mut self,
        id: Uuid,
        e: &MouseDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        if e.modifiers.control {
            self.open_session_menu(id, e, w, cx);
            return;
        }
        if !self.accepts_session_header() {
            return;
        }
        let Some(frame) = self.close_anchors.frame(id) else {
            return;
        };
        let target = hit(frame, e.position);
        let owner = self
            .sessions
            .iter()
            .find(|s| s.id == id)
            .and_then(|s| s.remote_host_id);
        let filtering = self.filtering_sessions();
        let original = if target != Hit::Name || filtering || !can_lift(frame, e.position, e.modifiers) {
            vec![]
        } else {
            self.sessions
                .iter()
                .filter(|s| self.remote_hosts.is_empty() || s.remote_host_id == owner)
                .filter_map(|s| {
                    let r = self.session_headers.groups.frame(s.id)?;
                    Some(Slot {
                        id: s.id,
                        y: r.top().into(),
                        h: r.size.height.into(),
                    })
                })
                .collect()
        };
        #[cfg(windows)]
        let capture = crate::app_icon::native::hwnd(w).map(|hwnd| {
            let live = std::rc::Rc::new(std::cell::Cell::new(true));
            let cancelled = crate::chrome::capture_drag(hwnd, &live);
            cx.spawn_in(w, async move |owner, cx| {
                if cancelled.await.is_ok() {
                    let _ = owner.update_in(cx, |v, _, cx| {
                        if v.session_headers.press.as_ref().is_some_and(Press::lost_capture) {
                            v.session_headers.reset();
                            cx.notify();
                        }
                    });
                }
            }).detach();
            live
        });
        self.session_headers.press = Some(Press {
            #[cfg(windows)]
            capture,
            id,
            hit: target,
            width: self.prefs.sidebar_width,
            filtering,
            origin: e.position,
            last: e.position,
            original,
            order: vec![],
            lift: None,
            lean: Default::default(),
            scroll: self.session_headers.scroll.offset().y.into(),
            tick: Instant::now(),
        });
        self.session_headers.hover = Some(id);
        self.session_headers.hot = Some(target);
        cx.notify();
    }
    pub(super) fn release_session(
        &mut self,
        point: Point<Pixels>,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(p) = self.session_headers.press.take() else {
            return;
        };
        if !p.valid(self) {
            self.session_headers.reset();
            cx.notify();
            return;
        }
        if p.lift.is_some() {
            if self.session_headers.motion != Motion::Off && self.session_headers.angle.abs() > 0.01
            {
                self.session_headers.landing = Some(drag::Landing {
                    id: p.id,
                    start: Instant::now(),
                    angle: self.session_headers.angle,
                });
            }
            let mut ids: Vec<_> = self.sessions.iter().map(|s| s.id).collect();
            if p.order.iter().all(|id| ids.contains(id)) {
                replace_slots(&mut ids, &p.order);
                self.reorder_sessions(ids);
            }
            cx.notify();
            return;
        }
        // The sidebar may have scrolled, switched side or changed width
        // under the pointer. Never dispatch to the old screen rectangle.
        cx.notify();
        if !self
            .close_anchors
            .frame(p.id)
            .is_some_and(|frame| same_target(frame, point, p.hit))
        {
            return;
        }
        self.filter_focused = false;
        self.focus_handle.focus(w);
        if p.hit == Hit::Plus {
            self.new_session_tab(p.id, cx);
        } else {
            let filtered = !self.filter_query.trim().is_empty();
            if filtered {
                self.clear_filter();
                self.footer.dismiss();
            }
            if let Some(s) = self.sessions.iter_mut().find(|s| s.id == p.id) {
                s.collapsed = filtered || !s.collapsed;
            }
        }
    }
    pub(super) fn session_header(
        &self,
        s: &SessionModel,
        collapsed: bool,
        progress: f32,
        tilt: Tilt,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let t = self.theme();
        let id = s.id;
        let name = match &self.overlay {
            ActiveOverlay::InlineSession { id: sid, text } if *sid == id => Some(text),
            _ => None,
        };
        let show = name.is_none()
            && self.session_headers.hover == Some(id)
            && self.window_active
            && !self.session_headers.moving()
            && self.accepts_session_header();
        let ink = t.fg_alpha(0.5);
        let host = s
            .remote_host_name
            .as_deref()
            .filter(|name| self.remote_hosts.is_empty() && !name.is_empty());
        let inset = if self.prefs.pane_style == PaneStyle::Compact {
            20.
        } else {
            22.
        };
        let row = div()
            .id(SharedString::from(format!("sess-hdr-{id}")))
            .relative()
            .child(self.close_anchors.measure(id))
            .left(px(tilt.dx(10.5)))
            .h(px(HEADER))
            // The sidebar divider is drawn inside its width on Windows.
            .w(px(self.prefs.sidebar_width))
            .flex_shrink_0()
            .flex()
            .items_center()
            .pl(px(inset))
            .pr(px(14.))
            .on_mouse_move(cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
                if v.session_headers.moving() || v.tab_drag.pressed() {
                    return;
                }
                let target = v.close_anchors.frame(id).map(|r| hit(r, e.position));
                if v.session_headers.hover != Some(id) || v.session_headers.hot != target {
                    v.session_headers.hover = Some(id);
                    v.session_headers.hot = target;
                    cx.notify();
                }
            }))
            .when(
                !self.tab_drag.pressed() && !self.session_headers.moving(),
                |d| {
                    d.child(pane_header::hover_region(
                        self.session_headers.hover == Some(id),
                        cx.listener(move |v, over: &bool, w, cx| {
                            if *over {
                                v.session_headers.hover = Some(id);
                                v.session_headers.hot = v
                                    .close_anchors
                                    .frame(id)
                                    .map(|r| hit(r, w.mouse_position()));
                            } else if v.session_headers.hover == Some(id) {
                                v.session_headers.hover = None;
                                v.session_headers.hot = None;
                            }
                            cx.notify();
                        }),
                    ))
                },
            );
        if let Some(text) = name {
            return row.child(
                div()
                    .id("inline-session-name")
                    .flex_1()
                    .min_w_0()
                    .relative()
                    .bottom(px(2.))
                    .h(px(18.))
                    .mr(px(46.))
                    .cursor_text()
                    .font_weight(FontWeight::MEDIUM)
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, e, _, cx| {
                            if let ActiveOverlay::InlineSession { text, .. } = &mut v.overlay {
                                v.palette_query.commit_composition(text);
                                v.palette_query.down(text, e);
                                cx.stop_propagation();
                                cx.notify();
                            }
                        }),
                    )
                    .on_mouse_down_out(cx.listener(|v, e: &MouseDownEvent, _, cx| {
                        if !v.palette_query.in_session_name(e.position) {
                            v.complete_session_name(true);
                            cx.notify();
                        }
                    }))
                    .child(self.palette_query.session_name_field(
                        text,
                        self.tr("Session name"),
                        self.window_active,
                        t,
                    )),
            );
        }
        let control = |plus: bool| {
            let target = if plus { Hit::Plus } else { Hit::Chevron };
            let hot = self.session_headers.hot == Some(target);
            let held = hot
                && self
                    .session_headers
                    .press
                    .as_ref()
                    .is_some_and(|p| p.id == id && p.hit == target);
            let tip = self.tr(if plus {
                "New Tab"
            } else if collapsed {
                "Expand Session"
            } else {
                "Collapse Session"
            });
            div()
                .id((
                    if plus {
                        "session-tab"
                    } else {
                        "session-chevron"
                    },
                    id.as_u128() as u64,
                ))
                .size(px(22.))
                .flex_shrink_0()
                .flex()
                .items_center()
                .justify_center()
                .when(show, |d| {
                    let target = if plus {
                        ChromeControl::Command(id, AppCommand::NewTab)
                    } else {
                        ChromeControl::SessionFold(id)
                    };
                    d.child(self.tips.anchor(target, tip, String::new()))
                })
                .child(glyph(
                    plus,
                    progress,
                    if held {
                        t.fg_alpha(0.5)
                    } else if hot {
                        t.foreground
                    } else {
                        ink
                    },
                ))
        };
        row.on_mouse_down(
            MouseButton::Right,
            cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                cx.stop_propagation();
                v.open_session_menu(id, e, w, cx);
            }),
        )
        .on_mouse_down(
            MouseButton::Left,
            cx.listener(move |v, e, w, cx| v.press_session(id, e, w, cx)),
        )
        .child(
            div()
                .relative()
                .bottom(px(2.5))
                .flex()
                .items_center()
                .gap(px(4.))
                .flex_1()
                .min_w_0()
                .font_weight(FontWeight::MEDIUM)
                .when(host.is_some(), |d| {
                    d.child(
                        div()
                            .w(px(12.))
                            .relative()
                            .top(px(tilt.dy(inset + 6.)))
                            .flex_shrink_0()
                            .flex()
                            .items_center()
                            .justify_center()
                            .child(pane_symbol("globe", t.fg_alpha(0.42))),
                    )
                })
                .child(
                    div()
                        .min_w_0()
                        .when(caption::latin(&s.name), |d| {
                            d.font_family(caption::LATIN_FACE)
                        })
                        .text_size(px(caption::label_size(&s.name, 11.)))
                        .text_color(ink)
                        .truncate()
                        .relative()
                        .child(self.close_controls.measure(id))
                        .when(tilt.active(), |d| d.h(px(26.)))
                        .child(div().invisible().whitespace_nowrap().child(s.name.clone()))
                        .child(div().absolute().inset_0().child(tab_attention::group_label(
                            s.name.clone(),
                            11.,
                            tilt,
                            inset + if host.is_some() { 16. } else { 0. },
                            ink,
                        ))),
                )
                .when_some(host, |d, name| {
                    d.child(
                        div()
                            .min_w_0()
                            .px(px(5.))
                            .py(px(1.))
                            .rounded_full()
                            .bg(t.fg_alpha(0.06))
                            .when(caption::latin(name), |d| d.font_family(caption::LATIN_FACE))
                            .text_size(px(caption::label_size(name, 9.5)))
                            .child(
                                div()
                                    .relative()
                                    .truncate()
                                    .child(
                                        div()
                                            .invisible()
                                            .whitespace_nowrap()
                                            .child(name.to_owned()),
                                    )
                                    .child(div().absolute().inset_0().child(
                                        tab_attention::group_label(
                                            name.to_owned(),
                                            9.5,
                                            Default::default(),
                                            0.,
                                            t.fg_alpha(0.45),
                                        ),
                                    )),
                            ),
                    )
                }),
        )
        .child(
            div()
                .relative()
                .bottom(px(2.5))
                .flex()
                .gap(px(2.))
                .flex_shrink_0()
                .w(px(46.))
                .when(show, |d| d.child(control(true)).child(control(false))),
        )
    }
}

pub(super) fn glyph(plus: bool, reveal: f32, ink: Hsla) -> impl IntoElement {
    scaled_glyph(plus, reveal, ink, 1.)
}

pub(super) fn disclosure(reveal: f32, ink: Hsla, scale: f32) -> impl IntoElement {
    scaled_glyph(false, reveal, ink, scale)
}

fn scaled_glyph(plus: bool, reveal: f32, ink: Hsla, scale: f32) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |r, _, w, _| {
            let center = r.center();
            let mut path = gpui::PathBuilder::stroke(px(if plus { 1.1 } else { 1.55 }));
            let point = |x: f32, y: f32| center + gpui::point(px(x * scale), px(y * scale));
            if plus {
                for i in 0..=40 {
                    let theta = i as f32 * std::f32::consts::TAU / 40.;
                    let p = point(theta.cos() * 5.9, theta.sin() * 5.9);
                    if i == 0 {
                        path.move_to(p)
                    } else {
                        path.line_to(p)
                    }
                }
                path.close();
                path.move_to(point(-3.3, 0.));
                path.line_to(point(3.3, 0.));
                path.move_to(point(0., -3.3));
                path.line_to(point(0., 3.3));
            } else {
                let (s, c) = (std::f32::consts::FRAC_PI_2 * reveal).sin_cos();
                let rot = |x: f32, y: f32| point(x * c - y * s, y * c + x * s);
                path.move_to(rot(-2.2, -4.1));
                path.line_to(rot(2., 0.));
                path.line_to(rot(-2.2, 4.1));
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink);
            }
        },
    )
    .size(px(16.))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn button_edges_match_the_raised_controls_and_ignore_the_lower_padding() {
        for left in [0., 1040.] {
            let frame = Bounds::new(
                gpui::point(px(left), px(49.)),
                gpui::size(px(240.), px(26.)),
            );
            let at = |x, y| gpui::point(px(left + x), px(y));
            for (x, expected) in [
                (179.9, Hit::Name),
                (180., Hit::Plus),
                (201.9, Hit::Plus),
                (202., Hit::Name),
                (204., Hit::Chevron),
                (225.9, Hit::Chevron),
                (226., Hit::Name),
            ] {
                assert_eq!(hit(frame, at(x, 59.5)), expected);
                assert_eq!(hit(frame, at(x, 70.5)), Hit::Name);
            }
            assert!(!same_target(frame, at(215., 60.), Hit::Plus));
            assert!(!same_target(frame, at(191., 80.), Hit::Name));
        }
    }

    #[test]
    fn only_an_unmodified_name_press_lifts_a_group() {
        for left in [0., 1040.] {
            let frame = Bounds::new(gpui::point(px(left), px(49.)), gpui::size(px(240.), px(26.)));
            let at = |x, y| gpui::point(px(left + x), px(y));
            assert!(can_lift(frame, at(179.75, 60.), Default::default()));
            for x in [180., 191., 203., 215., 235.] {
                for y in [60., 73.] {
                    assert!(!can_lift(frame, at(x, y), Default::default()));
                }
            }
            for mods in [
                gpui::Modifiers { shift: true, ..Default::default() },
                gpui::Modifiers { control: true, ..Default::default() },
                gpui::Modifiers { alt: true, ..Default::default() },
                gpui::Modifiers { platform: true, ..Default::default() },
            ] {
                assert!(!can_lift(frame, at(50., 60.), mods));
            }
            assert!(!same_target(frame, at(240., 60.), Hit::Name));
            assert!(!same_target(frame, at(60., 75.), Hit::Name));
        }
    }

    #[test]
    fn a_second_click_reverses_from_the_displayed_rows() {
        for motion in [Motion::Natural, Motion::Snappy] {
            let start = Instant::now();
            let mut fold = Fold::settled(false, start);
            fold.retarget(true, motion, start);
            let midway = start + Duration::from_millis(75);
            let before = fold.sample(midway);
            // At half time SwiftUI easeOut has traversed about 68.5%.
            assert!((before.alpha - 0.315).abs() < 0.002);
            fold.retarget(false, motion, midway);
            let after = fold.sample(midway);
            assert_eq!(before.height, after.height);
            assert_eq!(before.alpha, after.alpha);
            assert_eq!(before.offset, after.offset);
            let back = fold.sample(midway + Duration::from_millis(50));
            assert!(back.height > after.height && back.alpha > after.alpha && back.offset > after.offset);
            fold.retarget(false, Motion::Off, midway + Duration::from_millis(50));
            let settled = fold.sample(midway + Duration::from_millis(50));
            assert_eq!((settled.height, settled.alpha, settled.offset), (1., 1., 0.));
        }
    }

    #[test]
    fn collapse_and_expand_use_different_distances() {
        let start = Instant::now();
        let mut fold = Fold {
            from: Frame::settled(false),
            collapsed: true,
            start,
            motion: Motion::Snappy,
        };
        let mid = fold.sample(start + Duration::from_millis(80));
        assert!(mid.alpha < mid.height && mid.height < 1. && mid.offset < 0. && mid.offset > -6.);
        assert_eq!(fold.sample(start + Duration::from_millis(150)).alpha, 0.);
        fold.from = Frame {
            offset: -14.,
            ..Frame::settled(true)
        };
        fold.collapsed = false;
        assert_eq!(fold.sample(start).offset, -14.);
        let mid = fold.sample(start + Duration::from_millis(80));
        assert!(mid.alpha > mid.height && mid.offset < 0.);
        fold.motion = Motion::Off;
        assert_eq!(fold.sample(start).height, 1.);
    }
    #[test]
    fn host_drag_keeps_the_other_machines_in_their_original_slots() {
        let mut sessions = [1, 2, 3, 4, 5];
        replace_slots(&mut sessions, &[5, 1, 3]);
        assert_eq!(sessions, [5, 2, 1, 4, 3]);
        replace_slots(&mut sessions, &[4, 2]);
        assert_eq!(sessions, [5, 4, 1, 2, 3]);
    }
    #[test]
    fn reorder_uses_the_leading_edge_and_variable_heights() {
        let [a, b, c] = [1, 2, 3].map(Uuid::from_u128);
        let slots = [
            Slot {
                id: a,
                y: 50.,
                h: 58.,
            },
            Slot {
                id: b,
                y: 114.,
                h: 90.,
            },
            Slot {
                id: c,
                y: 210.,
                h: 26.,
            },
        ];
        assert_eq!(position(&slots, a, 51.), (vec![a, b, c], 51.));
        assert_eq!(position(&slots, a, 52.), (vec![b, a, c], -44.));
        assert_eq!(position(&slots, c, -51.), (vec![a, c, b], 45.));
        assert_eq!([speed(10.), speed(20.), speed(120.)], [0., 190., 1500.]);
    }
    #[test]
    fn release_preserves_the_last_drag_position_then_settles() {
        let started = Instant::now();
        let mut slide = Slide {
            slot: 64.,
            from: -24.,
            started,
            held: true,
        };
        assert_eq!(
            slide.offset(started + Duration::from_secs(1), Motion::Natural),
            -24.
        );
        slide.held = false;
        assert_eq!(slide.offset(started, Motion::Snappy), -24.);
        assert_eq!(slide.offset(started, Motion::Off), 0.);
        assert_eq!(
            slide.offset(started + Duration::from_millis(560), Motion::Natural),
            0.
        );
    }
    #[test]
    fn rename_checks_unicode_scalars() {
        assert_eq!(session_label("  项目 🦀 "), Some("项目 🦀"));
        assert_eq!(session_label("  "), Some("Session"));
        assert!(session_label("a\nb").is_none());
        assert!(session_label("a\u{2028}b").is_none());
        assert!(session_label("a\u{2029}b").is_none());
        assert!(session_label(&"🦀".repeat(128)).is_some());
        assert!(session_label(&"中".repeat(129)).is_none());
    }
}
