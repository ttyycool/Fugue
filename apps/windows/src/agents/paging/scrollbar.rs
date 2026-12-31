//! Overlay the transcript after placement so the thumb includes any rows
//! measured during this frame, including the first scroll to the bottom.
use super::*;

const PAD: f32 = 2.;
const WIDTH: f32 = 13.;
const SETTLE: Duration = Duration::from_millis(450);

struct Thumb {
    top: f32,
    height: f32,
    travel: f32,
    limit: f32,
}

impl Thumb {
    fn new(view: f32, limit: f32, offset: f32) -> Option<Self> {
        let track = view - 2. * PAD;
        if limit <= 0. || track <= 22. {
            return None;
        }
        let height = (track * view / (view + limit)).max(22.);
        let travel = track - height;
        (travel > 0.).then_some(Self {
            top: PAD + travel * (-offset / limit).clamp(0., 1.),
            height,
            travel,
            limit,
        })
    }

    fn read(scroll: &ScrollHandle) -> Option<Self> {
        Self::new(
            scroll.bounds().size.height.into(),
            scroll.max_offset().height.into(),
            scroll.offset().y.into(),
        )
    }

    fn drag(&self, y: f32, grab: f32) -> f32 {
        // The estimated length changes as history enters the viewport.
        // Keep the same fraction of the thumb under the pointer.
        -self.limit * ((y - PAD - grab * self.height) / self.travel).clamp(0., 1.)
    }
}

#[derive(Default)]
pub(super) struct Bar {
    grip: Option<(Rc<Cell<bool>>, f32)>,
    width: Option<f32>,
    reveal: Option<Instant>,
    timer: settings_line::DeadlineTimer,
}

impl Bar {
    pub(super) fn release(&mut self) {
        if let Some((live, _)) = self.grip.take() {
            live.set(false);
        }
    }

    fn held(&self) -> bool {
        self.grip.as_ref().is_some_and(|(live, _)| live.get())
    }

    fn opacity(
        &mut self,
        width: f32,
        motion: Motion,
        w: &mut Window,
        cx: &mut Context<Agents>,
    ) -> f32 {
        let now = Instant::now();
        if self
            .width
            .replace(width)
            .is_some_and(|old| (old - width).abs() > 0.5)
        {
            self.release();
            self.reveal = Some(now + SETTLE);
            self.timer.schedule(self.reveal, cx);
        }
        let Some(start) = self.reveal else { return 1. };
        if now < start {
            return 0.;
        }
        let t = (now - start).as_secs_f32() / 0.18;
        if t < 1. && motion != Motion::Off && !crate::config::reduce_motion() {
            w.request_animation_frame();
            Motion::ease_in_out(t)
        } else {
            self.reveal = None;
            1.
        }
    }
}

impl Conversation {
    pub(in crate::workspace_view::deck) fn release_scrollbar(&mut self) {
        self.reading.bar.release();
    }

    fn press_bar(&mut self, y: Pixels, w: &Window, cx: &mut Context<Agents>) -> bool {
        let Some(thumb) = Thumb::read(&self.scroll) else {
            return false;
        };
        self.reader_input();
        self.reading.restore.set(None);
        let bounds = self.scroll.bounds();
        let y = f32::from(y - bounds.top());
        let grab = (y - thumb.top) / thumb.height;
        if (0. ..=1.).contains(&grab) {
            let live = Rc::new(Cell::new(true));
            #[cfg(windows)]
            settings_switch::watch_button_capture(&live, w, cx);
            self.reading.bar.grip = Some((live, grab));
        } else {
            let mut offset = self.scroll.offset();
            let page = bounds.size.height;
            offset.y =
                (offset.y + if grab < 0. { page } else { -page }).clamp(-px(thumb.limit), px(0.));
            self.scroll.set_offset(offset);
        }
        true
    }

    fn drag_bar(&mut self, y: Pixels, finish: bool) -> bool {
        let Some((live, grab)) = &self.reading.bar.grip else {
            return false;
        };
        if !live.get() {
            self.release_scrollbar();
            return false;
        }
        if let Some(thumb) = Thumb::read(&self.scroll) {
            let mut offset = self.scroll.offset();
            offset.y = px(thumb.drag((y - self.scroll.bounds().top()).into(), *grab));
            self.scroll.set_offset(offset);
            self.reader_input();
            self.reading.restore.set(None);
        }
        if finish {
            self.release_scrollbar();
        }
        true
    }
}

impl Agents {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn reader_thumb(&self) -> (f32, f32, bool) {
        let scroll = &self.thread.scroll;
        let thumb = Thumb::read(scroll).expect("scrollable transcript");
        (
            f32::from(scroll.bounds().right()) - 11.,
            f32::from(scroll.bounds().top()) + thumb.top + thumb.height * 0.5,
            self.thread.reading.bar.held(),
        )
    }

    pub(in crate::workspace_view::deck) fn conversation_scrollbar(
        &mut self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let scroll = self.thread.scroll.clone();
        let width = self.thread.bounds.map_or(0., |(width, _)| width);
        let bar = &mut self.thread.reading.bar;
        let alpha = bar.opacity(width, self.motion, w, cx);
        let held = bar.held();
        let movement = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            if e.pressed_button != Some(MouseButton::Left) {
                v.thread.release_scrollbar();
            } else if v.thread.drag_bar(e.position.y, false) {
                cx.stop_propagation();
            }
            cx.notify();
        });
        let up = cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
            if v.thread.drag_bar(e.position.y, true) {
                cx.stop_propagation();
                cx.notify();
            }
        });
        div()
            .id("agents-transcript-scrollbar")
            .absolute()
            .right(px(5.))
            .top_0()
            .bottom_0()
            .w(px(WIDTH))
            .on_hover(cx.listener(|_, _: &bool, _, cx| cx.notify()))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    if alpha > 0. && v.thread.press_bar(e.position.y, w, cx) {
                        cx.stop_propagation();
                        cx.notify();
                    }
                }),
            )
            .child(
                gpui::canvas(
                    |_, _, _| (),
                    move |bounds, _, w, _| {
                        if held {
                            w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                                if phase.capture() {
                                    movement(e, w, cx);
                                }
                            });
                            w.on_mouse_event(move |e: &gpui::MouseUpEvent, phase, w, cx| {
                                if phase.capture() && e.button == MouseButton::Left {
                                    up(e, w, cx);
                                }
                            });
                        }
                        let Some(thumb) = Thumb::read(&scroll) else {
                            return;
                        };
                        let hot = bounds.contains(&w.mouse_position());
                        let width = if held || hot { 9. } else { 6. };
                        let opacity = if held {
                            0.62
                        } else if hot {
                            0.48
                        } else {
                            0.32
                        };
                        let rect = gpui::Bounds::new(
                            gpui::point(
                                bounds.right() - px(width + PAD),
                                bounds.top() + px(thumb.top),
                            ),
                            gpui::size(px(width), px(thumb.height)),
                        );
                        w.paint_quad(
                            gpui::fill(rect, p.ink.opacity(opacity * alpha))
                                .corner_radii(px(width / 2.)),
                        );
                    },
                )
                .size_full(),
            )
    }
}

// Inspector and auxiliary views scroll independently of transcript following.
// Paint from the handle's final bounds, including uniform-list viewports.
#[derive(Clone, Copy)]
pub(in crate::workspace_view::deck) enum Axis {
    Vertical,
    Horizontal,
}
impl Axis {
    fn coordinate(self, p: gpui::Point<Pixels>) -> f32 {
        match self {
            Self::Vertical => p.y.into(),
            Self::Horizontal => p.x.into(),
        }
    }
    fn thumb(self, sc: &ScrollHandle) -> Option<Thumb> {
        let b = sc.bounds().size;
        let limit = sc.max_offset();
        let (size, max) = match self {
            Self::Vertical => (b.height, limit.height),
            Self::Horizontal => (b.width, limit.width),
        };
        Thumb::new(size.into(), max.into(), self.coordinate(sc.offset()))
    }
    fn rect(
        self,
        b: gpui::Bounds<Pixels>,
        start: f32,
        len: f32,
        width: f32,
        pad: f32,
    ) -> gpui::Bounds<Pixels> {
        let edge = px(pad + width);
        let (pos, size) = match self {
            Self::Vertical => (
                gpui::point(b.right() - edge, b.top() + px(start)),
                gpui::size(px(width), px(len)),
            ),
            Self::Horizontal => (
                gpui::point(b.left() + px(start), b.bottom() - edge),
                gpui::size(px(len), px(width)),
            ),
        };
        gpui::Bounds::new(pos, size)
    }
    fn set(self, scroll: &ScrollHandle, value: f32) {
        let mut pos = scroll.offset();
        match self {
            Self::Vertical => pos.y = px(value),
            Self::Horizontal => pos.x = px(value),
        }
        scroll.set_offset(pos);
    }
}

pub(in crate::workspace_view::deck) struct Drag {
    live: Rc<Cell<bool>>,
    scroll: ScrollHandle,
    axis: Axis,
    grab: f32,
}
impl Drag {
    fn update(&self, p: gpui::Point<Pixels>) {
        if self.live.get() {
            if let Some(t) = self.axis.thumb(&self.scroll) {
                let at = self.axis.coordinate(p - self.scroll.bounds().origin);
                self.axis.set(&self.scroll, t.drag(at, self.grab));
            }
        }
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn rail_capture(
        &self,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let movement = cx.listener(|v, e: &MouseMoveEvent, _, cx| {
            if let Some(drag) = &v.rail {
                if drag.live.get() && e.pressed_button == Some(MouseButton::Left) {
                    drag.update(e.position);
                    cx.stop_propagation();
                } else {
                    v.rail = None;
                }
                cx.notify();
            }
        });
        let up = cx.listener(|v, e: &gpui::MouseUpEvent, _, cx| {
            if let Some(drag) = v.rail.take() {
                drag.update(e.position);
                cx.stop_propagation();
                cx.notify();
            }
        });
        gpui::canvas(
            |_, _, _| (),
            move |_, _, w, _| {
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if phase.capture() {
                        movement(e, w, cx);
                    }
                });
                w.on_mouse_event(move |e: &gpui::MouseUpEvent, phase, w, cx| {
                    if phase.capture() && e.button == MouseButton::Left {
                        up(e, w, cx);
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }

    pub(in crate::workspace_view::deck) fn rail(
        scroll: &ScrollHandle,
        axis: Axis,
        p: Palette,
        cx: &Context<Self>,
    ) -> impl IntoElement {
        let sc = scroll.clone();
        let press = cx.listener(move |v, e: &MouseDownEvent, w, cx| {
            let Some(t) = axis.thumb(&sc) else { return };
            let at = axis.coordinate(e.position - sc.bounds().origin);
            let grab = (at - t.top) / t.height;
            if (0. ..=1.).contains(&grab) {
                let live = Rc::new(Cell::new(true));
                #[cfg(windows)]
                settings_switch::watch_button_capture(&live, w, cx);
                v.rail = Some(Drag {
                    live,
                    axis,
                    grab,
                    scroll: sc.clone(),
                });
            } else {
                let page = t.height + t.travel + PAD * 2.;
                let y = axis.coordinate(sc.offset()) + if grab < 0. { page } else { -page };
                axis.set(&sc, y.clamp(-t.limit, 0.));
            }
            cx.stop_propagation();
            cx.notify();
        });
        let sc = scroll.clone();
        gpui::canvas(
            move |_, w, _| {
                let t = axis.thumb(&sc)?;
                let b = sc.bounds();
                let area = axis.rect(b, 0., t.height + t.travel, 12., 0.);
                let hit = w.insert_hitbox(area, Default::default());
                Some((t, b, hit))
            },
            move |_, state, w, _| {
                let Some((t, b, hit)) = state else { return };
                let hot = hit.is_hovered(w);
                let width = if hot { 8. } else { 5. };
                let rect = axis.rect(b, t.top, t.height, width, PAD);
                w.paint_quad(
                    gpui::fill(rect, p.ink.opacity(if hot { 0.54 } else { 0.34 }))
                        .corner_radii(px(width / 2.)),
                );
                let hover = hit.clone();
                w.on_mouse_event(move |_: &MouseMoveEvent, phase, w, _| {
                    if phase.capture() && hot != hover.is_hovered(w) {
                        w.refresh();
                    }
                });
                w.on_mouse_event(move |e: &MouseDownEvent, phase, w, cx| {
                    if phase.capture()
                        && e.button == MouseButton::Left
                        && hit.bounds.contains(&e.position)
                        && hit.is_hovered(w)
                    {
                        press(e, w, cx);
                    }
                });
            },
        )
        .absolute()
        .inset_0()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_overflow_has_a_thumb_and_both_ends_are_reachable() {
        assert!(Thumb::new(600., 0., 0.).is_none());
        assert!(Thumb::new(20., 10., 0.).is_none());
        let thumb = Thumb::new(600., 600., -300.).unwrap();
        assert_eq!((thumb.top, thumb.height), (151., 298.));
        assert_eq!(thumb.drag(300., 0.5), -300.);
        assert_eq!(thumb.drag(-20., 0.5), 0.);
        assert_eq!(thumb.drag(800., 0.5), -600.);
        let end = Thumb::new(600., 90_000., -90_000.).unwrap();
        assert_eq!(end.height, 22.);
        assert_eq!(end.top + end.height, 598.);
    }

    #[test]
    fn inspector_tracks_use_their_own_viewport_and_axis() {
        let b = gpui::Bounds::new(
            gpui::point(px(30.), px(50.)),
            gpui::size(px(400.), px(200.)),
        );
        let v = Axis::Vertical.rect(b, 12., 60., 5., PAD);
        let h = Axis::Horizontal.rect(b, 12., 60., 5., PAD);
        assert_eq!(v.origin, gpui::point(px(423.), px(62.)));
        assert_eq!(h.origin, gpui::point(px(42.), px(243.)));
        let scroll = ScrollHandle::default();
        Axis::Vertical.set(&scroll, -190.);
        Axis::Horizontal.set(&scroll, -70.);
        assert_eq!(scroll.offset(), gpui::point(px(-70.), px(-190.)));
    }

    #[test]
    fn drag_recomputes_the_range_as_history_is_measured() {
        for limit in [100., 3000., 100_000.] {
            let thumb = Thumb::new(600., limit, -limit / 4.).unwrap();
            let pointer = thumb.top + 0.75 * thumb.height;
            assert!((thumb.drag(pointer, 0.75) + limit / 4.).abs() < 0.01);
        }
    }
}
