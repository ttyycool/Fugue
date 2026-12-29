//! Both completion lists have fixed-height rows and grow up from the card.
//! The indicator follows their actual scroll handles, including touchpad input.
use super::*;

pub(super) const ROW: f32 = 30.;
const HOLD: Duration = Duration::from_millis(650);
const FADE: f32 = 0.20;

pub(super) fn capacity(above_card: f32) -> usize {
    // Header, gap above the card and two six-point menu insets.
    ((above_card - column::HEADER - 4. - 8. - 12.) / ROW).floor().clamp(1., 8.) as usize
}

pub(super) struct List {
    pub id: Uuid,
    pub count: usize,
    pub selected: usize,
    pub handle: ScrollHandle,
}

#[derive(Clone, Copy)]
struct Thumb {
    top: f32,
    size: f32,
    travel: f32,
    limit: f32,
}
impl Thumb {
    fn new(count: usize, rows: usize, y: f32) -> Option<Self> {
        if count <= rows || rows == 0 {
            return None;
        }
        let track = ROW * rows as f32 - 4.;
        let size = (track * rows as f32 / count as f32).max(18.);
        let travel = track - size;
        let limit = ROW * (count - rows) as f32;
        let top = travel * (-y / limit).clamp(0., 1.);
        Some(Self { top, size, travel, limit })
    }

    fn offset(self, dy: f32) -> f32 {
        -self.limit * ((self.top + dy) / self.travel).clamp(0., 1.)
    }
}

fn reveal(selected: usize, rows: usize, y: f32) -> f32 {
    let top = selected as f32 * ROW;
    y.clamp(-top, ROW * (rows - 1) as f32 - top)
}

#[derive(Default)]
pub(super) struct Indicator {
    list: Option<List>,
    rows: usize,
    y: f32,
    grip: Option<(Thumb, Pixels)>,
    last_move: Option<Instant>,
    timer: Option<gpui::Task<()>>,
}

impl Indicator {
    pub(super) fn height(&self) -> Pixels {
        px(ROW * self.list.as_ref().map_or(0, |list| list.count.min(self.rows)) as f32)
    }

    fn show(&mut self, cx: &mut Context<Agents>) {
        self.last_move = Some(Instant::now());
        self.timer = Some(cx.spawn(async move |weak, cx| {
            cx.background_executor().timer(HOLD).await;
            let _ = weak.update(cx, |_, cx| cx.notify());
        }));
    }

    pub(super) fn sync(&mut self, list: Option<List>, rows: usize, cx: &mut Context<Agents>) {
        let Some(list) = list else {
            *self = Self::default();
            return;
        };
        let changed = self.list.as_ref().is_none_or(|old| list.id != old.id);
        if changed {
            *self = Self::default();
        }
        let mut y = f32::from(list.handle.offset().y);
        let limit = list.count.saturating_sub(rows) as f32 * ROW;
        let mut next = y.clamp(-limit, 0.);
        if rows != self.rows || self.list.as_ref().is_none_or(|old| {
            old.selected != list.selected || old.count != list.count
        }) {
            self.grip = None;
            next = reveal(list.selected, rows, next);
        }
        if next != y {
            y = next;
            list.handle.set_offset(gpui::point(px(0.), px(y)));
        }
        if y != self.y && self.grip.is_none() && limit > 0. {
            self.show(cx);
        }
        self.y = y;
        self.rows = rows;
        self.list = Some(list);
    }

    pub(super) fn drag(&mut self, e: &MouseMoveEvent, cx: &mut Context<Agents>) -> bool {
        if e.pressed_button != Some(MouseButton::Left) {
            return self.release(cx);
        }
        self.move_to(e.position.y)
    }

    fn move_to(&self, position: Pixels) -> bool {
        let (Some((thumb, origin)), Some(list)) = (self.grip, &self.list) else {
            return false;
        };
        let y = thumb.offset((position - origin).into());
        list.handle.set_offset(gpui::point(px(0.), px(y)));
        true
    }

    // The popup occludes the window's bubbling handlers. Capture a held
    // thumb even over another row or outside the popup, without starting
    // a row press. Windows may coalesce the last move before mouse-up.
    fn capture(id: Uuid, cx: &Context<Agents>) -> impl IntoElement {
        let movement = cx.listener(move |v, e: &MouseMoveEvent, _, cx| {
            let bar = &mut v.composer.indicator;
            if bar.list.as_ref().is_some_and(|list| list.id == id) && bar.drag(e, cx) {
                cx.stop_propagation();
                cx.notify();
            }
        });
        let up = cx.listener(move |v, e: &gpui::MouseUpEvent, _, cx| {
            let bar = &mut v.composer.indicator;
            if bar.list.as_ref().is_some_and(|list| list.id == id) && bar.move_to(e.position.y) {
                bar.release(cx);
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

    pub(super) fn release(&mut self, cx: &mut Context<Agents>) -> bool {
        if self.grip.take().is_none() {
            return false;
        }
        self.show(cx);
        true
    }

    pub(super) fn render(
        &self,
        p: Palette,
        animate: bool,
        w: &mut Window,
        cx: &Context<Agents>,
    ) -> Option<gpui::AnyElement> {
        let list = self.list.as_ref()?;
        let id = list.id;
        let thumb = Thumb::new(list.count, self.rows, self.y)?;
        let held = self.grip.is_some();
        let age = self.last_move?.elapsed();
        let alpha = if held {
            0.68
        } else if age < HOLD {
            0.48
        } else {
            let remaining = 1. - (age - HOLD).as_secs_f32() / FADE;
            if !animate || remaining <= 0. {
                return None;
            }
            w.request_animation_frame();
            0.48 * remaining
        };
        let ink = if p.canvas.l < 0.5 { gpui::white() } else { gpui::black() };
        Some(div()
            .absolute()
            .right(px(1.))
            .top(px(7. + thumb.top))
            .w(px(10.))
            .h(px(thumb.size))
            .px(px(if held { 1. } else { 2.5 }))
            .block_mouse_except_scroll()
            .child(div().size_full().rounded_full().bg(ink.opacity(alpha)))
            .child(Self::capture(id, cx))
            .on_mouse_down(MouseButton::Left, cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                cx.stop_propagation();
                let bar = &mut v.composer.indicator;
                if bar.list.as_ref().is_some_and(|list| list.id == id) {
                    bar.grip = Some((thumb, e.position.y));
                    cx.notify();
                }
            }))
            .into_any_element())
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn completion_thumb(&self) -> (f32, f32, f32, bool) {
        let bar = &self.composer.indicator;
        let list = bar.list.as_ref().expect("completion popup");
        let bounds = list.handle.bounds();
        let offset = f32::from(list.handle.offset().y);
        let thumb = Thumb::new(list.count, bar.rows, offset).expect("scrollable popup");
        (
            f32::from(bounds.right()),
            f32::from(bounds.top()) + 2. + thumb.top + thumb.size * 0.5,
            offset,
            bar.grip.is_some(),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn completion_rows_fit_above_the_card_and_keep_the_selection_visible() {
        assert_eq!(capacity(600.), 8);
        assert_eq!(capacity(308.), 8);
        assert_eq!(capacity(307.), 7);
        assert_eq!(capacity(20.), 1);
        assert_eq!(reveal(3, 4, 0.), 0.);
        assert_eq!(reveal(4, 4, 0.), -30.);
        assert_eq!(reveal(4, 4, -48.), -48.);
        assert_eq!(reveal(0, 4, -48.), 0.);
        assert_eq!(reveal(49, 8, 0.), -1260.);
    }

    #[test]
    fn final_pointer_position_uses_the_original_grab_even_after_a_repaint() {
        let grip = Thumb::new(16, 8, -240.).unwrap();
        assert!((grip.offset(-59.) + 120.).abs() < 0.01);
        assert_eq!(grip.offset(-135.), 0.);
        assert_eq!(grip.offset(20.), -240.);
    }

    #[test]
    fn dragging_reaches_both_ends_even_with_a_minimum_thumb() {
        assert!(Thumb::new(8, 8, 0.).is_none());
        for (count, rows) in [(9, 8), (50, 4), (500, 1)] {
            let bar = Thumb::new(count, rows, -15.).unwrap();
            assert!(bar.size >= 18.);
            assert!((bar.offset(0.) + 15.).abs() < 0.01);
            assert_eq!(bar.offset(-500.), 0.);
            assert_eq!(bar.offset(500.), -bar.limit);
        }
    }
}
