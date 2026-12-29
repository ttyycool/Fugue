//! Animate leaf cards in their own coordinate system, independently of split
//! ratios. A new or departing pane scales around its centre. Surviving terminals
//! interpolate their frames instead of being recreated at the new split.
use super::*;
use std::time::Instant;

// Split handles are siblings of the moving cards in WorkspaceView. Their
// identities survive edits to either subtree, independently of leaf order.
#[derive(Clone, Copy)]
struct Divider {
    id: Uuid,
    axis: SplitAxis,
    area: Rect,
    ratio: f32,
    limits: (f32, f32),
    from: Rect,
    to: Rect,
}

impl Divider {
    fn line(&self, t: f32) -> Rect {
        let blend = |a: f32, b: f32| a + (b - a) * t;
        Rect::new(
            blend(self.from.x, self.to.x),
            blend(self.from.y, self.to.y),
            blend(self.from.w, self.to.w).max(0.),
            blend(self.from.h, self.to.h).max(0.),
        )
    }

    fn retarget(&mut self, old: &[Self], previous: f32, changed: bool) {
        if let Some(prior) = old.iter().find(|d| d.id == self.id && d.axis == self.axis) {
            self.from = if changed { prior.line(previous) } else { prior.from };
        }
    }

    // Translate the standard handle to the interpolated line without
    // changing the available split length used for resize calculations.
    fn host(&self, t: f32) -> Rect {
        let line = self.line(t);
        if self.axis == SplitAxis::Columns {
            Rect::new(self.area.x + line.x - self.to.x, line.y, self.area.w, line.h)
        } else {
            Rect::new(line.x, self.area.y + line.y - self.to.y, line.w, self.area.h)
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Leaf {
    id: Uuid,
    frame: Rect,
    corners: Option<LayerCorners>,
    lights: bool,
}
impl Leaf {
    fn collect(
        layout: &PaneLayout,
        space: pane_actions::Space,
        lights: bool,
        corners: Option<LayerCorners>,
        out: &mut Vec<Self>,
        dividers: &mut Vec<Divider>,
    ) {
        match layout {
            PaneLayout::Leaf(id) => out.push(Self {
                id: *id,
                frame: space.area,
                corners,
                lights,
            }),
            PaneLayout::Split {
                axis,
                ratio,
                first,
                second,
                id,
            } => {
                let (a, b, ratio, limits) = space.divide(*axis, *ratio, first, second);
                Self::collect(first, a, lights, corners.map(|c| c.split(*axis, true)), out, dividers);
                Self::collect(
                    second,
                    b,
                    false,
                    corners.map(|c| c.split(*axis, false)),
                    out,
                    dividers,
                );
                let area = space.area;
                let line = if *axis == SplitAxis::Columns {
                    Rect::new(b.area.x - space.gap * 0.5, area.y, 0., area.h)
                } else {
                    Rect::new(area.x, b.area.y - space.gap * 0.5, area.w, 0.)
                };
                dividers.push(Divider {
                    id: *id, axis: *axis, area, ratio, limits, from: line, to: line,
                });
            }
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct Pose {
    leaf: Leaf,
    alpha: f32,
    scale: f32,
}
impl Pose {
    fn visible(leaf: Leaf) -> Self {
        Self {
            leaf,
            alpha: 1.,
            scale: 1.,
        }
    }
    fn hidden(leaf: Leaf) -> Self {
        Self {
            leaf,
            alpha: 0.,
            scale: 0.9,
        }
    }
    fn between(self, target: Self, t: f32) -> Self {
        let blend = |a: f32, b: f32| a + (b - a) * t;
        let a = self.leaf.frame;
        let b = target.leaf.frame;
        Self {
            leaf: Leaf {
                frame: Rect::new(
                    blend(a.x, b.x),
                    blend(a.y, b.y),
                    blend(a.w, b.w),
                    blend(a.h, b.h),
                ),
                ..target.leaf
            },
            alpha: blend(self.alpha, target.alpha).clamp(0., 1.),
            scale: blend(self.scale, target.scale),
        }
    }
    fn bounds(self) -> Rect {
        scaled_bounds(self.leaf.frame, self.scale)
    }
}

// WorkspaceView applies the spring after layout. Keep the original frame
// for header clearance, including when scaling moves it below the title bar.
pub(super) fn scaled_bounds(frame: Rect, scale: f32) -> Rect {
    let dx = frame.w * (1. - scale) * 0.5;
    let dy = frame.h * (1. - scale) * 0.5;
    Rect::new(frame.x + dx, frame.y + dy, frame.w * scale, frame.h * scale)
}

#[derive(Clone, Copy)]
struct Track {
    from: Pose,
    to: Pose,
}
impl Track {
    fn exiting(&self) -> bool {
        self.to.alpha == 0.
    }
}
#[derive(Default)]
struct Transition {
    targets: Vec<Leaf>,
    tracks: Vec<Track>,
    start: Option<Instant>,
    initialized: bool,
}
impl Transition {
    // A newly created floating terminal has no previous tile. Give it the
    // same centred entry as a new split, without animating the whole layer.
    fn enter(&mut self, leaf: Leaf, start: Instant) {
        self.targets.push(leaf);
        self.tracks.push(Track {
            from: Pose::hidden(leaf),
            to: Pose::visible(leaf),
        });
        self.start = Some(start);
    }

    fn sample(&self, now: Instant, motion: Motion) -> Option<f32> {
        let elapsed = now.saturating_duration_since(self.start?).as_secs_f32();
        (motion != Motion::Off && elapsed < 0.6).then(|| motion.progress(elapsed, false))
    }
    // Closing the last pane also removes the group's coordinate space. Keep
    // a sibling that was already fading on its original clock.
    fn exit_tracks(&self, now: Instant, motion: Motion) -> Vec<(Track, Instant)> {
        let exit = |from: Pose| (Track { from, to: Pose::hidden(from.leaf) }, now);
        if let (Some(t), Some(start)) = (self.sample(now, motion), self.start) {
            return self.tracks.iter().filter_map(|track| {
                let pose = track.from.between(track.to, t);
                if pose.alpha <= 0. {
                    None
                } else if track.exiting() {
                    Some((*track, start))
                } else {
                    Some(exit(pose))
                }
            }).collect();
        }
        self.targets.iter().copied().map(Pose::visible).map(exit).collect()
    }

    fn advance(&mut self, targets: Vec<Leaf>, motion: Motion, now: Instant) -> Option<f32> {
        let progress = self.sample(now, motion);
        if progress.is_none() {
            self.tracks.clear();
            self.start = None;
        }
        let initialized = std::mem::replace(&mut self.initialized, true);
        if self.targets == targets {
            return progress;
        }
        // A hidden group also has no targets. Restoring it is an insertion,
        // and reversing mid-fade must use the still visible outgoing poses.
        if motion == Motion::Off || !initialized {
            self.targets = targets;
            return None;
        }
        // On reversal begin at the presentation frame, including the current
        // alpha of a sibling that is still fading out during zoom.
        let mut previous: Vec<_> = if let Some(t) = progress {
            self.tracks
                .iter()
                .map(|track| track.from.between(track.to, t))
                .collect()
        } else {
            self.targets.iter().copied().map(Pose::visible).collect()
        };
        self.tracks.clear();
        for &leaf in &targets {
            let from = previous
                .iter()
                .position(|p| p.leaf.id == leaf.id)
                .map(|i| previous.remove(i))
                .unwrap_or_else(|| Pose::hidden(leaf));
            self.tracks.push(Track {
                from,
                to: Pose::visible(leaf),
            });
        }
        for from in previous {
            self.tracks.push(Track {
                from,
                to: Pose::hidden(from.leaf),
            });
        }
        self.targets = targets;
        self.start = Some(now);
        Some(0.)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) enum Mode {
    #[default]
    Normal,
    Zoomed,
    Sibling,
    Minimized,
}
impl Mode {
    pub(super) fn hidden(self) -> bool {
        matches!(self, Self::Sibling | Self::Minimized)
    }
}

// The presentation view follows terminal output but owns no PTY. Its
// header retains the controls painted before removal or a sibling zoom.
#[derive(Clone)]
pub(super) struct View {
    pub(super) pane: Arc<TerminalPane>,
    pub(super) header: Option<pane_header::Snapshot>,
}

#[derive(Default)]
struct Group {
    mode: Mode,
    zoom_order: Option<Vec<Uuid>>,
    backdrop_from: Option<(Pose, Instant)>,
    painted_at: Option<Instant>,
    size: (f32, f32),
    origin: (f32, f32),
    transition: Transition,
    dividers: Vec<Divider>,
    // These views share the emulator only. They cannot keep a PTY open, send
    // input, resize a grid, or take ownership from another mirror.
    views: HashMap<Uuid, View>,
}
impl Group {
    fn backdrop(&self, now: Instant, motion: Motion) -> Pose {
        let frame = Rect::new(self.origin.0, self.origin.1, self.size.0, self.size.1);
        let mut target = Pose::visible(Leaf {
            id: Uuid::nil(),
            frame,
            lights: false,
            corners: None,
        });
        if self.mode.hidden() {
            target.alpha = 0.;
            if self.mode == Mode::Sibling {
                target.scale = 0.9;
            }
        }
        if let Some((from, start)) = self.backdrop_from {
            let elapsed = now.saturating_duration_since(start).as_secs_f32();
            if elapsed < 0.6 {
                return from.between(target, motion.progress(elapsed, false));
            }
        }
        target
    }

    fn place(&mut self, rect: Rect, mode: Mode, now: Instant, motion: Motion) {
        self.painted_at = Some(now);
        let size = (rect.w, rect.h);
        if self.mode != mode && self.transition.initialized {
            // A zoom changes the host's origin as well as its size. Rebase
            // both ends, including in-flight siblings, before retargeting.
            let rebase = |leaf: &mut Leaf| {
                leaf.frame.x += self.origin.0 - rect.x;
                leaf.frame.y += self.origin.1 - rect.y;
            };
            self.backdrop_from =
                (mode != Mode::Minimized).then(|| (self.backdrop(now, motion), now));
            for leaf in &mut self.transition.targets {
                rebase(leaf);
            }
            for track in &mut self.transition.tracks {
                rebase(&mut track.from.leaf);
                rebase(&mut track.to.leaf);
            }
        } else if self.size != size {
            // Ordinary live resize and sidebar movement own their geometry.
            self.transition = Transition::default();
            self.backdrop_from = None;
        }
        self.origin = (rect.x, rect.y);
        self.size = size;
        self.mode = mode;
    }
}

struct Departing {
    track: Track,
    view: View,
    start: Instant,
}

#[derive(Default)]
pub(super) struct State {
    tab: Option<Uuid>,
    departing: Vec<Departing>,
    groups: HashMap<Option<String>, Group>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) samples: Vec<(Uuid, Rect, f32, bool)>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) clock: Option<Instant>,
}
impl State {
    pub(super) fn remember_header(&mut self, id: Uuid, header: pane_header::Snapshot) {
        for group in self.groups.values_mut() {
            if let Some(view) = group.views.get_mut(&id) {
                view.header = Some(header);
                return;
            }
        }
    }

    pub(super) fn now(&self) -> Instant {
        #[cfg(all(windows, feature = "visual-tests"))]
        if let Some(at) = self.clock {
            return at;
        }
        Instant::now()
    }

    // A pane crossing layers retains its identity. Remove its old card before
    // diffing the split, otherwise a second, fading copy covers the live one.
    // On dock, seed the tiled spring with the card's last canvas coordinates.
    pub(super) fn transfer(&mut self, pane: Uuid, docking: bool, motion: Motion) -> Option<Rect> {
        let now = self.now();
        let mut frame = None;
        for (id, group) in &mut self.groups {
            let tr = &mut group.transition;
            if id.is_some() == docking {
                if let Some(leaf) = tr.targets.iter().find(|leaf| leaf.id == pane) {
                    let mut r = tr
                        .sample(now, motion)
                        .and_then(|t| {
                            tr.tracks
                                .iter()
                                .find(|p| p.to.leaf.id == pane)
                                .map(|p| p.from.between(p.to, t).bounds())
                        })
                        .unwrap_or(leaf.frame);
                    r.x += group.origin.0;
                    r.y += group.origin.1;
                    frame = Some(r);
                }
            }
            tr.targets.retain(|l| l.id != pane);
            tr.tracks.retain(|p| p.to.leaf.id != pane);
            group.views.remove(&pane);
        }
        if docking {
            if let (Some(frame), Some(base)) = (frame, self.groups.get_mut(&None)) {
                let leaf = Leaf {
                    id: pane,
                    frame,
                    corners: None,
                    lights: false,
                };
                base.transition.targets.push(leaf);
                if base.transition.start.is_some() {
                    let pose = Pose::visible(leaf);
                    base.transition.tracks.push(Track {
                        from: pose,
                        to: pose,
                    });
                }
            }
        }
        frame
    }

    // Read exactly the pose the user saw, even when the input event is
    // dispatched a few milliseconds after layout.
    pub(super) fn backdrop(&self, id: &str, motion: Motion) -> Option<(Rect, f32, Instant)> {
        let group = self.groups.get(&Some(id.to_owned()))?;
        let at = group.painted_at?;
        let pose = group.backdrop(at, motion);
        Some((pose.bounds(), pose.alpha, at))
    }

    pub(super) fn resume(&mut self, pane: Uuid, held_at: Instant) {
        let delay = self.now().saturating_duration_since(held_at);
        for group in self.groups.values_mut() {
            if group.painted_at != Some(held_at)
                || !group.transition.targets.iter().any(|leaf| leaf.id == pane)
            {
                continue;
            }
            if let Some(start) = &mut group.transition.start {
                *start += delay;
            }
            if let Some((_, start)) = &mut group.backdrop_from {
                *start += delay;
            }
        }
    }

    pub(super) fn begin(
        &mut self, tab: Option<Uuid>, layers: &[crate::floating::Layer], motion: Motion, glass: bool,
    ) {
        if self.tab != tab {
            self.groups.clear();
            self.departing.clear();
            self.tab = tab;
        }
        let now = self.now();
        // The glass surface is removed in a transaction with animations
        // disabled only when the last pane of its floating group disappears.
        let animate_removal = !glass && motion != Motion::Off;
        if !animate_removal {
            self.departing.clear();
        }
        let departing = &mut self.departing;
        self.groups.retain(|id, group| {
            if id.as_ref().is_none_or(|id| layers.iter().any(|l| &l.id == id)) {
                return true;
            }
            // The floating backing plate disappears immediately. Only its
            // read-only cards remain, in canvas coordinates, for the exit.
            if animate_removal && !group.mode.hidden() {
                for (mut track, start) in group.transition.exit_tracks(now, motion) {
                    let Some(view) = group.views.get(&track.from.leaf.id) else { continue };
                    for pose in [&mut track.from, &mut track.to] {
                        pose.leaf.frame.x += group.origin.0;
                        pose.leaf.frame.y += group.origin.1;
                    }
                    departing.push(Departing { track, view: view.clone(), start });
                }
            }
            false
        });
    }
}

impl FugueWorkspace {
    pub(super) fn departing_layers(
        &mut self,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<gpui::Div> {
        let motion = self.prefs.motion;
        if self.pane_motion.departing.is_empty() {
            return Vec::new();
        }
        if motion == Motion::Off || crate::config::reduce_motion() || self.resizing.is_some() {
            self.pane_motion.departing.clear();
            return Vec::new();
        }
        let now = self.pane_motion.now();
        let mut cards = Vec::new();
        let mut departing = std::mem::take(&mut self.pane_motion.departing);
        departing.retain(|exit| {
            let id = exit.track.from.leaf.id;
            let elapsed = now.saturating_duration_since(exit.start).as_secs_f32();
            // Docking and transfers keep a live terminal. Never paint a
            // second copy over it, even if a server snapshot moved the pane.
            if elapsed >= 0.6 || self.sessions.iter().any(|s| s.panes.contains_key(&id)) {
                return false;
            }
            let pose = exit.track.from.between(exit.track.to, motion.progress(elapsed, false));
            let r = pose.bounds();
            #[cfg(all(windows, feature = "visual-tests"))]
            if self.pane_motion.samples.len() < 512 {
                self.pane_motion.samples.push((id, r, pose.alpha, true));
            }
            if pose.alpha <= 0. { return false; }
            let card = self.render_single_pane(
                id, false, pose.leaf.frame, panes, false, pose.leaf.corners,
                Some((pose.scale, pose.leaf.frame)), Some(exit.view.clone()), window, cx,
            );
            cards.push(div().absolute().left(px(r.x)).top(px(r.y))
                .w(px(r.w)).h(px(r.h)).opacity(pose.alpha).child(card));
            true
        });
        if !departing.is_empty() {
            window.request_animation_frame();
        }
        self.pane_motion.departing = departing;
        cards
    }

    pub(super) fn present_panes(
        &mut self,
        group: Option<String>,
        mode: Mode,
        tree: &PaneLayout,
        space: pane_actions::Space,
        focused: Uuid,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        lights: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zoomed = PaneLayout::Leaf(focused);
        let layout = if mode == Mode::Zoomed { &zoomed } else { tree };
        let corners = group.as_ref().map(|_| LayerCorners([true; 4]));
        let motion = self.prefs.motion;
        let held = self.held_floating_motion();
        if motion == Motion::Off
            || (self.resizing.is_some() && held.is_none())
            || crate::config::reduce_motion()
            || (self.window_active && native_resize())
        {
            self.pane_motion.groups.remove(&group);
            if mode.hidden() {
                return div().size_full().into_any_element();
            }
            return self
                .render_pane_layout(layout, space, focused, panes, lights, corners, window, cx);
        }
        let paused = held.filter(|(id, _)| group.is_some() && tree.pane_ids().contains(id));
        let now = paused.map_or_else(|| self.pane_motion.now(), |(_, at)| at);
        let state = self.pane_motion.groups.entry(group).or_default();
        if state.mode != mode {
            state.zoom_order =
                (state.mode == Mode::Zoomed || mode == Mode::Zoomed).then(|| tree.pane_ids());
        }
        state.place(space.area, mode, now, motion);
        // Tracks are local to their layer. Keep the canvas origin available
        // for header clearance in both the static and animated paths.
        let mut local = space;
        local.area.x = 0.;
        local.area.y = 0.;
        let mut leaves = Vec::new();
        let mut dividers = Vec::new();
        if !mode.hidden() {
            Leaf::collect(layout, local, lights, corners, &mut leaves, &mut dividers);
        }
        for leaf in &leaves {
            if let Some(pane) = panes.get(&leaf.id) {
                if !state
                    .views
                    .get(&leaf.id)
                    .is_some_and(|old| old.pane.shares_terminal(pane))
                {
                    state.views.insert(leaf.id, View {
                        pane: pane.presentation_view(),
                        header: None,
                    });
                }
            }
        }
        if state.transition.targets.is_empty() {
            if let (Some(lift), [leaf]) = (self.float_motion, leaves.as_slice()) {
                if lift.from.is_none() && lift.pane == leaf.id && leaf.corners.is_some() {
                    state.transition.enter(*leaf, lift.start);
                }
            }
        }
        let changed = state.transition.targets != leaves;
        let previous = state.transition.sample(now, motion).unwrap_or(1.);
        let progress = state.transition.advance(leaves, motion, now);
        if progress.is_some() {
            for divider in &mut dividers {
                divider.retarget(&state.dividers, previous, changed);
            }
        }
        state.dividers = dividers;
        let Some(t) = progress else {
            state.zoom_order = None;
            if mode.hidden() {
                state.views.clear();
                return div().size_full().into_any_element();
            }
            if state.views.len() != state.transition.targets.len() {
                state
                    .views
                    .retain(|id, _| state.transition.targets.iter().any(|p| p.id == *id));
            }
            return self
                .render_pane_layout(layout, space, focused, panes, lights, corners, window, cx);
        };
        if paused.is_none() {
            window.request_animation_frame();
        }
        let handles = state.dividers.clone();
        let mut frames = state
            .transition
            .tracks
            .iter()
            .filter_map(|track| {
                let p = track.from.between(track.to, t);
                let ghost = if track.exiting() {
                    Some(state.views.get(&p.leaf.id)?.clone())
                } else {
                    None
                };
                Some((p, track.to.leaf.frame, ghost))
            })
            .collect::<Vec<_>>();
        if let Some(order) = &state.zoom_order {
            // SwiftUI retains the original ForEach order during zoom. A
            // fading sibling behind the focused pane must stay behind it.
            frames.sort_by_key(|(pose, _, _)| order.iter().position(|id| *id == pose.leaf.id));
        } else {
            // Let a new split fade over its shrinking neighbour on either side.
            frames.sort_by_key(|(pose, _, exit)| {
                (exit.is_some(), pose.scale != 1., pose.leaf.id == focused)
            });
        }
        let mut body = div()
            .relative()
            .size_full()
            .when(corners.is_none(), |d| d.overflow_hidden());
        for (pose, end, ghost) in frames {
            let id = pose.leaf.id;
            let r = pose.bounds();
            #[cfg(all(windows, feature = "visual-tests"))]
            if self.pane_motion.samples.len() < 512 {
                self.pane_motion
                    .samples
                    .push((id, r, pose.alpha, ghost.is_some()));
            }
            if pose.alpha <= 0. || r.w <= 0. || r.h <= 0. {
                continue;
            }
            let live = ghost.is_none();
            let mut layout_frame = pose.leaf.frame;
            layout_frame.x += space.area.x;
            layout_frame.y += space.area.y;
            let card = self.render_single_pane(
                id,
                id == focused,
                layout_frame,
                panes,
                pose.leaf.lights,
                pose.leaf.corners,
                Some((pose.scale, end)),
                ghost,
                window,
                cx,
            );
            body = body.child(
                div()
                    .absolute()
                    .left(px(r.x))
                    .top(px(r.y))
                    .w(px(r.w))
                    .h(px(r.h))
                    .opacity(pose.alpha)
                    .when(live, |d| {
                        d.occlude()
                            .on_mouse_move(cx.listener(Self::workspace_pointer_move))
                    })
                    .child(card),
            );
        }
        // Draw after the cards so no moving terminal occludes the gutter.
        // The standard handler takes over the layout on the first press.
        for d in handles {
            let host = d.host(t);
            let bounds = std::rc::Rc::new(std::cell::Cell::new(gpui::Bounds::default()));
            let measured = bounds.clone();
            let handle = self.divider_handle(
                d.id, d.axis, d.ratio, d.limits, local.gap, corners.is_some(), bounds, cx,
            );
            body = body.child(
                div().absolute()
                    .left(px(host.x)).top(px(host.y))
                    .w(px(host.w)).h(px(host.h))
                    .child(gpui::canvas(move |rect, _, _| measured.set(rect), |_, _, _, _| {})
                        .absolute().inset_0())
                    .child(handle),
            );
        }
        body.into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn leaf(id: u128, x: f32, w: f32) -> Leaf {
        Leaf {
            id: Uuid::from_u128(id),
            frame: Rect::new(x, 0., w, 700.),
            lights: false,
            corners: None,
        }
    }
    #[test]
    fn divider_follows_split_identity_and_reverses_at_the_visible_position() {
        let line = Rect::new(300., 0., 0., 600.);
        let old = Divider {
            id: Uuid::new_v4(), axis: SplitAxis::Columns,
            area: Rect::new(0., 0., 600., 600.), ratio: 0.5, limits: (0.1, 0.9),
            from: line, to: line,
        };
        let next = Rect::new(600., 40., 0., 400.);
        let mut expanding = Divider {
            area: Rect::new(0., 40., 1200., 400.), from: next, to: next, ..old
        };
        expanding.retarget(&[old], 1., true);
        assert_eq!(expanding.host(0.5), Rect::new(-150., 20., 1200., 500.));
        let mut reversal = old;
        reversal.retarget(&[expanding], 0.5, true);
        assert_eq!(reversal.line(0.), expanding.line(0.5));
        assert_eq!(reversal.line(1.), line);
        let mut new_split = Divider { id: Uuid::new_v4(), ..old };
        new_split.retarget(&[expanding], 0.5, true);
        assert_eq!(new_split.line(0.), line);
    }

    #[test]
    fn closing_both_halves_in_sequence_keeps_the_first_exit_on_its_clock() {
        let mut tr = Transition::default();
        let start = Instant::now();
        let motion = Motion::Natural;
        let left = leaf(1, 0., 400.);
        let right = leaf(2, 408., 400.);
        tr.advance(vec![left, right], motion, start);
        tr.advance(vec![leaf(1, 0., 808.)], motion, start);
        let now = start + std::time::Duration::from_millis(40);
        let t = tr.sample(now, motion).unwrap();
        let visible = tr.tracks[0].from.between(tr.tracks[0].to, t);
        let exits = tr.exit_tracks(now, motion);
        assert_eq!(exits.len(), 2);
        let (last, last_start) = exits[0];
        assert_eq!(last_start, now);
        assert_eq!(last.from.bounds(), visible.bounds());
        let (first, first_start) = exits[1];
        assert_eq!(first_start, start);
        assert_eq!(first.from.leaf, right);
        assert!(first.exiting() && last.exiting());
        assert_eq!(tr.exit_tracks(start + std::time::Duration::from_secs(1), motion).len(), 1);
    }

    #[test]
    fn split_keeps_new_card_centred_and_interpolates_survivor() {
        let mut tr = Transition::default();
        let start = Instant::now();
        let full = leaf(1, 0., 1264.);
        let half = leaf(1, 0., 628.);
        let added = leaf(2, 636., 628.);
        assert_eq!(tr.advance(vec![full], Motion::Natural, start), None);
        assert_eq!(
            tr.advance(vec![half, added], Motion::Natural, start),
            Some(0.)
        );
        assert_eq!(tr.tracks[0].from.bounds(), full.frame);
        let new = tr.tracks[1];
        for i in 0..=10 {
            let p = new.from.between(new.to, i as f32 / 10.);
            let r = p.bounds();
            assert!((r.x + r.w / 2. - 950.).abs() < 0.001);
            assert!((r.y + r.h / 2. - 350.).abs() < 0.001);
            assert!((r.w / 628. - (0.9 + 0.1 * p.alpha)).abs() < 0.001);
        }
        assert_eq!(
            tr.advance(
                vec![half, added],
                Motion::Natural,
                start + Duration::from_secs(1)
            ),
            None
        );
        assert!(tr.tracks.is_empty());
    }
    #[test]
    fn transfer_moves_one_card_from_layer_coordinates_without_a_fade() {
        let mut state = State::default();
        let now = Instant::now();
        let first = leaf(1, 0., 628.);
        let second = leaf(2, 636., 628.);
        let motion = Motion::Natural;
        state
            .groups
            .entry(None)
            .or_default()
            .transition
            .advance(vec![first, second], motion, now);
        assert_eq!(state.transfer(second.id, false, motion), Some(second.frame));
        let base = &mut state.groups.get_mut(&None).unwrap().transition;
        base.advance(vec![leaf(1, 0., 1264.)], motion, now);
        assert_eq!(base.tracks.len(), 1);
        assert!(!base.tracks[0].exiting());

        let layer = state.groups.entry(Some("pair".to_string())).or_default();
        layer.origin = (210., 66.);
        layer
            .transition
            .advance(vec![leaf(3, 0., 300.), leaf(2, 300., 320.)], motion, now);
        let source = Rect::new(510., 66., 320., 700.);
        assert_eq!(state.transfer(second.id, true, motion), Some(source));
        let base = &mut state.groups.get_mut(&None).unwrap().transition;
        base.advance(vec![first, second], motion, now);
        let card = base.tracks[1];
        assert_eq!(card.from.bounds(), source);
        assert_eq!(card.to.bounds(), second.frame);
        assert_eq!(card.from.alpha, 1.);
        assert_eq!(card.from.scale, 1.);
    }

    #[test]
    fn new_floating_pane_scales_from_its_own_center_without_a_tiled_origin() {
        let card = leaf(1, 0., 628.);
        let mut tr = Transition::default();
        let start = Instant::now();
        tr.enter(card, start);
        let t = tr
            .advance(
                vec![card],
                Motion::Natural,
                start + Duration::from_millis(70),
            )
            .unwrap();
        let track = tr.tracks[0];
        let p = track.from.between(track.to, t);
        let r = p.bounds();
        assert!(p.alpha > 0. && p.alpha < 1.);
        assert!(r.w > 565.2 && r.w < 628.);
        assert!((r.x + r.w / 2. - 314.).abs() < 0.001);
        assert_eq!(
            tr.advance(vec![card], Motion::Natural, start + Duration::from_secs(1)),
            None
        );
        assert!(tr.tracks.is_empty());
    }

    #[test]
    fn zoom_reversal_retains_sibling_visibility_and_current_frame() {
        let pair = vec![leaf(1, 0., 628.), leaf(2, 636., 628.)];
        let mut tr = Transition::default();
        let start = Instant::now();
        let now = start + Duration::from_millis(60);
        tr.advance(pair.clone(), Motion::Snappy, start);
        tr.advance(vec![leaf(2, 0., 1264.)], Motion::Snappy, start);
        let t = tr.sample(now, Motion::Snappy).unwrap();
        let sibling = tr.tracks[1];
        assert!(sibling.exiting());
        let shrinking = sibling.from.between(sibling.to, t);
        assert!(shrinking.alpha > 0. && shrinking.alpha < 1.);
        tr.advance(pair, Motion::Snappy, now);
        assert_eq!(tr.tracks[0].from.bounds(), shrinking.bounds());
        assert_eq!(tr.tracks[0].from.alpha, shrinking.alpha);
        assert!(!tr.tracks[0].exiting());
        assert!(tr.tracks[1].from.bounds().w > 628. && tr.tracks[1].from.bounds().w < 1264.);
    }
    #[test]
    fn floating_zoom_keeps_the_original_layer_and_rebases_a_reversal() {
        let now = Instant::now();
        let later = now + Duration::from_millis(70);
        let motion = Motion::Natural;
        let mut group = Group::default();
        let normal = Rect::new(210., 114., 580., 350.);
        let full = Rect::new(0., 0., 1264., 746.);
        let mut card = leaf(1, 0., normal.w);
        card.frame.h = normal.h;
        let mut large = card;
        large.frame = full;
        group.place(normal, Mode::Normal, now, motion);
        group.transition.advance(vec![card], motion, now);
        group.place(full, Mode::Zoomed, now, motion);
        group.transition.advance(vec![large], motion, now);
        let entry = group.transition.tracks[0];
        assert_eq!(entry.from.bounds(), normal);
        let shown = group.backdrop(later, motion);
        assert!(shown.bounds().w > normal.w && shown.bounds().w < full.w);
        group.place(normal, Mode::Normal, later, motion);
        group.transition.advance(vec![card], motion, later);
        let from = group.transition.tracks[0].from.bounds();
        assert!((normal.x + from.x - shown.bounds().x).abs() < 0.001);
        assert!((normal.y + from.y - shown.bounds().y).abs() < 0.001);
        assert_eq!(group.backdrop(later, motion).bounds(), shown.bounds());
    }

    #[test]
    fn floating_grip_samples_the_last_painted_frame_and_resumes_without_a_jump() {
        let motion = Motion::Natural;
        let normal = Rect::new(230., 214., 544., 342.);
        let zoom = Rect::new(0., 0., 1264., 746.);
        let card = leaf(1, 0., 544.);
        let mut state = State::default();
        let start = state.now() - std::time::Duration::from_secs(2);
        let grab = start + std::time::Duration::from_millis(70);
        let group = state.groups.entry(Some("group".into())).or_default();
        group.place(zoom, Mode::Zoomed, start, motion);
        group
            .transition
            .advance(vec![leaf(1, 0., 1264.)], motion, start);
        group.place(normal, Mode::Normal, start, motion);
        group.transition.advance(vec![card], motion, start);
        group.place(normal, Mode::Normal, grab, motion);
        let (seen, alpha, at) = state.backdrop("group", motion).unwrap();
        assert_eq!((alpha, at), (1., grab));
        assert!(seen.w > normal.w && seen.w < zoom.w);
        let sample = group_pose(&state, grab);
        let before = state.now();
        state.resume(card.id, grab);
        let after = state.now();
        let group = &state.groups[&Some("group".into())];
        let resumed = group.backdrop_from.unwrap().1 + (grab - start);
        assert!(resumed >= before && resumed <= after);
        assert_eq!(group.backdrop(resumed, motion).bounds(), seen);
        assert_eq!(group_pose(&state, resumed), sample);
        fn group_pose(state: &State, at: Instant) -> Rect {
            let tr = &state.groups[&Some("group".into())].transition;
            let t = tr.sample(at, Motion::Natural).unwrap();
            tr.tracks[0].from.between(tr.tracks[0].to, t).bounds()
        }
    }

    #[test]
    fn reversing_a_partial_entry_preserves_the_header_and_both_button_edges() {
        let now = Instant::now();
        let motion = Motion::Natural;
        let mut pane = leaf(1, 636., 628.);
        pane.frame.h = 448.;
        let mut tr = Transition::default();
        tr.enter(pane, now);
        tr.initialized = true;
        let positions = |track: Track, progress| {
            let pose = track.from.between(track.to, progress);
            let rect = scaled_bounds(pose.leaf.frame, pose.scale);
            let close = rect.x + rect.w - 1. - 17. * pose.scale;
            [rect.y + 17.5 * pose.scale, close - 120. * pose.scale, close]
        };
        for (ms, targets) in [(70, vec![]), (110, vec![pane])] {
            let at = now + Duration::from_millis(ms);
            let before = positions(tr.tracks[0], tr.sample(at, motion).unwrap());
            assert_eq!(tr.advance(targets, motion, at), Some(0.));
            assert_eq!(positions(tr.tracks[0], 0.), before);
            assert!(before[2] - before[1] < 120.);
        }
    }

    #[test]
    fn hidden_group_reverses_from_current_opacity_and_reenters_after_settling() {
        let now = Instant::now();
        let motion = Motion::Snappy;
        let mut tr = Transition::default();
        let pair = vec![leaf(1, 0., 310.), leaf(2, 310., 310.)];
        tr.advance(pair.clone(), motion, now);
        tr.advance(vec![], motion, now);
        let later = now + Duration::from_millis(50);
        let alpha = 1. - tr.sample(later, motion).unwrap();
        tr.advance(pair.clone(), motion, later);
        assert!(tr
            .tracks
            .iter()
            .all(|t| t.from.alpha == alpha && !t.exiting()));
        tr.advance(vec![], motion, later);
        tr.advance(vec![], motion, later + Duration::from_secs(1));
        tr.advance(pair, motion, later + Duration::from_secs(2));
        assert_eq!(tr.tracks.len(), 2);
        assert!(tr
            .tracks
            .iter()
            .all(|t| t.from.scale == 0.9 && t.from.alpha == 0.));
    }

    #[test]
    fn removed_layer_keeps_its_final_header_until_the_tab_changes() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let mut state = State::default();
        let tab = Some(Uuid::new_v4());
        state.begin(tab, &[], Motion::Natural, false);
        let group = state.groups.entry(Some("floating".into())).or_default();
        group.views.insert(pane.id, View { pane: pane.presentation_view(), header: None });
        group.transition.targets.push(leaf(pane.id.as_u128(), 0., 320.));
        let mut header = pane_header::Snapshot::default();
        header.leading = 8.;
        state.remember_header(pane.id, header.clone());
        header.leading = 13.;
        header.focused = true;
        state.remember_header(pane.id, header);
        state.begin(tab, &[], Motion::Natural, false);
        let saved = state.departing[0].view.header.as_ref().unwrap();
        assert_eq!(saved.leading, 13.);
        assert!(saved.focused);
        state.begin(Some(Uuid::new_v4()), &[], Motion::Natural, false);
        assert!(state.departing.is_empty());
    }

    #[test]
    fn glass_removes_the_last_floating_card_immediately() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        for glass in [false, true] {
            let mut state = State::default();
            let tab = Some(Uuid::new_v4());
            state.begin(tab, &[], Motion::Natural, glass);
            let group = state.groups.entry(Some("floating".into())).or_default();
            group.views.insert(pane.id, View { pane: pane.clone(), header: None });
            group.transition.targets.push(leaf(pane.id.as_u128(), 0., 320.));
            state.begin(tab, &[], Motion::Natural, glass);
            assert!(state.groups.is_empty());
            assert_eq!(state.departing.is_empty(), glass);
        }
    }

    #[test]
    fn reduced_motion_discards_outgoing_cards_and_tab_changes_clear_history() {
        let mut state = State::default();
        state.begin(Some(Uuid::new_v4()), &[], Motion::Natural, false);
        let tr = &mut state.groups.entry(None).or_default().transition;
        let now = Instant::now();
        tr.advance(
            vec![leaf(1, 0., 600.), leaf(2, 608., 600.)],
            Motion::Natural,
            now,
        );
        tr.advance(vec![leaf(1, 0., 1208.)], Motion::Natural, now);
        assert!(tr.tracks[1].exiting());
        assert_eq!(tr.advance(vec![leaf(1, 0., 1208.)], Motion::Off, now), None);
        assert!(tr.tracks.is_empty());
        state.begin(Some(Uuid::new_v4()), &[], Motion::Natural, false);
        assert!(state.groups.is_empty());
    }
}
