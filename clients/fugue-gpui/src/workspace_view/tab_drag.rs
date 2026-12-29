//! TabReorderController and sidebar drop targets. The source order stays
//! immutable until mouse-up. Slot geometry is captured before rows animate.
pub(super) mod peer;
mod scroll;
use super::*;
pub(super) use scroll::fade;
use std::time::Instant;
type P = gpui::Point<Pixels>;

#[derive(Debug, PartialEq, Eq, Copy, Clone)]
enum Target {
    Session(Uuid, usize),
    New,
    Detached,
    Slot(usize),
    Invalid,
}

pub(super) fn slot(centers: &[f32], mut index: usize, center: f32) -> usize {
    while index + 1 < centers.len() && center > (centers[index] + centers[index + 1]) * 0.5 {
        index += 1;
    }
    while index > 0 && center < (centers[index] + centers[index - 1]) * 0.5 {
        index -= 1;
    }
    index
}

pub(super) fn resistance(delta: f32, vertical: bool) -> f32 {
    let d = delta.abs();
    delta.signum()
        * if vertical {
            d.min(d * 0.27 + 8.25)
        } else {
            d.powf(0.7)
        }
}

struct Track {
    session: Uuid,
    tab: Uuid,
    vertical: bool,
    order: super::tab_input::Order,
    invalidated: bool,
    centers: Vec<f32>,
    from: usize,
    start: P,
    origin: P,
    pointer: P,
    scroll: f32,
    scrolled: f32,
    tick: Instant,
    lifted: bool,
    target: Target,
    since: Instant,
}

// NSRect.contains excludes the trailing edge. GPUI includes both ends,
// which would give the final pixel of the toolbar two different owners.
pub(super) fn inside_strip(bounds: gpui::Bounds<Pixels>, p: P) -> bool {
    p.x >= bounds.left() && p.x < bounds.right()
        && p.y >= bounds.top() && p.y < bounds.bottom()
}

impl FugueWorkspace {
    // The scroll handle measures the capsules and may be narrower than
    // their viewport. A drag can reorder all the way to its empty end.
    pub(super) fn above_strip_bounds(&self) -> gpui::Bounds<Pixels> {
        self.pane_drag.cards.frame(self.active_session)
            .unwrap_or_else(|| self.tab_drag.top.bounds())
    }
}

fn inside_group(group: gpui::Bounds<Pixels>, point: P) -> bool {
    // Each group owns half of the six-point gap to its neighbours.
    point.x >= group.left() && point.x < group.right()
        && point.y >= group.top() - px(3.) && point.y < group.bottom() + px(3.)
}

// NativeTabStrip detaches TabReorderInput for the entire filtered
// branch, even when every tab happens to match the query.
fn reorder_available(sidebar: bool, visible: bool, filtered: bool, expanded: bool) -> bool {
    !sidebar || (visible && !filtered && expanded)
}

fn accepts_strip(view: &FugueWorkspace) -> bool {
    view.header_layout_current()
        && !view.destination_blocked()
        && view.workspace_host.is_none()
        && !view.panel_open()
        && matches!(view.overlay, ActiveOverlay::None | ActiveOverlay::Find { .. })
        && reorder_available(
            view.prefs.tab_style.is_sidebar(),
            view.prefs.sidebar_visible,
            view.filtering_sessions(),
            view.sessions.iter().any(|s| !s.collapsed),
        )
}

fn source_visible(view: &FugueWorkspace) -> bool {
    !view.prefs.tab_style.is_sidebar() || view.active_session().is_some_and(|s| {
        !s.collapsed && (view.remote_hosts.is_empty() || !view.host_sections.closed(s.remote_host_id))
    })
}

impl Track {
    fn correction(&self) -> P {
        if matches!(self.target, Target::Session(..) | Target::New) {
            return P::default();
        }
        let delta = self.pointer - self.start;
        let d = f32::from(if self.vertical { delta.x } else { delta.y });
        let offset = px(resistance(d, self.vertical) - d);
        if self.vertical {
            gpui::point(offset, px(0.))
        } else {
            gpui::point(px(0.), offset)
        }
    }

    fn valid(&self, view: &FugueWorkspace) -> bool {
        !self.invalidated
            && self.vertical == view.prefs.tab_style.is_sidebar()
            && view.active_session == self.session
            && accepts_strip(view)
            && source_visible(view)
            && self.order.matches_sessions(view.sessions.iter().map(|s| s.id))
            && self.source_unchanged(view)
    }

    fn source_unchanged(&self, view: &FugueWorkspace) -> bool {
        view.sessions.iter().find(|s| s.id == self.session)
            .is_some_and(|s| s.tabs.iter().map(|t| t.id).eq(self.order.tabs.iter().copied()))
    }
    fn sidebar_target(
        &self, view: &FugueWorkspace, point: P, src: &SessionModel, independent: bool,
    ) -> Option<Target> {
        let viewport = view.session_headers.scroll.bounds();
        if inside_strip(viewport, point) && !view.filtering_sessions() {
            let y = f32::from(point.y);
            let mut last = f32::NEG_INFINITY;
            for s in &view.sessions {
                let Some(group) = view.session_headers.groups.frame(s.id) else {
                    continue;
                };
                last = last.max(f32::from(group.bottom()));
                if !inside_group(group, point) {
                    continue;
                }
                if s.id == self.session {
                    break;
                }
                if !host_palette::compatible(src, s) {
                    return Some(Target::Invalid);
                }
                let rows = s
                    .tabs
                    .iter()
                    .filter_map(|t| view.close_anchors.frame(t.id))
                    .collect::<Vec<_>>();
                let index = if s.collapsed || rows.len() != s.tabs.len() {
                    s.tabs.len()
                } else {
                    rows.iter().filter(|r| r.center().y < point.y).count()
                };
                return Some(Target::Session(s.id, index));
            }
            if last.is_finite() && y > last + 3. && (independent || self.order.tabs.len() > 1) {
                return Some(Target::New);
            }
        }
        None
    }
    fn resolve(&self, view: &FugueWorkspace, cx: &Context<FugueWorkspace>) -> (Target, Option<peer::Delivery>) {
        match peer::locate(view, self, cx) {
            peer::Hit::Strip(delivery) => (delivery.target, Some(delivery)),
            peer::Hit::Local => (self.destination(view, true), None),
            // Only an actual insertion slot holds the preview in capsule form.
            // A peer's terminal occludes the source sidebar but still permits
            // lifting the tab out of the source strip.
            peer::Hit::Covered => (self.destination(view, false), None),
        }
    }

    fn destination(&self, view: &FugueWorkspace, source_visible: bool) -> Target {
        let delta = self.pointer - self.start;
        let mut along = f32::from(delta.x) + self.scrolled;
        let mut across = f32::from(delta.y);
        let outside = if self.vertical {
            let viewport = view.session_headers.scroll.bounds();
            along = across + self.scrolled;
            across = delta.x.into();
            // Another group always takes priority over a tear-off preview.
            if source_visible {
                let Some(src) = view.active_session() else { return Target::Invalid };
                if let Some(target) = self.sidebar_target(view, self.pointer, src, false) {
                    return target;
                }
            }
            self.pointer.y < viewport.top() || self.pointer.y >= viewport.bottom()
        } else {
            let viewport = view.above_strip_bounds();
            self.pointer.x < viewport.left() || self.pointer.x >= viewport.right()
        };
        let center = self.centers[self.from] + along;
        let beyond = if self.vertical {
            (self.centers[0] - center)
                .max(center - self.centers[self.centers.len() - 1])
                .max(0.)
        } else {
            0.
        };
        if outside || mirrors::detaches(self.vertical, across.hypot(beyond)) {
            return if view.can_mirror_tabs() || view.can_present_tab(self.tab) {
                Target::Detached
            } else {
                Target::Invalid
            };
        }
        let current = if let Target::Slot(n) = self.target {
            n
        } else {
            self.from
        };
        Target::Slot(slot(&self.centers, current, center))
    }
    fn shift(&self, i: usize) -> f32 {
        let Target::Slot(to) = self.target else {
            return 0.;
        };
        let dest = if self.from < i && i <= to {
            i - 1
        } else if to <= i && i < self.from {
            i + 1
        } else {
            i
        };
        self.centers[dest] - self.centers[i]
    }
}

// The grip moves immediately during a drag. On release the entire floating
// rectangle returns to the slot, independent of the inner header's spring.
struct Landing {
    tab: Uuid,
    session: Uuid,
    vertical: bool,
    from: P,
    correction: P,
    to: P,
    motion: Motion,
    started: Instant,
}

fn duration(motion: Motion) -> f32 {
    // Last displacement outside the 0.001 band of Motion::progress.
    match motion {
        Motion::Natural => 0.45242,
        Motion::Snappy => 0.32646,
        Motion::Off => 0.,
    }
}

impl Landing {
    fn new(t: &Track, committed: bool, motion: Motion, now: Instant) -> Self {
        let slot = match t.target {
            Target::Slot(index) if committed => index,
            _ => t.from,
        };
        let advance = px(t.centers[slot] - t.centers[t.from] - t.scrolled);
        let offset = if t.vertical {
            gpui::point(px(0.), advance)
        } else {
            gpui::point(advance, px(0.))
        };
        Self {
            tab: t.tab,
            session: t.session,
            vertical: t.vertical,
            from: t.origin + (t.pointer - t.start),
            correction: t.correction(),
            to: t.origin + offset,
            motion,
            started: now,
        }
    }

    fn pose(&self, expansion: f32, elapsed: f32) -> (P, f32) {
        let remaining = if elapsed >= duration(self.motion) {
            0.
        } else {
            1. - self.motion.progress(elapsed, false)
        };
        let start = self.from + self.correction * (1. - expansion);
        (
            self.to + (start - self.to) * remaining,
            expansion * remaining,
        )
    }
}

// SwiftUI's interpolating spring preserves velocity across interrupted
// animations. Each change in target adds a step with zero initial speed.
// The unfinished steps keep running, including across a slot commit.
#[derive(Default)]
struct Slide {
    to: f32,
    steps: Vec<(Instant, f32)>,
}
impl Slide {
    fn retarget(&mut self, to: f32, now: Instant) {
        if self.to != to {
            self.steps.push((now, self.to - to));
            self.to = to;
        }
    }

    fn advance(&mut self, now: Instant, motion: Motion) {
        let end = duration(motion);
        self.steps.retain(|&(start, _)| {
            now.saturating_duration_since(start).as_secs_f32() < end
        });
    }

    fn sample(&self, now: Instant, motion: Motion) -> f32 {
        let mut offset = self.to;
        for &(start, displacement) in &self.steps {
            let elapsed = now.saturating_duration_since(start).as_secs_f32();
            if elapsed < duration(motion) {
                offset += displacement * (1. - motion.progress(elapsed, false));
            }
        }
        offset
    }

    fn land(&mut self, shift: f32, now: Instant) {
        // A committed reorder has already translated the model slot.
        // Change coordinates without restarting that slide. A cancellation
        // leaves the model where it was and springs the target back to zero.
        self.to -= shift;
        self.retarget(0., now);
    }
}
#[derive(Default)]
pub(super) struct State {
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) lift_sample: Option<f32>,
    pub(super) top: gpui::ScrollHandle,
    pub(super) sidebar_order: Vec<Uuid>,
    pub(super) available: Option<f32>,
    reveal: scroll::Reveal,
    space: peer::Space,
    outgoing: Option<peer::Delivery>,
    // Retain the last published slot through clear() so its owner can
    // erase the insertion mark on cancellation or a change of window.
    published: Option<peer::Delivery>,
    incoming: Option<peer::Delivery>,
    track: Option<Track>,
    slides: std::collections::HashMap<Uuid, Slide>,
    slide_frame: Option<Instant>,
    pub(super) preview: Option<gpui::Entity<TabDrag>>,
    returning: Option<Landing>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) landing_sample: Option<f32>,
}
impl State {
    pub(super) fn layout_started(&mut self, window: &Window, motion: Motion) {
        self.reveal.pending = true;
        if self.slides.is_empty() {
            return;
        }
        let now = Instant::now();
        self.slide_frame = Some(now);
        let motion = if crate::config::reduce_motion() { Motion::Off } else { motion };
        let mut moving = false;
        self.slides.retain(|_, slide| {
            slide.advance(now, motion);
            moving |= !slide.steps.is_empty();
            slide.to != 0. || !slide.steps.is_empty()
        });
        // Keep drawing while the pointer is parked or over another window.
        // The last frame paints the exact target, even for a delayed tick.
        if moving {
            window.request_animation_frame();
        }
    }

    pub(super) fn pressed(&self) -> bool {
        self.track.is_some()
    }
    // TabReorderState.dragging stays true through settling. Suppress row
    // hover until the return finishes, but let a new down interrupt it.
    pub(super) fn owns_preview(&self) -> bool {
        self.pressed() || self.returning.is_some()
    }
    pub(super) fn hidden(&self, id: Uuid) -> bool {
        self.track.as_ref().is_some_and(|t| t.lifted && t.tab == id)
            || self.returning.as_ref().is_some_and(|s| s.tab == id)
    }
    pub(super) fn detached(&self) -> bool {
        self.track
            .as_ref()
            .is_some_and(|t| t.target == Target::Detached)
    }
    pub(super) fn offset(&self, id: Uuid, motion: Motion) -> f32 {
        self.slides
            .get(&id)
            .map_or(0., |s| s.sample(self.slide_frame.unwrap_or_else(Instant::now), motion))
    }
    pub(super) fn destination(&self, id: Uuid) -> Option<usize> {
        let target = if let Some(hover) = self.incoming {
            hover.target
        } else if self.outgoing.is_some() {
            return None;
        } else {
            self.track.as_ref()?.target
        };
        match target {
            Target::Session(session, i) if session == id => Some(i),
            _ => None,
        }
    }
    pub(super) fn new_group(&self) -> bool {
        self.incoming.is_some_and(|d| d.target == Target::New)
            || (self.outgoing.is_none()
                && self.track.as_ref().is_some_and(|t| t.target == Target::New))
    }
    #[cfg(windows)]
    pub(super) fn translated_origin(&self) -> Option<P> {
        self.track.as_ref().map(|t| t.origin + (t.pointer - t.start))
    }

    pub(super) fn correction(&self) -> P {
        self.track
            .as_ref()
            .map_or_else(P::default, Track::correction)
    }

    fn age(&self, landing: &Landing) -> f32 {
        #[cfg(all(windows, feature = "visual-tests"))]
        if let Some(elapsed) = self.landing_sample {
            return elapsed;
        }
        landing.started.elapsed().as_secs_f32()
    }

    pub(super) fn landing_pose(&self, id: Uuid, expansion: f32) -> Option<(P, f32)> {
        let landing = self.returning.as_ref().filter(|s| s.tab == id)?;
        Some(landing.pose(expansion, self.age(landing)))
    }

    pub(super) fn overlay(&self, window: &mut Window) -> Option<gpui::Div> {
        self.returning.as_ref()?;
        let preview = self.preview.clone()?;
        window.request_animation_frame();
        Some(div().absolute().top_0().left_0().child(preview))
    }

    pub(super) fn interrupt_landing(&mut self) {
        if self.returning.is_some() {
            self.clear();
        }
    }

    pub(super) fn clear(&mut self) {
        self.track = None;
        self.outgoing = None;
        self.incoming = None;
        self.slides.clear();
        self.slide_frame = None;
        self.returning = None;
        self.preview = None;
    }

    // Start at the on-screen positions, including unfinished neighbouring
    // slides. A cancelled gesture uses the original slots as its destination.
    fn settle(&mut self, t: &Track, committed: bool, motion: Motion) {
        if self.preview.is_none()
            || !t.lifted
            || motion == Motion::Off
            || crate::config::reduce_motion()
        {
            self.clear();
            return;
        }
        let now = Instant::now();
        self.returning = Some(Landing::new(t, committed, motion, now));
        for (i, &id) in t.order.tabs.iter().enumerate() {
            if i == t.from {
                self.slides.remove(&id);
                continue;
            }
            if let Some(slide) = self.slides.get_mut(&id) {
                slide.land(if committed { t.shift(i) } else { 0. }, now);
            }
        }
    }
    pub(super) fn cancel(&mut self, motion: Motion) {
        self.outgoing = None;
        if let Some(t) = self.track.take() {
            if t.invalidated {
                self.clear();
            } else {
                self.settle(&t, false, motion)
            }
        }
    }
}

impl FugueWorkspace {
    pub(super) fn lost_tab_source(&self) -> bool {
        if self.tab_input.pending() {
            return !accepts_strip(self) || !source_visible(self) || self.active_session().is_none_or(|s| {
                !self.tab_input.matches_source(
                    s.id, s.tabs.iter().map(|t| t.id), self.sessions.iter().map(|s| s.id),
                )
            });
        }
        self.tab_drag.track.as_ref().is_some_and(|t| !t.valid(self))
    }

    pub(super) fn start_tab_drag(&mut self, drag: &TabDrag, point: P, cx: &mut Context<Self>) {
        if self.lost_tab_source() {
            self.tab_input.cancel_press();
            return;
        }
        let Some(order) = self.tab_input.take_drag(drag.tab, drag.session) else {
            return;
        };
        self.tab_drag.clear();
        self.retiring_tab = None;
        self.session_headers.reset();
        let Some(from) = order.tabs.iter().position(|id| *id == drag.tab) else {
            return;
        };
        let vertical = self.prefs.tab_style.is_sidebar();
        let Some(centers) = order.tabs
            .iter()
            .map(|id| {
                self.close_anchors
                    .frame(*id)
                    .map(|r| f32::from(if vertical { r.center().y } else { r.center().x }))
            })
            .collect::<Option<Vec<_>>>()
        else {
            return;
        };
        let Some(slot) = self.close_anchors.frame(drag.tab) else {
            return;
        };
        self.tab_drag.reveal = Default::default();
        self.tab_drag.track = Some(Track {
            session: drag.session,
            tab: drag.tab,
            vertical,
            order,
            invalidated: false,
            centers,
            from,
            start: self.tab_press.get(),
            origin: slot.origin,
            pointer: point,
            scroll: self.tab_position(vertical),
            scrolled: 0.,
            tick: Instant::now(),
            lifted: false,
            target: Target::Slot(from),
            since: Instant::now(),
        });
        self.update_tab_drag(point, cx);
    }

    pub(super) fn update_tab_drag(&mut self, point: P, cx: &mut Context<Self>) {
        let Some(mut t) = self.tab_drag.track.take() else {
            return;
        };
        if !t.valid(self) {
            // Only the window can stop GPUI's application-wide drag. Retain
            // ownership through the next render even if the rows move back.
            t.invalidated = true;
            self.tab_drag.track = Some(t);
            self.tab_drag.outgoing = None;
            cx.notify();
            return;
        }
        t.pointer = point;
        t.scrolled = self.tab_position(t.vertical) - t.scroll;
        let delta = point - t.start;
        if !t.lifted && !tab_input::reached_threshold(delta) {
            self.tab_drag.track = Some(t);
            return;
        }
        t.lifted = true;
        self.hovered_tab = None;
        self.tab_preview.clear();
        let (target, mut next) = t.resolve(self, cx);
        let changed_window =
            next.map(|d| d.destination) != self.tab_drag.outgoing.map(|d| d.destination);
        if changed_window || target != t.target {
            let now = Instant::now();
            if changed_window
                || !matches!((t.target,target),(Target::Session(a,_),Target::Session(b,_)) if a==b)
            {
                t.since = now;
            }
            t.target = target;
            for (i, &id) in t.order.tabs.iter().enumerate() {
                let to = t.shift(i);
                if to != 0. || self.tab_drag.slides.contains_key(&id) {
                    self.tab_drag.slides.entry(id).or_default().retarget(to, now);
                }
            }
        }
        if let Some(d) = &mut next {
            d.since = t.since;
        }
        self.tab_drag.outgoing = next;
        self.tab_drag.track = Some(t);
        cx.notify();
    }

    pub(super) fn tick_tab_drag(&mut self, cx: &mut Context<Self>) -> bool {
        // Backstop for a failed native open or a stalled destination.
        if self
            .retiring_tab
            .as_ref()
            .is_some_and(|c| c.started.elapsed() >= Duration::from_secs(2))
        {
            self.retiring_tab = None;
            cx.notify();
        }
        // Session changes arrive on this same poll. Disarm a pending press
        // before another sync can restore the old order between paints.
        if self.tab_input.pending() && self.lost_tab_source() {
            self.tab_input.cancel_press();
            self.tab_preview.clear();
            self.hovered_tab = None;
            return true;
        }
        if let Some(d) = self.tab_drag.incoming {
            if !cx.has_active_drag() || !accepts_strip(self) {
                self.tab_drag.incoming = None;
                return true;
            }
            if let Target::Session(id, _) = d.target {
                if d.since.elapsed() >= Duration::from_millis(600) {
                    if let Some(s) = self.sessions.iter_mut().find(|s| s.id == id && s.collapsed) {
                        s.collapsed = false;
                        return true;
                    }
                }
            }
        }
        if let Some(t) = self.tab_drag.track.as_ref() {
            if !cx.has_active_drag() {
                self.tab_drag.clear();
                return true;
            }
            if !t.valid(self) {
                self.update_tab_drag(t.pointer, cx);
                return true;
            }
        }
        let scrolled = self.scroll_dragged_tab(Instant::now());
        let Some(t) = self.tab_drag.track.as_ref() else {
            if let Some(s) = &self.tab_drag.returning {
                if self.tab_drag.age(s) >= duration(s.motion)
                    || self.prefs.motion == Motion::Off
                    || crate::config::reduce_motion()
                    || self.prefs.tab_style.is_sidebar() != s.vertical
                    || self.active_session != s.session
                    || !self
                        .active_session()
                        .is_some_and(|a| a.selected_tab == s.tab)
                {
                    self.tab_drag.clear();
                }
                return true;
            }
            return self.reveal_tab();
        };
        if scrolled || (self.tab_position(t.vertical) - t.scroll - t.scrolled).abs() > 0.01 {
            self.update_tab_drag(t.pointer, cx);
            return true;
        }
        // Resolve again for a stationary pointer. A peer can move under it,
        // or its tab strip can disappear while a disclosure is animating.
        if t.lifted && t.resolve(self, cx) != (t.target, self.tab_drag.outgoing) {
            self.update_tab_drag(t.pointer, cx);
            return true;
        }
        if self.tab_drag.outgoing.is_some() {
            return false;
        }
        if let Target::Session(id, _) = t.target {
            let point = t.pointer;
            if t.since.elapsed() >= Duration::from_millis(600) {
                if let Some(s) = self.sessions.iter_mut().find(|s| s.id == id && s.collapsed) {
                    s.collapsed = false;
                    self.update_tab_drag(point, cx);
                    return true;
                }
            }
        }
        false
    }

    pub(super) fn commit_tab_drag(&mut self, w: &mut Window, cx: &mut Context<Self>) {
        let Some(t) = self.tab_drag.track.take() else {
            return;
        };
        cx.notify();
        let delivery = self.tab_drag.outgoing.take();
        if !t.lifted || !t.valid(self) {
            self.tab_drag.clear();
            return;
        }
        let placement = if t.target == Target::Detached {
            let origin = t.origin + (t.pointer - t.start);
            let mut placement = self
                .tab_drag
                .preview
                .as_ref()
                .and_then(|p| p.read(cx).placement(self, w, origin));
            #[cfg(windows)]
            if let Some(p) = &mut placement {
                self.retire_preview(p, w, origin, t.correction(), cx);
            }
            placement
        } else {
            None
        };
        if matches!(t.target, Target::Detached | Target::New | Target::Session(..)) {
            self.tab_drag.clear();
        }
        match t.target {
            Target::Slot(index) => {
                let result = self
                    .sessions
                    .iter_mut()
                    .find(|s| s.id == t.session)
                    .expect("validated source")
                    .move_tab(t.tab, t.order.tabs[index]);
                self.tab_drag.settle(&t, result.is_ok(), self.prefs.motion);
                if let Err(error) = result {
                    self.status_toast = Some((error.to_string(), Instant::now()));
                }
            }
            Target::Detached if self.can_mirror_tabs() => {
                self.mirror_tab(t.session, t.tab, placement, w, cx)
            }
            Target::Detached => self.present_tab_at(t.tab, placement, w, cx),
            Target::New | Target::Session(..) => {
                let (dest, index) = match t.target {
                    Target::Session(id, i) => (Some(id), Some(i)),
                    _ => (None, None),
                };
                let previous = self.focused_pane().map(|p| p.id);
                let moved = if let Some(drop) = delivery.filter(|d| d.independent) {
                    peer::transfer(self, peer::Route::Drag(drop.destination), t.tab, dest, index, cx)
                } else {
                    host_palette::move_tab(&mut self.sessions, t.tab, dest, index)
                };
                match moved {
                    Ok(id) => {
                        if let Some(drop) = delivery {
                            if !drop.independent && !self.sessions.iter().any(|s| s.id == self.active_session) {
                                self.active_session = id;
                            }
                            self.follow_pane_change(previous);
                            peer::focus_target(drop.destination, id, t.tab, cx);
                            if self.sessions.is_empty() {
                                self.close_mirror_group(cx);
                            }
                        } else {
                            self.active_session = id;
                            self.filter_focused = false;
                            self.follow_pane_change(previous);
                            self.focus_handle.focus(w);
                        }
                    }
                    Err(_) => {
                        self.status_toast = Some((
                            self.tr("The tab could not be moved.").into(),
                            Instant::now(),
                        ))
                    }
                }
            }
            // A release outside any valid slot returns to the source with
            // the same spring as Escape. Never move the underlying tab.
            Target::Invalid => self.tab_drag.settle(&t, false, self.prefs.motion),
        }
    }
}

/// SwiftUI uses a four-point dash and three-point space on the new-session target.
pub(super) fn new_session_outline(accent: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, w, _| {
            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
            let (left, top) = (0.5, 0.5);
            let (right, bottom) = (
                f32::from(bounds.size.width) - 0.5,
                f32::from(bounds.size.height) - 0.5,
            );
            let r = 7.5;
            let mut path = gpui::PathBuilder::stroke(px(1.)).dash_array(&[px(4.), px(3.)]);
            path.move_to(p(left + r, top));
            path.line_to(p(right - r, top));
            path.curve_to(p(right, top + r), p(right, top));
            path.line_to(p(right, bottom - r));
            path.curve_to(p(right - r, bottom), p(right, bottom));
            path.line_to(p(left + r, bottom));
            path.curve_to(p(left, bottom - r), p(left, bottom));
            path.line_to(p(left, top + r));
            path.curve_to(p(left + r, top), p(left, top));
            path.close();
            if let Ok(path) = path.build() {
                w.paint_path(path, accent.opacity(0.45))
            }
        },
    )
    .absolute()
    .inset_0()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_filtered_or_activity_sidebar_never_accepts_reordering() {
        for expanded in [true, false] {
            assert!(!reorder_available(true, true, true, expanded));
            assert!(!reorder_available(true, false, false, expanded));
            assert!(reorder_available(false, false, true, expanded));
        }
        assert!(reorder_available(true, true, false, true));
        assert!(!reorder_available(true, true, false, false));
    }

    #[test]
    fn strip_and_sidebar_drop_slots_have_exclusive_trailing_edges() {
        let p = |x, y| gpui::point(px(x), px(y));
        let strip = gpui::Bounds::new(p(12., 5.), gpui::size(px(600.), px(36.)));
        assert!(inside_strip(strip, p(12., 5.)));
        assert!(inside_strip(strip, p(611.75, 40.75)));
        assert!(!inside_strip(strip, p(612., 22.)));
        assert!(!inside_strip(strip, p(32., 41.)));
        let group = |y| gpui::Bounds::new(p(10., y), gpui::size(px(210.), px(58.)));
        let boundary = p(100., 81.);
        assert!(inside_group(group(20.), p(100., 80.75)));
        assert!(!inside_group(group(20.), boundary));
        assert!(inside_group(group(84.), boundary));
        assert!(!inside_group(group(84.), p(9., 90.)));
        assert!(!inside_group(group(84.), p(220., 90.)));
    }

    #[test]
    fn neighbour_retains_velocity_on_reversal_and_rebases_on_commit() {
        let start = Instant::now();
        let at = |us| start + Duration::from_micros(us);
        for motion in [Motion::Snappy, Motion::Natural] {
            let mut slide = Slide::default();
            slide.retarget(-100., start);
            let before = slide.sample(at(59_900), motion);
            let mid = slide.sample(at(60_000), motion);
            slide.retarget(0., at(60_000));
            assert!((slide.sample(at(60_000), motion) - mid).abs() < 0.0001);
            let after = slide.sample(at(60_100), motion);
            assert!(after < mid && mid < before);
            assert!(((after - mid) - (mid - before)).abs() < 0.002);

            slide.retarget(-100., at(70_000));
            let moving = slide.sample(at(90_000), motion);
            slide.land(-100., at(90_000));
            assert!((slide.sample(at(90_000), motion) - 100. - moving).abs() < 0.0001);
            slide.advance(at(700_000), motion);
            assert!(slide.steps.is_empty());
            assert_eq!(slide.sample(at(700_000), motion), 0.);
        }
    }

    #[test]
    fn reduced_motion_finishes_even_an_interrupted_slide() {
        let now = Instant::now();
        let mut slide = Slide::default();
        slide.retarget(32., now);
        slide.retarget(64., now);
        slide.advance(now, Motion::Off);
        assert_eq!(slide.sample(now, Motion::Natural), 64.);
        assert!(slide.steps.is_empty());
        slide.land(0., now);
        slide.advance(now, Motion::Off);
        assert_eq!(slide.sample(now, Motion::Off), 0.);
    }

    #[test]
    fn tab_landing_honors_the_last_one_thousandth_of_spring_travel() {
        for motion in [Motion::Snappy, Motion::Natural] {
            let end = duration(motion);
            assert!((1. - motion.progress(end - 0.001, false)).abs() > 0.001);
            for i in 0..500 {
                assert!((1. - motion.progress(end + i as f32 / 1000., false)).abs() < 0.00101);
            }
        }
        assert_eq!(duration(Motion::Off), 0.);
    }

    #[test]
    fn slot_landing_keeps_grip_and_scroll_while_escape_reverses_the_reorder() {
        let now = Instant::now();
        let p = |x, y| gpui::point(px(x), px(y));
        let mut t = Track {
            session: Uuid::new_v4(),
            tab: Uuid::new_v4(),
            vertical: false,
            order: Default::default(),
            invalidated: false,
            centers: vec![110., 310.],
            from: 0,
            start: p(54., 21.),
            origin: p(10., 5.),
            pointer: p(195., 31.),
            scroll: 0.,
            scrolled: 16.,
            tick: now,
            lifted: true,
            target: Target::Slot(1),
            since: now,
        };
        let moved = Landing::new(&t, true, Motion::Natural, now);
        let mut state = State::default();
        state.returning = Some(Landing::new(&t, true, Motion::Natural, now));
        assert!(!state.pressed() && state.owns_preview());
        state.interrupt_landing();
        assert!(!state.owns_preview());
        let (start, size) = moved.pose(0., 0.);
        assert_eq!(start.x, px(151.));
        assert!((f32::from(start.y) - 10.01187).abs() < 0.001);
        assert_eq!(size, 0.);
        assert_eq!(moved.pose(0., 0.6).0, p(194., 5.));
        let cancelled = Landing::new(&t, false, Motion::Natural, now);
        assert_eq!(cancelled.pose(0., 0.6).0, p(-6., 5.));
        t.target = Target::Invalid;
        let rejected = Landing::new(&t, false, Motion::Natural, now);
        assert_eq!(rejected.pose(0., 0.), (start, 0.));
        assert_eq!(rejected.pose(0., 0.6), (p(-6., 5.), 0.));
        t.vertical = true;
        t.target = Target::Detached;
        let card = Landing::new(&t, false, Motion::Snappy, now);
        assert_eq!(card.pose(1., 0.), (p(151., 15.), 1.));
        assert_eq!(card.pose(0.5, 0.).1, 0.5);
        assert_eq!(card.pose(1., 0.4), (p(10., -11.), 0.));
    }

    #[test]
    fn midpoint_uses_the_grabbed_slot_and_retains_ties() {
        let positions = [34., 66., 98., 130.];
        assert_eq!(slot(&positions, 0, 50.), 0);
        assert_eq!(slot(&positions, 1, 50.), 1);
        assert_eq!(slot(&positions, 1, 116.), 3);
        assert_eq!(slot(&positions, 3, 49.), 0);
    }
    #[test]
    fn cross_axis_grip_is_symmetric_and_stiffer_above() {
        assert_eq!(resistance(-9., true), -9.);
        assert!((resistance(60., true) - 24.45).abs() < 0.001);
        assert!((resistance(-60., true) + 24.45).abs() < 0.001);
        assert!((resistance(10., false) - 5.01187).abs() < 0.001);
    }
}
