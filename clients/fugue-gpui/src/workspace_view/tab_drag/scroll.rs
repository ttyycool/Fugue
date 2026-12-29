//! NativeTabStrip scrolling. Store offsets in document points, with a
//! positive offset moving the document left (above) or up (sidebar).
use super::*;
use gpui::{Bounds, ScrollHandle};

fn position(handle: &ScrollHandle, vertical: bool) -> f32 {
    let p = handle.offset();
    -f32::from(if vertical { p.y } else { p.x })
}
fn set(handle: &ScrollHandle, vertical: bool, offset: f32) -> bool {
    let max = handle.max_offset();
    let limit = f32::from(if vertical { max.height } else { max.width }).max(0.);
    let next = offset.clamp(0., limit);
    if (next - position(handle, vertical)).abs() < 0.01 {
        return false;
    }
    let mut p = handle.offset();
    if vertical {
        p.y = px(-next)
    } else {
        p.x = px(-next)
    }
    handle.set_offset(p);
    true
}
// NativeTabStrip uses 20 document points per line, independent of the
// terminal font. A sideways swipe only scrolls the horizontal strip.
fn wheel_movement(vertical: bool, delta: ScrollDelta) -> f32 {
    let delta = delta.pixel_delta(px(20.));
    let movement = if vertical || delta.x == px(0.) { delta.y } else { delta.x };
    let movement = f32::from(movement);
    if movement.is_finite() { movement } else { 0. }
}

fn speed(p: f32, length: f32) -> f32 {
    if p < 30. {
        -420. * ((30. - p) / 30.).min(1.)
    } else if p > length - 30. {
        420. * ((p - length + 30.) / 30.).min(1.)
    } else {
        0.
    }
}
fn span(b: Bounds<Pixels>, vertical: bool) -> (f32, f32) {
    if vertical {
        (b.top().into(), b.bottom().into())
    } else {
        (b.left().into(), b.right().into())
    }
}
fn reveal_offset(offset: f32, min: f32, max: f32, length: f32, trailing: bool) -> f32 {
    if trailing {
        return max - length;
    }
    offset.max(max - length).min(min)
}

#[derive(Clone, Copy)]
struct Selection {
    id: Uuid,
    index: usize,
    vertical: bool,
    start: f32,
    end: f32,
    length: f32,
    offset: f32,
    visible: bool,
}
#[derive(Default)]
pub(super) struct Reveal {
    last: Option<Selection>,
    manual: Option<(bool, Uuid, usize)>,
    pub(super) pending: bool,
}

impl Reveal {
    // NativeTabStrip suspends selection scrolling from mouse-down, before
    // the five-point lift threshold. Keep one measurement pending even if
    // the pointer stays still and releasing it causes no new layout.
    fn take_pending(&mut self, held: bool) -> bool {
        !held && std::mem::take(&mut self.pending)
    }
}

impl FugueWorkspace {
    fn strip_scroll(&self, vertical: bool) -> &ScrollHandle {
        if vertical {
            &self.session_headers.scroll
        } else {
            &self.tab_drag.top
        }
    }

    fn selected_strip_row(&self, vertical: bool) -> Option<(bool, Uuid, usize)> {
        let session = self.active_session()?;
        let id = session.selected_tab;
        let index = if vertical {
            self.tab_drag.sidebar_order.iter().position(|&tab| tab == id)?
        } else {
            session.tabs.iter().position(|tab| tab.id == id)?
        };
        Some((vertical, id, index))
    }

    pub(in crate::workspace_view) fn scroll_tab_strip(
        &mut self,
        vertical: bool,
        event: &ScrollWheelEvent,
        cx: &mut Context<Self>,
    ) {
        cx.stop_propagation();
        // Ignore magnification before it can cancel a pending selection
        // reveal, change the insertion point, or update the scroll offset.
        let Some(delta) = crate::chrome::wheel_input(event).scroll_delta(event) else { return };
        let movement = wheel_movement(vertical, delta);
        if movement == 0. { return; }
        let handle = self.strip_scroll(vertical);
        let moved = set(handle, vertical, position(handle, vertical) - movement);
        if let Some(track) = self.tab_drag.track.as_ref() {
            if moved && track.lifted && track.vertical == vertical {
                self.update_tab_drag(track.pointer, cx);
            }
        } else {
            // A wheel event may precede the first measurement of a new
            // selection. Cancel its deferred reveal, never the next tab's.
            self.tab_drag.reveal.manual = self.selected_strip_row(vertical);
            self.tab_drag.reveal.pending = false;
        }
        // Schedule a fresh measurement even for an outward wheel at an
        // edge, so the manual override cannot survive into a later resize.
        cx.notify();
    }

    pub(super) fn tab_position(&self, vertical: bool) -> f32 {
        position(self.strip_scroll(vertical), vertical)
    }

    // Read the frames measured during the last layout, never the translated
    // frames of an animated reorder. A wheel scroll may hide the selection.
    pub(super) fn reveal_tab(&mut self) -> bool {
        if !self.tab_drag.reveal.take_pending(self.tab_input.pending()) {
            return false;
        }
        let vertical = self.prefs.tab_style.is_sidebar();
        // Measure the real space between the session name and the toolbar.
        // Both can change without a window resize.
        if !vertical {
            if let Some(frame) = self.pane_drag.cards.frame(self.active_session) {
                let width = f32::from(frame.size.width);
                if self.tab_drag.available != Some(width) {
                    self.tab_drag.available = Some(width);
                    return true;
                }
            }
        }

        if self.tab_drag.incoming.is_some()
            || self.session_headers.moving()
            || (vertical && !self.prefs.sidebar_visible)
        {
            return false;
        }
        let Some((_, id, index)) = self.selected_strip_row(vertical) else {
            // A filter or disclosure removed the selection. Reset once,
            // leaving subsequent manual wheel movements alone.
            self.tab_drag.reveal.manual = None;
            return self.tab_drag.reveal.last.take().is_some()
                && set(self.strip_scroll(vertical), vertical, 0.);
        };
        let Some(frame) = self.close_anchors.frame(id) else {
            return false;
        };
        let handle = self.strip_scroll(vertical);
        let (a, b) = span(handle.bounds(), vertical);
        let length = b - a;
        if length <= 0. {
            return false;
        }
        let offset = position(handle, vertical);
        let (left, right) = span(frame, vertical);
        let inset = if vertical { 0. } else { 3. };
        let row_start = left - a + offset - inset;
        let mut start = row_start;
        let end = right - a + offset + inset;
        if vertical {
            if let Some(header) = self.close_anchors.frame(self.active_session) {
                let top = f32::from(header.top()) - a + offset;
                let gap = left - f32::from(header.bottom());
                if (-0.5..8.).contains(&gap) && end - top <= length {
                    start = start.min(top);
                }
            }
        }
        let last = self.tab_drag.reveal.last;
        let selected = last.is_none_or(|p| (p.vertical, p.id, p.index) != (vertical, id, index));
        let layout = last.is_some_and(|p| {
            p.visible
                && ((p.length - length).abs() > 0.5
                    || ((p.offset - offset).abs() < 0.5
                        && ((p.start - start).abs() > 0.5 || (p.end - end).abs() > 0.5)))
        });
        let manual = self.tab_drag.reveal.manual == Some((vertical, id, index));
        let changed = !manual && (selected || layout)
            && set(
                handle,
                vertical,
                reveal_offset(offset, start, end, length, selected && !vertical),
            );
        let offset = position(handle, vertical);
        self.tab_drag.reveal.manual = None;
        self.tab_drag.reveal.last = Some(Selection {
            id,
            index,
            vertical,
            start,
            end,
            length,
            offset,
            // The optional header extends the reveal target only. It does
            // not make a fully visible tab disappear from visibility tracking.
            visible: row_start >= offset - 1. && end <= offset + length + 1.,
        });
        changed
    }

    pub(super) fn scroll_dragged_tab(&mut self, now: Instant) -> bool {
        let Some(t) = self.tab_drag.track.as_mut() else {
            return false;
        };
        let elapsed = now
            .saturating_duration_since(t.tick)
            .as_secs_f32()
            .min(0.05);
        t.tick = now;
        if !t.lifted || self.tab_drag.outgoing.is_some() || matches!(t.target, Target::Detached) {
            return false;
        }
        let vertical = t.vertical;
        let point = t.pointer;
        let handle = self.strip_scroll(vertical);
        let (start, end) = span(handle.bounds(), vertical);
        let p = f32::from(if vertical { point.y } else { point.x });
        let delta = speed(p - start, end - start) * elapsed;
        delta != 0. && set(handle, vertical, position(handle, vertical) + delta)
    }
}

// NativeTabStrip's two smoothstep edge masks, painted over the scroll
// viewport. The fade never takes mouse events away from the tabs.
pub(in crate::workspace_view) fn fade(
    handle: &ScrollHandle,
    surface: gpui::Hsla,
) -> impl IntoElement {
    let scroll = handle.clone();
    gpui::canvas(
        |_, _, _| (),
        move |_, _, window, _| {
            let b = scroll.bounds();
            let width = (f32::from(b.size.width) * 0.5).min(20.);
            if width <= 0. {
                return;
            }
            let offset = position(&scroll, false);
            let overflow = f32::from(scroll.max_offset().width);
            for trailing in [false, true] {
                if (if trailing { overflow - offset } else { offset }) <= 0.5 {
                    continue;
                }
                let base = if trailing {
                    b.right() - px(width)
                } else {
                    b.left()
                };
                let color = |t: f32| {
                    let smooth = t * t * (3. - 2. * t);
                    gpui::Hsla {
                        a: if trailing { smooth } else { 1. - smooth },
                        ..surface
                    }
                };
                for i in 0..8 {
                    let a = i as f32 / 8.;
                    let z = (i + 1) as f32 / 8.;
                    let l = base + px(width * a);
                    let r = base + px(width * z);
                    let gradient = gpui::linear_gradient(
                        90.,
                        gpui::linear_color_stop(color(a), 0.),
                        gpui::linear_color_stop(color(z), 1.),
                    );
                    window.paint_quad(gpui::fill(
                        Bounds::new(gpui::point(l, b.top()), gpui::size(r - l, b.size.height)),
                        gradient,
                    ));
                }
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
    fn pending_press_defers_reveal_until_release_or_cancel() {
        let mut reveal = Reveal::default();
        let mut input = tab_input::State::default();
        let owner = Uuid::new_v4();
        let id = Uuid::new_v4();
        let begin = |input: &mut tab_input::State| {
            assert!(input.tab_down(id, Default::default(), Some((owner, vec![id])), None));
        };
        for cancel in [false, true] {
            begin(&mut input);
            reveal.pending = true;
            assert!(!reveal.take_pending(input.pending()));
            assert!(!reveal.take_pending(input.pending()));
            if cancel {
                input.cancel_press();
            } else {
                input.release();
            }
            assert!(reveal.take_pending(input.pending()));
            assert!(!reveal.take_pending(input.pending()));
        }
        // Rows that only select (for example a filtered result) never
        // acquire reordering, so their reveal still runs immediately.
        assert!(input.tab_down(id, Default::default(), None, None));
        reveal.pending = true;
        assert!(reveal.take_pending(input.pending()));
    }

    #[test]
    fn wheel_axes_and_line_scale_follow_native_tab_strip() {
        let diagonal = ScrollDelta::Lines(gpui::point(2.5, -3.));
        assert_eq!(wheel_movement(false, diagonal), 50.);
        assert_eq!(wheel_movement(true, diagonal), -60.);
        let vertical = ScrollDelta::Lines(gpui::point(0., 1.));
        assert_eq!(wheel_movement(false, vertical), 20.);
        let horizontal = ScrollDelta::Pixels(gpui::point(px(-14.75), px(0.)));
        assert_eq!(wheel_movement(true, horizontal), 0.);
        assert_eq!(wheel_movement(false, horizontal), -14.75);
        let vertical = ScrollDelta::Pixels(gpui::point(px(0.), px(1.25)));
        assert_eq!(wheel_movement(false, vertical), 1.25);
        assert_eq!(wheel_movement(true, vertical), 1.25);
        assert_eq!(wheel_movement(true, ScrollDelta::Lines(gpui::point(0., f32::NAN))), 0.);
    }
    #[test]
    fn pinch_never_reaches_either_strip_or_reprojects_a_real_pixel_swipe() {
        let mut event = ScrollWheelEvent {
            delta: ScrollDelta::Pixels(gpui::point(px(5.5), px(-7.25))),
            ..Default::default()
        };
        event.modifiers.control = true;
        assert!(crate::chrome::wheel_input(&event).scroll_delta(&event).is_none());
        event.modifiers.control = false;
        event.modifiers.shift = true;
        let delta = crate::chrome::wheel_input(&event).scroll_delta(&event).unwrap();
        assert_eq!(wheel_movement(true, delta), -7.25);
        assert_eq!(wheel_movement(false, delta), 5.5);
    }

    #[test]
    fn edge_speed_is_linear_inside_thirty_points_and_bounded() {
        for (x, rate) in [
            (-1., -420.),
            (0., -420.),
            (15., -210.),
            (30., 0.),
            (99., 0.),
            (170., 0.),
            (185., 210.),
            (202., 420.),
        ] {
            assert_eq!(speed(x, 200.), rate);
        }
    }
    #[test]
    fn above_trails_but_sidebar_only_reveals_the_near_edge() {
        assert_eq!(reveal_offset(100., 200., 266., 180., true), 86.);
        assert_eq!(reveal_offset(100., 200., 266., 180., false), 100.);
        assert_eq!(reveal_offset(100., 20., 86., 180., false), 20.);
        assert_eq!(reveal_offset(100., 266., 332., 180., false), 152.);
    }
}
