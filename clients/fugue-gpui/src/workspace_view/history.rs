//! TerminalView's overlay scroller. The edge sensor is wider than the track.
use super::*;
use crate::terminal::History;
use gpui::{point, size, Bounds};
use std::{cell::Cell, rc::Rc, time::Instant};

pub(super) type Rail = Rc<Cell<Bounds<Pixels>>>;
const RAIL: f32 = 12.;
const SENSOR: f32 = 18.;

#[derive(Default)]
pub(super) struct Scroller {
    hot: Option<Uuid>,
    dragging: Option<Drag>,
    motion: HashMap<Uuid, Animation>,
}
#[derive(Default)]
struct Animation {
    changed: Option<Instant>,
    start: f32,
    target: f32,
    value: f32,
}
impl Animation {
    fn sample(&mut self, hot: bool, animate: bool, now: Instant) -> (f32, bool) {
        let target = if hot { 1. } else { 0. };
        if self.target != target {
            self.target = target;
            self.start = self.value;
            self.changed = Some(now);
        }
        let t = self.changed.map_or(1., |start| {
            now.saturating_duration_since(start).as_secs_f32() / 0.15
        });
        if !animate || t >= 1. {
            self.changed = None;
            self.value = target;
        } else {
            self.value = target + (self.start - target) * (1. - t).powi(3);
        }
        (self.value, self.changed.is_some())
    }
}
#[derive(Clone, Copy)]
struct Track {
    start: f32,
    travel: f32,
    top: f32,
    height: f32,
}
impl Track {
    fn new(y: f32, height: f32, h: History) -> Self {
        let start = y + 2.;
        let length = (height - 4.).max(0.);
        let ratio = h.visible as f32 / (h.visible + h.range).max(1) as f32;
        let height = (length * ratio).max(20.).min(length);
        let travel = length - height;
        Self {
            start,
            travel,
            top: start + travel * h.position(),
            height,
        }
    }
    fn offset(self, y: f32, grab: f32, h: History) -> usize {
        if self.travel <= 0. || !y.is_finite() {
            return h.offset;
        }
        let pos = ((y - grab.min(self.height) - self.start) / self.travel).clamp(0., 1.);
        h.range
            .saturating_sub((pos * h.range as f32).round() as usize)
    }
}
struct Drag {
    pane: std::sync::Weak<TerminalPane>,
    id: Uuid,
    bounds: Rail,
    original: Bounds<Pixels>,
    focus: Uuid,
    grab: f32,
    last_y: Pixels,
}
impl Drag {
    fn track(&mut self, y: Pixels) -> bool {
        let Some(pane) = self.pane.upgrade() else {
            return false;
        };
        let b = self.bounds.get();
        let h = pane.history();
        if b != self.original || h.range == 0 {
            return false;
        }
        // A stationary click must not quantize a fractional scroll position,
        // or move the reader when new output arrives during the press.
        if y != self.last_y {
            self.last_y = y;
            let track = Track::new(b.top().into(), b.size.height.into(), h);
            pane.scroll_to(track.offset(y.into(), self.grab, h));
        }
        true
    }
}

impl Scroller {
    pub(super) fn cancel_drag(&mut self) {
        self.dragging = None;
    }

    #[cfg(feature = "visual-tests")]
    pub(super) fn tracking(&self) -> bool {
        self.dragging.is_some()
    }

    pub(super) fn prune(&mut self, sessions: &[SessionModel]) {
        let live = |id: &Uuid| sessions.iter().any(|s| s.panes.contains_key(id));
        self.motion.retain(|id, _| live(id));
        self.hot = self.hot.filter(live);
        if self.dragging.as_ref().is_some_and(|drag| !live(&drag.id)) {
            self.dragging = None;
        }
    }
}
impl FugueWorkspace {
    pub(super) fn validate_history(&mut self) {
        self.scroller.prune(&self.sessions);
        self.validate_history_target();
    }

    fn validate_history_target(&mut self) {
        if self.scroller.hot.is_none() && self.scroller.dragging.is_none() {
            return;
        }
        let tab = self.active_session().and_then(|s| s.active_tab());
        let visible = |id: Uuid| self.window_active && tab.is_some_and(|t| t.presents_pane(id));
        let keep_hover = self.scroller.hot.is_some_and(visible);
        let keep_drag = self.scroller.dragging.as_ref().is_some_and(|d| {
            visible(d.id)
                && tab.is_some_and(|t| t.focused_pane == d.focus)
                && self
                    .active_session()
                    .and_then(|s| s.panes.get(&d.id))
                    .is_some_and(|p| d.pane.ptr_eq(&Arc::downgrade(p)))
                && self.terminal_motion_allowed()
        });
        if !keep_hover {
            self.scroller.hot = None;
        }
        if !keep_drag {
            self.scroller.cancel_drag();
        }
    }

    pub(super) fn history_key(&mut self, command: AppCommand) {
        if let Some(pane) = self.focused_pane() {
            self.scroller.cancel_drag();
            self.begin_history_browse(pane.id);
            if let AppCommand::JumpPrompt(previous) = command {
                pane.jump_to_prompt(previous);
                return;
            }
            let h = pane.history();
            let target = match command {
                AppCommand::ScrollEdge(top) => {
                    if top {
                        h.range
                    } else {
                        0
                    }
                }
                AppCommand::ScrollPage(up) => h.page(up),
                _ => return,
            };
            pane.scroll_to(target);
        }
    }
    pub(super) fn history_drag(&mut self, e: &MouseMoveEvent, cx: &mut Context<Self>) -> bool {
        if self.scroller.dragging.is_some() {
            self.validate_history_target();
        }
        let Some(drag) = &mut self.scroller.dragging else {
            return false;
        };
        if !e.dragging() {
            self.end_history_drag(cx);
            return false;
        }
        if !drag.track(e.position.y) {
            self.scroller.cancel_drag();
        }
        cx.notify();
        true
    }

    pub(super) fn finish_history_drag(&mut self, position: Point<Pixels>, cx: &mut Context<Self>) {
        if self.cancel_interrupted_terminal() {
            cx.notify();
            return;
        }
        if self.scroller.dragging.is_some() {
            self.validate_history_target();
        }
        if let Some(mut drag) = self.scroller.dragging.take() {
            // Windows can coalesce the last motion into WM_LBUTTONUP.
            drag.track(position.y);
            cx.notify();
        }
    }
    pub(super) fn end_history_drag(&mut self, cx: &mut Context<Self>) {
        if self.scroller.dragging.take().is_some() {
            cx.notify();
        }
    }
    pub(super) fn history_bar(
        &mut self,
        pane: &Arc<TerminalPane>,
        header: bool,
        cx: &mut Context<Self>,
    ) -> Option<(gpui::AnyElement, Rail)> {
        let h = pane.history();
        let id = pane.id;
        if h.range == 0 {
            if self.scroller.dragging.as_ref().is_some_and(|d| d.id == id) {
                self.scroller.cancel_drag();
            }
            self.scroller.motion.remove(&id);
            if self.scroller.hot == Some(id) {
                self.scroller.hot = None;
            }
            return None;
        }
        let tracking = self.scroller.dragging.as_ref().is_some_and(|d| d.id == id);
        let hot = self.scroller.hot == Some(id) || tracking;
        let (progress, running) = self.scroller.motion.entry(id).or_default().sample(
            hot,
            self.prefs.motion != Motion::Off && !crate::config::reduce_motion(),
            Instant::now(),
        );
        let alpha = if h.offset > 0 { 1. } else { progress };
        let vertical = self.prefs.behavior.vertical.max(2.);
        let mut top = if header { 2. } else { vertical };
        if self.find_bars.contains_key(&id) {
            top = top.max(50.);
        }
        let dark = self.theme().dark;
        let pane = pane.clone();
        let bounds = self
            .scroller
            .dragging
            .as_ref()
            .filter(|d| d.id == id)
            .map(|d| d.bounds.clone())
            .unwrap_or_default();
        let frame = bounds.clone();
        let rail = bounds.clone();
        let sensor = div()
            .id(SharedString::from(format!("history-{id}")))
            .absolute()
            .right_0()
            .top_0()
            .bottom_0()
            .w(px(SENSOR))
            // The whole terminal edge is a proximity sensor. Only the track
            // below the Find bar and outside terminal padding consumes clicks.
            .when(self.window_active, |d| {
                d.child(pane_header::hover_region(
                    self.scroller.hot == Some(id),
                    cx.listener(move |this, over: &bool, _, cx| {
                        if *over {
                            this.scroller.hot = Some(id);
                        } else if this.scroller.hot == Some(id) {
                            this.scroller.hot = None;
                        }
                        cx.notify();
                    }),
                ))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |this, e: &MouseDownEvent, _window, cx| {
                    let b = bounds.get();
                    if !b.contains(&e.position) {
                        return;
                    }
                    // A queued click can outlive a rejoin or a zoom change.
                    // Don't let it bubble through to a replacement terminal.
                    cx.stop_propagation();
                    this.window_active = workspace_active(_window);
                    if !this.terminal_motion_allowed() || !this.active_session().is_some_and(|s| {
                        s.panes.get(&id).is_some_and(|p| Arc::ptr_eq(p, &pane))
                            && s.active_tab().is_some_and(|t| t.presents_pane(id))
                    }) {
                        return;
                    }
                    let Some(focus) = this.focused_pane().map(|p| p.id) else {
                        return;
                    };
                    let h = pane.history();
                    if h.range == 0 {
                        return;
                    }
                    this.cancel_interrupted_terminal();
                    this.begin_history_browse(id);
                    let track = Track::new(b.top().into(), b.size.height.into(), h);
                    let y = f32::from(e.position.y);
                    if e.modifiers.alt {
                        pane.scroll_to(track.offset(y, track.height / 2., h));
                    } else if y < track.top || y > track.top + track.height {
                        pane.scroll_to(h.page(y < track.top));
                    } else {
                        #[cfg(windows)]
                        this.watch_terminal_press(MouseButton::Left, _window, cx);
                        this.scroller.dragging = Some(Drag {
                            pane: Arc::downgrade(&pane),
                            id,
                            bounds: bounds.clone(),
                            original: b,
                            focus,
                            last_y: e.position.y,
                            grab: y - track.top,
                        });
                    }
                    cx.notify();
                }),
            )
            .child(
                gpui::canvas(
                    move |b, _, _| frame.set(b),
                    move |b, _, w, _| {
                        if running {
                            w.request_animation_frame();
                        }
                        if alpha <= 0. {
                            return;
                        }
                        let track = Track::new(b.top().into(), b.size.height.into(), h);
                        let shade = if dark { 1. } else { 0. };
                        let width = px(5. + 3. * progress);
                        if progress > 0. {
                            w.paint_quad(gpui::fill(b, hsla(0., 0., shade, 0.055 * progress)));
                        }
                        let knob = Bounds::new(
                            point(b.right() - px(2.) - width, px(track.top)),
                            size(width, px(track.height)),
                        );
                        let ink = if tracking {
                            0.62
                        } else {
                            0.32 + 0.14 * progress
                        };
                        w.paint_quad(
                            gpui::fill(knob, hsla(0., 0., shade, ink * alpha))
                                .corner_radii(width / 2.),
                        );
                    },
                )
                .absolute()
                .w(px(RAIL))
                .right_0()
                .top(px(top))
                .bottom(px(vertical)),
            )
            .when(hot || alpha > 0., |d| {
                d.child(self.block_terminal_drop(
                    div().absolute().right_0().w(px(RAIL)).top(px(top)).bottom(px(vertical))
                        .cursor_default()
                        .on_mouse_down(MouseButton::Right, |_, _, cx| cx.stop_propagation())
                        .on_mouse_down(MouseButton::Middle, |_, _, cx| cx.stop_propagation()),
                ))
            });
        Some((sensor.into_any_element(), rail))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn page_overlap_knob_and_absolute_position() {
        let mut h = History {
            range: 171,
            visible: 29,
            ..Default::default()
        };
        assert_eq!(h.page(true), 28);
        assert_eq!(h.page(false), 0);
        for offset in 0..=h.range {
            h.offset = offset;
            let t = Track::new(50., 504., h);
            assert_eq!(t.height, 72.5);
            assert_eq!(t.offset(t.top + 8., 8., h), offset);
            assert_eq!(t.offset(-1., 0., h), 171);
            assert_eq!(t.offset(800., 0., h), 0);
        }
        let t = Track::new(50., 9., h);
        assert!(t.height <= 9. && t.travel == 0.);
        h.offset = 81;
        assert_eq!(t.offset(54., 2., h), 81);
    }

    #[test]
    fn drag_tracks_the_final_pointer_and_live_history_growth() {
        let mut h = History {
            range: 100,
            visible: 50,
            offset: 0,
            fraction: 0.,
        };
        let a = Track::new(100., 304., h);
        assert_eq!(a.offset(252., 50., h), 50);
        h.range = 250;
        let b = Track::new(100., 304., h);
        assert_eq!(b.offset(277., 50., h), 125);
        assert_eq!(b.offset(800., 50., h), 0);
        assert_eq!(b.offset(-10., 50., h), 250);
    }
    #[test]
    fn hover_animation_continues_from_interrupted_width() {
        let mut a = Animation::default();
        let t = Instant::now();
        assert_eq!(a.sample(true, true, t), (0., true));
        let mid = t + Duration::from_millis(65);
        let width = a.sample(true, true, mid).0;
        assert!(width > 0. && width < 1.);
        assert_eq!(a.sample(false, true, mid).0, width);
        assert_eq!(a.sample(false, false, mid), (0., false));
    }
}
