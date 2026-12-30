//! Live drag of a whole Agents session. Slot geometry is captured before
//! translating anything, so a moving neighbour never changes its own hit test.
use super::*;
use gpui::point;

const LIFT: f32 = 5.;
const SETTLE: f32 = 0.22;
type P = Point<Pixels>;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Slot {
    id: Uuid,
    top: f32,
    height: f32,
}

struct Grip {
    host: Option<Uuid>,
    window: WindowHandle<FugueWorkspace>,
    slots: Vec<Slot>,
    source: usize,
    dest: usize,
    origin: P,
    dy: Option<f32>,
}

fn destination(slots: &[Slot], source: usize, dy: f32) -> usize {
    let dragged = slots[source];
    let top = dragged.top + dy;
    slots
        .iter()
        .enumerate()
        .filter(|(i, s)| {
            let mid = s.top + s.height / 2.;
            if *i < source {
                top > mid
            } else {
                *i > source && top + dragged.height > mid
            }
        })
        .count()
}

// Keep gaps occupied by unrelated rows (e.g. drafts) in their original slots.
fn layout(slots: &[Slot], source: usize, dest: usize) -> Vec<Slot> {
    let mut reordered = slots.to_vec();
    let moved = reordered.remove(source);
    reordered.insert(dest, moved);
    let mut y = slots[0].top;
    for (i, slot) in reordered.iter_mut().enumerate() {
        if i > 0 {
            y += slots[i].top - slots[i - 1].top - slots[i - 1].height;
        }
        slot.top = y;
        y += slot.height;
    }
    reordered
}

struct Shift {
    start: Instant,
    from: f32,
    to: f32,
}
impl Shift {
    fn value(&self, now: Instant) -> f32 {
        let t = now.saturating_duration_since(self.start).as_secs_f32();
        if t >= SETTLE {
            self.to
        } else {
            self.from + (self.to - self.from) * Motion::Snappy.progress(t, false)
        }
    }
}

#[derive(Default)]
pub(super) struct State {
    grip: Option<Grip>,
    returning: Option<(Section, Instant)>,
    shifts: HashMap<Section, Shift>,
    suppress_click: bool,
}

impl State {
    pub(super) fn click(&self) -> bool {
        !self.suppress_click
    }
    fn live(&self) -> bool {
        self.grip.as_ref().is_some_and(|g| g.dy.is_some())
    }
    pub(super) fn lifted(&self) -> Option<Section> {
        if let Some(g) = &self.grip {
            g.dy.map(|_| Section::Session(g.host, g.slots[g.source].id))
        } else {
            self.returning.map(|(id, _)| id)
        }
    }
    pub(super) fn offset(&self, id: Section, now: Instant) -> f32 {
        if let Some(g) = &self.grip {
            if id == Section::Session(g.host, g.slots[g.source].id) {
                return g.dy.unwrap_or_default();
            }
        }
        self.shifts.get(&id).map_or(0., |s| s.value(now))
    }
    pub(super) fn tick(&mut self, now: Instant, animate: bool, w: &mut Window) {
        if self.returning.is_some_and(|(_, start)| {
            !animate || now.saturating_duration_since(start).as_secs_f32() >= SETTLE
        }) {
            self.returning = None;
            self.shifts.clear();
        }
        let mut moving = self.returning.is_some();
        for shift in self.shifts.values_mut() {
            if !animate || now.saturating_duration_since(shift.start).as_secs_f32() >= SETTLE {
                shift.from = shift.to;
            }
            moving |= shift.from != shift.to;
        }
        if moving {
            w.request_animation_frame();
        }
    }
    fn retarget(&mut self, g: &Grip, now: Instant, animate: bool) {
        for slot in layout(&g.slots, g.source, g.dest) {
            let old = g.slots.iter().find(|s| s.id == slot.id).unwrap();
            if old.id == g.slots[g.source].id {
                continue;
            }
            let id = Section::Session(g.host, slot.id);
            let to = slot.top - old.top;
            if self.shifts.get(&id).map_or(0., |s| s.to) == to {
                continue;
            }
            let from = if animate { self.offset(id, now) } else { to };
            self.shifts.insert(
                id,
                Shift {
                    from,
                    to,
                    start: now,
                },
            );
        }
    }
    fn settle(&mut self, g: Grip, committed: bool, now: Instant, animate: bool) {
        let Some(dy) = g.dy else { return };
        self.suppress_click = true;
        if !animate {
            self.shifts.clear();
            self.returning = None;
            return;
        }
        let source = g.slots[g.source].id;
        self.returning = Some((Section::Session(g.host, source), now));
        let dest = if committed { g.dest } else { g.source };
        // After an optimistic reorder, the list already has the new order.
        // Rebase the last painted positions into that layout exactly once.
        for slot in layout(&g.slots, g.source, dest) {
            let old = g.slots.iter().find(|s| s.id == slot.id).unwrap();
            let id = Section::Session(g.host, slot.id);
            let offset = if slot.id == source {
                dy
            } else {
                self.offset(id, now)
            };
            let from = old.top + offset - slot.top;
            self.shifts.insert(
                id,
                Shift {
                    start: now,
                    from,
                    to: 0.,
                },
            );
        }
    }
}

impl Agents {
    fn session_slots(
        &self,
        host: Option<Uuid>,
        owner: WindowHandle<FugueWorkspace>,
    ) -> Option<Vec<Slot>> {
        if !self.can_drag_tabs()
            || self.side.menu.is_some()
            || self.side.rename.is_some()
            || self.side.motion.contains_key(&Section::Host(host))
        {
            return None;
        }
        let mut slots = Vec::new();
        for (section, rows, top) in self.visible_groups(true) {
            let Section::Session(h, id) = section else {
                continue;
            };
            if h != host {
                continue;
            }
            let Some(row) = rows
                .iter()
                .map(|i| &self.rows[*i])
                .find(|r| !self.pending.contains(r.key))
            else {
                continue;
            };
            if row.window.window_id() != owner.window_id()
                || self.side.motion.contains_key(&section)
            {
                return None;
            }
            let height =
                HEAD + self.side.height() * rows.len() as f32 * self.side.frame(section).height;
            slots.push(Slot { id, top, height });
        }
        (slots.len() > 1).then_some(slots)
    }
    pub(super) fn press_session(&mut self, section: Section, pos: P) {
        self.side.sessions = State::default();
        let Section::Session(host, id) = section else {
            return;
        };
        let Some(window) = self.drag_window(section) else {
            return;
        };
        let Some(slots) = self.session_slots(host, window) else {
            return;
        };
        let Some(source) = slots.iter().position(|s| s.id == id) else {
            return;
        };
        self.side.sessions.grip = Some(Grip {
            host,
            window,
            slots,
            source,
            dest: source,
            origin: pos,
            dy: None,
        });
    }
    pub(in crate::workspace_view::deck) fn update_session_drag(
        &mut self,
        pos: P,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(mut g) = self.side.sessions.grip.take() else {
            return false;
        };
        let dy = f32::from(pos.y - g.origin.y);
        if g.dy.is_none() && f32::from(pos.x - g.origin.x).hypot(dy) < LIFT {
            self.side.sessions.grip = Some(g);
            return false;
        }
        self.side.sessions.suppress_click = true;
        if self.session_slots(g.host, g.window).as_ref() != Some(&g.slots) {
            self.side.sessions.shifts.clear();
            cx.notify();
            return true;
        }
        g.dy = Some(dy);
        let dest = destination(&g.slots, g.source, dy);
        if dest != g.dest {
            g.dest = dest;
            self.side
                .sessions
                .retarget(&g, self.side.now(), self.side.animate);
        }
        self.side.sessions.grip = Some(g);
        cx.notify();
        true
    }
    pub(in crate::workspace_view::deck) fn cancel_session_drag(
        &mut self,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(g) = self.side.sessions.grip.take() else {
            return false;
        };
        if g.dy.is_none() {
            return false;
        }
        self.side
            .sessions
            .settle(g, false, self.side.now(), self.side.animate);
        cx.notify();
        true
    }
    pub(in crate::workspace_view::deck) fn finish_session_drag(
        &mut self,
        pos: P,
        cx: &mut Context<Self>,
    ) -> bool {
        let consumed = self.update_session_drag(pos, cx);
        let Some(g) = self.side.sessions.grip.take() else {
            return consumed;
        };
        if g.dy.is_none() {
            return false;
        }
        let committed = g.source != g.dest
            && g.window
                .update(cx, |owner, _, cx| {
                    let old = g.slots.iter().map(|s| s.id).collect::<Vec<_>>();
                    if !owner.reorder_deck_session(g.host, &old, g.source, g.dest) {
                        return false;
                    }
                    cx.notify();
                    true
                })
                .unwrap_or(false);
        self.side
            .sessions
            .settle(g, committed, self.side.now(), self.side.animate);
        if committed {
            self.sync(cx);
        }
        cx.notify();
        true
    }
    pub(super) fn reconcile_session_drag(&mut self) {
        if self
            .side
            .sessions
            .grip
            .as_ref()
            .is_some_and(|g| self.session_slots(g.host, g.window).as_ref() != Some(&g.slots))
        {
            self.side.sessions = State {
                suppress_click: true,
                ..State::default()
            };
        }
    }
    pub(in crate::workspace_view::deck) fn session_drag_capture(
        &self,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        self.side.sessions.live().then(|| {
            div()
                .absolute()
                .inset_0()
                .occlude()
                .cursor(gpui::CursorStyle::ClosedHand)
                .on_mouse_move(cx.listener(|v, e: &MouseMoveEvent, _, cx| {
                    if e.pressed_button == Some(MouseButton::Left) {
                        v.update_session_drag(e.position, cx);
                    } else {
                        v.cancel_session_drag(cx);
                    }
                    cx.stop_propagation();
                }))
                .on_mouse_up(
                    MouseButton::Left,
                    cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
                        v.finish_session_drag(e.position, cx);
                        cx.stop_propagation();
                    }),
                )
                .into_any_element()
        })
    }
}

pub(super) fn card(group: gpui::Div, y: f32, width: f32, p: Palette) -> gpui::AnyElement {
    let dark = p.canvas.l < 0.5;
    let plate = div()
        .absolute()
        .inset_0()
        .rounded(px(16.))
        .bg(p.raised())
        .border(px(0.5))
        .border_color(hsla(0., 0., 1., if dark { 0.12 } else { 0.7 }))
        .shadow(vec![gpui::BoxShadow {
            color: hsla(0., 0., 0., if dark { 0.4 } else { 0.16 }),
            offset: point(px(0.), px(2.)),
            blur_radius: px(8.),
            spread_radius: px(0.),
        }])
        .child(
            div()
                .size_full()
                .rounded(px(16.))
                .bg(hsla(0., 0., 0.5, 0.05)),
        );
    transition::layer(
        div()
            .absolute()
            .left(px(6.))
            .top(px(y))
            .w(px(width - 12.))
            .px(px(3.))
            .child(plate)
            .child(group.relative()),
        false,
    )
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn session_drag_probe(&self) -> Option<(usize, usize)> {
        self.side
            .sessions
            .grip
            .as_ref()
            .and_then(|g| g.dy.map(|_| (g.source, g.dest)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn slots() -> [Slot; 3] {
        [
            Slot {
                id: Uuid::new_v4(),
                top: 0.,
                height: 154.,
            },
            Slot {
                id: Uuid::new_v4(),
                top: 160.,
                height: 90.,
            },
            Slot {
                id: Uuid::new_v4(),
                top: 256.,
                height: HEAD,
            },
        ]
    }

    #[test]
    fn moving_edges_cross_exact_midpoints_in_both_directions() {
        let s = slots();
        assert_eq!(destination(&s, 0, 51.), 0);
        assert_eq!(destination(&s, 0, 51.1), 1);
        assert_eq!(destination(&s, 0, 115.1), 2);
        assert_eq!(destination(&s, 2, -50.9), 2);
        assert_eq!(destination(&s, 2, -51.), 1);
        assert_eq!(destination(&s, 2, -180.), 0);
        assert_eq!(destination(&s, 1, 0.), 1);
    }
    #[test]
    fn collapsed_groups_keep_their_height_and_drafts_keep_their_gap() {
        let mut s = slots();
        s[2].top += 40.;
        let next = layout(&s, 0, 2);
        assert_eq!(next[0].id, s[1].id);
        assert_eq!(next[1].id, s[2].id);
        assert_eq!(next[1].top, 96.);
        assert_eq!(next[2].top, 168.);
        assert_eq!(layout(&next, 2, 0), s);
    }
    #[test]
    fn interrupted_motion_starts_at_the_visible_position_and_settles_exactly() {
        let start = Instant::now();
        let middle = start + Duration::from_millis(60);
        let rise = Shift {
            start,
            from: 0.,
            to: -160.,
        };
        let back = Shift {
            start: middle,
            from: rise.value(middle),
            to: 0.,
        };
        assert_eq!(rise.value(middle), back.value(middle));
        assert!((-85. ..-75.).contains(&back.from));
        assert_eq!(back.value(middle + Duration::from_millis(220)), 0.);
    }
}
