//! Overlay scroll indicator for the task editor and run history.
use super::*;
use gpui::{Pixels, Point, ScrollHandle};
use std::{cell::Cell, rc::Rc};

const HOLD: Duration = Duration::from_millis(550);
const FADE: f32 = 0.20;

#[derive(Clone, Copy)]
struct Thumb {
    top: f32,
    height: f32,
    travel: f32,
    limit: f32,
}

impl Thumb {
    fn new(height: f32, limit: f32, y: f32) -> Option<Self> {
        let track = height - 4.;
        if limit <= 0. || track <= 22. {
            return None;
        }
        let height = (track * height / (height + limit)).max(22.);
        let travel = track - height;
        (travel > 0.).then_some(Self {
            top: 2. + travel * (-y / limit).clamp(0., 1.),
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

    fn moved(self, dy: f32) -> f32 {
        -self.limit * ((self.top - 2. + dy) / self.travel).clamp(0., 1.)
    }
}

struct Grip {
    live: Rc<Cell<bool>>,
    pointer: Pixels,
    start: Thumb,
}

#[derive(Default)]
pub(in crate::workspace_view::server_ui) struct Indicator {
    grip: Option<Grip>,
    hover: bool,
    offset: Pixels,
    changed: Option<Instant>,
    timer: Option<gpui::Task<()>>,
    alpha: f32,
}

fn opacity(age: Duration, animate: bool) -> f32 {
    if age < HOLD {
        1.
    } else if animate {
        (1. - (age - HOLD).as_secs_f32() / FADE).max(0.)
    } else {
        0.
    }
}

impl Indicator {
    pub(in crate::workspace_view::server_ui) fn cancel(&mut self) {
        if let Some(g) = self.grip.take() {
            g.live.set(false);
        }
    }

    pub(super) fn held(&self) -> bool {
        self.grip.as_ref().is_some_and(|g| g.live.get())
    }

    fn near(scroll: &ScrollHandle, p: Point<Pixels>) -> bool {
        let bounds = scroll.bounds();
        bounds.contains(&p) && p.x >= bounds.right() - px(13.)
    }

    pub(super) fn down(
        &mut self,
        scroll: &ScrollHandle,
        p: Point<Pixels>,
        w: &Window,
        cx: &mut Context<FugueWorkspace>,
    ) -> bool {
        self.cancel();
        if !Self::near(scroll, p) {
            return false;
        }
        let Some(start) = Thumb::read(scroll) else {
            return false;
        };
        let y = f32::from(p.y - scroll.bounds().top());
        self.hover = true;
        if y >= start.top && y <= start.top + start.height {
            let live = Rc::new(Cell::new(true));
            #[cfg(windows)]
            settings_switch::watch_button_capture(&live, w, cx);
            self.grip = Some(Grip {
                live,
                pointer: p.y,
                start,
            });
        } else {
            // A track click pages toward the pointer without moving the grabbed edge.
            let mut offset = scroll.offset();
            let page = scroll.bounds().size.height;
            offset.y = (offset.y + if y < start.top { page } else { -page })
                .clamp(-scroll.max_offset().height, px(0.));
            scroll.set_offset(offset);
        }
        true
    }

    pub(super) fn pointer(
        &mut self,
        scroll: &ScrollHandle,
        p: Point<Pixels>,
        finish: bool,
    ) -> bool {
        let near = Self::near(scroll, p);
        let was_hovered = std::mem::replace(&mut self.hover, near);
        let mut changed = was_hovered != near;
        if let Some(grip) = &self.grip {
            // Use the final mouse-up position even when WM_MOUSEMOVE was coalesced.
            if grip.live.get()
                && Thumb::read(scroll).is_some_and(|current| {
                    current.travel == grip.start.travel && current.limit == grip.start.limit
                })
            {
                let mut offset = scroll.offset();
                offset.y = px(grip.start.moved(f32::from(p.y - grip.pointer)));
                scroll.set_offset(offset);
            }
            changed = true;
            if finish {
                self.cancel();
            }
        }
        changed
    }

    pub(in crate::workspace_view::server_ui) fn advance(
        &mut self,
        scroll: &ScrollHandle,
        window: &Window,
        now: Instant,
        animate: bool,
        cx: &mut Context<FugueWorkspace>,
    ) {
        if !window.is_window_active() || Thumb::read(scroll).is_none() {
            self.cancel();
            *self = Self {
                offset: scroll.offset().y,
                ..Default::default()
            };
            return;
        }
        if !self.held() {
            self.cancel();
        }
        let moved = self.offset != scroll.offset().y;
        self.offset = scroll.offset().y;
        if self.hover || self.held() {
            self.alpha = 1.;
            self.changed = None;
            self.timer = None;
            return;
        }
        if moved || (self.alpha > 0. && self.changed.is_none()) {
            self.changed = Some(now);
            self.timer = Some(cx.spawn(async move |weak, cx| {
                cx.background_executor().timer(HOLD).await;
                let _ = weak.update(cx, |_, cx| cx.notify());
            }));
        }
        if let Some(start) = self.changed {
            let age = now.saturating_duration_since(start);
            self.alpha = opacity(age, animate);
            if self.alpha == 0. {
                self.changed = None;
                self.timer = None;
            } else if age >= HOLD {
                window.request_animation_frame();
            }
        }
    }

    pub(super) fn render(&self, scroll: &ScrollHandle, ink: Hsla) -> Option<gpui::Div> {
        let thumb = Thumb::read(scroll)?;
        if self.alpha == 0. {
            return None;
        }
        let expanded = self.hover || self.held();
        let opacity = if self.held() {
            0.58
        } else if expanded {
            0.44
        } else {
            0.33
        };
        Some(
            div()
                .absolute()
                .right(px(2.))
                .top(px(thumb.top))
                .h(px(thumb.height))
                .w(px(if expanded { 8. } else { 5. }))
                .rounded_full()
                .bg(ink.opacity(opacity * self.alpha)),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn variable_height_history_tracks_the_scroll_range_and_grab_offset() {
        assert!(Thumb::new(345., 0., 0.).is_none());
        assert!(Thumb::new(20., 100., -20.).is_none());
        let t = Thumb::new(344., 344., -86.).unwrap();
        assert_eq!((t.top, t.height), (44.5, 170.));
        assert_eq!(t.moved(0.), -86.);
        assert_eq!(t.moved(-600.), 0.);
        assert_eq!(t.moved(600.), -344.);
        let end = Thumb::new(344., 9000., -10000.).unwrap();
        assert_eq!(end.height, 22.);
        assert_eq!(end.top + end.height, 342.);
    }

    #[test]
    fn scroll_feedback_holds_then_fades_or_hides_without_motion() {
        assert_eq!(opacity(HOLD - Duration::from_millis(1), false), 1.);
        assert_eq!(opacity(HOLD, false), 0.);
        assert_eq!(opacity(HOLD, true), 1.);
        assert!((opacity(HOLD + Duration::from_millis(100), true) - 0.5).abs() < 0.001);
        assert_eq!(opacity(HOLD + Duration::from_millis(210), true), 0.);
    }
}
