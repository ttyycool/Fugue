//! Context menu panels fade independently. Only a live menu owns input.
use super::*;
use std::time::{Duration, Instant};

const FADE: Duration = Duration::from_millis(100);

#[derive(Clone, Copy, PartialEq)]
pub(super) enum Kind {
    Tab,
    Pane,
    Terminal,
}

#[derive(Clone, Copy, PartialEq)]
pub(super) struct Identity {
    pub opened: Instant,
    pub anchor: Point<Pixels>,
    pub kind: Kind,
    pub child: Option<usize>,
    pub detail: Option<usize>,
}

fn identity(overlay: &ActiveOverlay) -> Option<Identity> {
    match overlay {
        ActiveOverlay::TabMenu(m) => Some(m.motion_id()),
        ActiveOverlay::PaneMenu(m) => Some(m.motion_id()),
        _ => None,
    }
}

#[derive(Clone, Copy, Default)]
pub(super) struct Fade {
    start: Option<Instant>,
    from: f32,
    pub(super) alpha: f32,
}

impl Fade {
    pub(super) fn transition(&mut self, now: Instant) {
        self.begin(now, self.alpha);
    }

    pub(super) fn tick(&mut self, now: Instant, live: bool, motion: bool) -> bool {
        self.advance(now, if live { 1. } else { 0. }, motion, None);
        self.start.is_some()
    }

    fn begin(&mut self, now: Instant, from: f32) {
        self.start = Some(now);
        self.from = from;
    }

    fn advance(&mut self, now: Instant, target: f32, motion: bool, sample: Option<Duration>) {
        let Some(start) = self.start else { return };
        let elapsed = sample.unwrap_or_else(|| now.saturating_duration_since(start));
        if !motion || elapsed >= FADE || self.from == target {
            self.alpha = target;
            self.start = None;
        } else {
            let t = Motion::ease_in_out(elapsed.as_secs_f32() / FADE.as_secs_f32());
            self.alpha = self.from + (target - self.from) * t;
        }
    }
}

#[derive(Default)]
struct Panels {
    last: Option<Identity>,
    levels: [Fade; 3],
}

impl Panels {
    fn open(&mut self, id: Identity, now: Instant, reversing: bool) {
        let same = self
            .last
            .filter(|old| old.anchor == id.anchor && old.kind == id.kind);
        let new_root = reversing || same.is_none_or(|old| old.opened != id.opened);
        if new_root {
            let from = if reversing && same.is_some() {
                self.levels[0].alpha
            } else {
                0.
            };
            self.levels[0].begin(id.opened, from);
        }
        let new_child = new_root || same.is_none_or(|old| old.child != id.child);
        let new_detail = new_child || same.is_none_or(|old| old.detail != id.detail);
        for (index, row, changed) in [(1, id.child, new_child), (2, id.detail, new_detail)] {
            if row.is_none() {
                self.levels[index] = Fade::default();
            } else if changed {
                self.levels[index].begin(now, 0.);
            }
        }
        self.last = Some(id);
    }

    fn close(&mut self, now: Instant) {
        for level in &mut self.levels {
            level.begin(now, level.alpha);
        }
    }

    fn advance(
        &mut self,
        now: Instant,
        live: bool,
        motion: bool,
        sample: Option<Duration>,
    ) -> Frame {
        for level in &mut self.levels {
            level.advance(now, if live { 1. } else { 0. }, motion, sample);
        }
        Frame {
            live,
            alpha: self.levels.map(|p| p.alpha),
        }
    }
}

#[derive(Default)]
pub(super) struct State {
    panels: Panels,
    closing: Option<Box<ActiveOverlay>>,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub sample: Option<Duration>,
}

impl State {
    pub(super) fn dismiss(&mut self, old: ActiveOverlay) {
        // Never animate a menu dismissed before its first paint, or keep
        // another kind of overlay alive while its command is dispatched.
        if self.panels.last.is_some() && identity(&old) == self.panels.last {
            self.panels.close(Instant::now());
            self.closing = Some(Box::new(old));
        } else {
            *self = Self::default();
        }
    }
}

#[derive(Clone, Copy)]
pub(super) struct Frame {
    pub live: bool,
    pub alpha: [f32; 3],
}

impl Frame {
    pub(super) fn panel(
        self,
        panel: gpui::Stateful<gpui::Div>,
        scroll: &gpui::ScrollHandle,
    ) -> gpui::Stateful<gpui::Div> {
        if self.live {
            return panel.overflow_y_scroll().track_scroll(scroll);
        }
        // Keep long lists clipped at the same row without consuming wheel events.
        let snapshot = gpui::ScrollHandle::new();
        snapshot.set_offset(scroll.offset());
        panel.overflow_hidden().track_scroll(&snapshot)
    }
}

impl FugueWorkspace {
    pub(super) fn context_menu_frame(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let id = identity(&self.overlay);
        let live = id.is_some();
        if !live
            && (self.menu_motion.closing.is_none()
                || !matches!(
                    self.overlay,
                    ActiveOverlay::None | ActiveOverlay::Find { .. }
                )
                || !self.window_active
                || self.panel_open()
                || self.tab_drag.pressed()
                || self.close_prompt.is_some()
                || self.paste_prompt.is_some()
                || self.footer.popup.is_some()
                || self.workspace_host.is_some())
        {
            if self.menu_motion.panels.last.is_some() {
                self.menu_motion = State::default();
            }
            return None;
        }

        let motion = self.prefs.motion != Motion::Off && !crate::config::reduce_motion();
        let state = &mut self.menu_motion;
        let now = Instant::now();
        if let Some(id) = id {
            state.panels.open(id, now, state.closing.take().is_some());
        }
        let sample = None;
        #[cfg(all(windows, feature = "visual-tests"))]
        let sample = state.sample.or(sample);
        let frame = state.panels.advance(now, live, motion, sample);
        if !live && frame.alpha == [0.; 3] {
            *state = State::default();
            return None;
        }
        if sample.is_none() && state.panels.levels.iter().any(|p| p.start.is_some()) {
            window.request_animation_frame();
        }
        match self.menu_motion.closing.as_deref().unwrap_or(&self.overlay) {
            ActiveOverlay::PaneMenu(m) => Some(self.render_pane_menu(m, frame, window, cx)),
            ActiveOverlay::TabMenu(m) => Some(self.render_tab_menu(m, frame, window, cx)),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root(opened: Instant) -> Identity {
        Identity {
            opened,
            anchor: gpui::point(px(20.), px(10.)),
            kind: Kind::Tab,
            child: None,
            detail: None,
        }
    }

    #[test]
    fn opening_and_switching_branches_leaves_ancestors_visible() {
        let mut panels = Panels::default();
        let now = Instant::now();
        let mut menu = root(now);
        panels.open(menu, now, false);
        let t = now + FADE;
        assert_eq!(panels.advance(t, true, true, None).alpha, [1., 0., 0.]);
        menu.child = Some(2);
        panels.open(menu, t, false);
        assert_eq!(
            panels.advance(t + FADE / 2, true, true, None).alpha,
            [1., 0.5, 0.]
        );
        let t = t + FADE;
        menu.detail = Some(4);
        panels.open(menu, t, false);
        assert_eq!(
            panels.advance(t + FADE / 2, true, true, None).alpha,
            [1., 1., 0.5]
        );
        menu.child = Some(3);
        menu.detail = None;
        panels.open(menu, t + FADE, false);
        assert_eq!(
            panels.advance(t + FADE, true, true, None).alpha,
            [1., 0., 0.]
        );
    }

    #[test]
    fn reverse_a_partial_fade_only_at_the_same_anchor() {
        let mut panels = Panels::default();
        let now = Instant::now();
        panels.open(root(now), now, false);
        let half = now + FADE / 2;
        assert_eq!(panels.advance(half, true, true, None).alpha[0], 0.5);
        panels.close(half);
        let next = now + FADE;
        let closing = panels.advance(next, false, true, None);
        assert!(!closing.live);
        assert_eq!(closing.alpha[0], 0.25);
        panels.open(root(next), next, true);
        assert_eq!(panels.advance(next, true, true, None).alpha[0], 0.25);
        panels.close(next);
        let mut other = root(next);
        other.anchor.x = px(200.);
        panels.open(other, next, true);
        assert_eq!(panels.advance(next, true, true, None).alpha[0], 0.);
    }

    #[test]
    fn disabling_motion_finishes_all_panels_immediately() {
        let mut panels = Panels::default();
        let now = Instant::now();
        let mut menu = root(now);
        menu.child = Some(1);
        panels.open(menu, now, false);
        assert_eq!(panels.advance(now, true, false, None).alpha, [1., 1., 0.]);
        panels.close(now);
        assert_eq!(panels.advance(now, false, false, None).alpha, [0.; 3]);
        assert!(panels.levels.iter().all(|p| p.start.is_none()));
    }
}
