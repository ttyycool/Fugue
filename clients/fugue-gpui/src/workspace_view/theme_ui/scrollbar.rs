//! The Settings and welcome theme rows have the same horizontal scroller.
use super::*;
use std::{cell::Cell, rc::Rc};

const INSET: f32 = 6.;
const MIN_THUMB: f32 = 24.;
const FADE: f32 = 0.20;

#[derive(Clone, Copy, Debug)]
struct Thumb {
    left: f32,
    width: f32,
    travel: f32,
}

impl Thumb {
    fn new(width: f32, limit: f32, offset: f32) -> Option<Self> {
        let track = width - 2. * INSET;
        if track <= MIN_THUMB || limit <= 0. {
            return None;
        }
        let width = (track * width / (width + limit)).max(MIN_THUMB);
        let travel = track - width;
        (travel > 0.).then_some(Self {
            left: INSET + travel * (offset / limit).clamp(0., 1.),
            width,
            travel,
        })
    }
}

#[derive(PartialEq)]
struct Grip {
    live: Rc<Cell<bool>>,
    pointer: f32,
    offset: f32,
    travel: f32,
}

#[derive(Default, PartialEq)]
pub(super) struct Indicator {
    hover: bool,
    grip: Option<Grip>,
    last_move: Option<Instant>,
    alpha: f32,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    center: Rc<Cell<Point<Pixels>>>,
}

impl Indicator {
    pub(super) fn held(&self) -> bool {
        self.grip.as_ref().is_some_and(|g| g.live.get())
    }

    pub(super) fn moved(&mut self, now: Instant) {
        self.last_move = Some(now);
    }

    pub(super) fn advance(&mut self, now: Instant, animate: bool, centering: bool) -> bool {
        if !self.held() {
            self.grip = None;
        }
        if self.held() || self.hover || centering {
            self.alpha = 1.;
            self.last_move = centering.then_some(now);
            return false;
        }
        let age = self.last_move.map(|t| now.saturating_duration_since(t).as_secs_f32());
        if let Some(age) = age.filter(|t| animate && *t < FADE) {
            self.alpha = 1. - age / FADE;
            return true;
        }
        self.last_move = None;
        self.alpha = 0.;
        false
    }
}

enum Event {
    Begin { x: f32, travel: f32, live: Rc<Cell<bool>> },
    Move(f32),
    End(f32),
    Cancel,
}

impl Row {
    pub(in crate::workspace_view) fn hovered(&self) -> bool {
        self.indicator.hover
    }

    pub(in crate::workspace_view) fn set_hover(&mut self, hover: bool) {
        if self.indicator.hover && !hover {
            self.indicator.moved(Instant::now());
        }
        self.indicator.hover = hover;
    }

    pub(in crate::workspace_view) fn cancel_scroll(&mut self) {
        if let Some(grip) = self.indicator.grip.take() {
            grip.live.set(false);
        }
    }

    fn track(&mut self, event: &Event) -> bool {
        match event {
            Event::Begin { x, travel, live } => {
                self.cancel_scroll();
                self.animation = None;
                self.indicator.grip = Some(Grip {
                    live: live.clone(),
                    pointer: *x,
                    offset: self.x,
                    travel: *travel,
                });
            }
            Event::Move(x) | Event::End(x) => {
                let Some(grip) = self.indicator.grip.as_ref() else { return false };
                if !grip.live.get() {
                    // Keep the token until advance() so the deferred native
                    // cancellation can still wake this window for a repaint.
                    return false;
                }
                // Use total displacement from the original press so grabbing
                // either edge of the thumb never jumps to its center.
                self.x = (grip.offset + (*x - grip.pointer) * self.limit / grip.travel)
                    .clamp(0., self.limit);
                if matches!(event, Event::End(_)) {
                    self.cancel_scroll();
                    self.indicator.moved(Instant::now());
                }
            }
            Event::Cancel => {
                if self.indicator.grip.is_none() { return false; }
                self.cancel_scroll();
            }
        }
        true
    }

    pub(in crate::workspace_view) fn scrollbar(
        &self,
        width: f32,
        guide: Option<Uuid>,
        dark: bool,
        owner: &FugueWorkspace,
        cx: &Context<FugueWorkspace>,
    ) -> Option<gpui::AnyElement> {
        let thumb = Thumb::new(width, self.limit, self.x)?;
        let held = self.indicator.held();
        let opacity = self.indicator.alpha * if held { 0.56 } else { 0.32 };
        let ink = owner.theme().fg_alpha(opacity);
        let track = Rc::new(cx.listener(move |v, event: &Event, w, cx| {
            if !w.is_window_active() { return; }
            let accepted = if let Some(id) = guide {
                if v.guide_tab() != Some(id) || v.guides[&id].page != onboarding::Page::Appearance
                    || !matches!(v.overlay, ActiveOverlay::None) || v.destination_blocked()
                    || v.theme().dark != dark
                {
                    return;
                }
                let g = &v.guides[&id];
                if matches!(event, Event::Begin { .. }) {
                    g.buttons.cancel();
                }
                g.themes.borrow_mut().track(event)
            } else {
                if v.settings_page != SettingsTab::Themes || v.settings_sheet_visible() || v.themes.menu_visible() {
                    return;
                }
                if matches!(event, Event::Begin { .. }) {
                    v.switches.pressed.cancel();
                }
                v.themes.rows[dark as usize].track(event)
            };
            if accepted {
                cx.stop_propagation();
                cx.notify();
            }
        }));
        let painted = self.indicator.alpha > 0.;
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let center = self.indicator.center.clone();
        // The pointer can leave the control between down and up. Install
        // all listeners in one paint, even for a click faster than a frame.
        let events = gpui::canvas(
            |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
            move |_, hit, w, _| {
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                center.set(hit.bounds.center());
                let watching = Rc::new(Cell::new(held));
                let down = track.clone();
                let armed = watching.clone();
                w.on_mouse_event(move |e: &MouseDownEvent, phase, w, cx| {
                    if !phase.capture() || e.button != MouseButton::Left || !painted
                        || !hit.bounds.contains(&e.position) || !hit.is_hovered(w)
                    {
                        return;
                    }
                    let live = Rc::new(Cell::new(true));
                    #[cfg(windows)]
                    settings_switch::watch_button_capture(&live, w, cx);
                    armed.set(true);
                    down(&Event::Begin { x: e.position.x.into(), travel: thumb.travel, live }, w, cx);
                });
                let moved = track.clone();
                let dragging = watching.clone();
                w.on_mouse_event(move |e: &MouseMoveEvent, phase, w, cx| {
                    if !phase.capture() || !dragging.get() { return; }
                    if e.pressed_button == Some(MouseButton::Left) {
                        moved(&Event::Move(e.position.x.into()), w, cx);
                    } else {
                        dragging.set(false);
                        moved(&Event::Cancel, w, cx);
                    }
                });
                w.on_mouse_event(move |e: &MouseUpEvent, phase, w, cx| {
                    if phase.capture() && e.button == MouseButton::Left && watching.replace(false) {
                        track(&Event::End(e.position.x.into()), w, cx);
                    }
                });
            },
        ).absolute().inset_0();
        Some(div().absolute().bottom_0().left(px(thumb.left)).w(px(thumb.width)).h(px(8.))
            .child(div().absolute().bottom_0().w_full().h(px(if held { 7. } else { 4. }))
                .rounded_full().bg(ink))
            .child(events)
            .into_any_element())
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn light_theme_offset(&self) -> f32 {
        self.themes.rows[0].x
    }

    pub(in crate::workspace_view) fn theme_thumb(&self, guide: bool) -> (f32, f32, f32, bool) {
        let probe = |row: &Row| {
            let center = row.indicator.center.get();
            assert!(center.x > px(0.) && center.y > px(0.) && row.limit > 0.);
            (f32::from(center.x), f32::from(center.y), row.x / row.limit, row.indicator.held())
        };
        if guide {
            let id = self.guide_tab().unwrap();
            probe(&self.guides[&id].themes.borrow())
        } else {
            probe(&self.themes.rows[0])
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn begin(row: &mut Row, width: f32, pointer: f32) -> Rc<Cell<bool>> {
        let thumb = Thumb::new(width, row.limit, row.x).unwrap();
        let live = Rc::new(Cell::new(true));
        assert!(row.track(&Event::Begin { x: pointer, travel: thumb.travel, live: live.clone() }));
        live
    }

    #[test]
    fn compact_and_settings_thumbs_keep_the_grip_and_use_the_release_position() {
        for (mut row, width) in [(Row::compact(), 444.), (Row::default(), 485.)] {
            assert!(Thumb::new(width, 0., 0.).is_none());
            row.limit = 32_000.;
            row.x = row.limit * 0.5;
            let thumb = Thumb::new(width, row.limit, row.x).unwrap();
            assert_eq!(thumb.width, MIN_THUMB);
            let x = thumb.left + 2.;
            let live = begin(&mut row, width, x);
            assert!(row.track(&Event::Move(x)));
            assert_eq!(row.x, row.limit * 0.5);
            assert!(row.track(&Event::Move(-100.)));
            assert_eq!(row.x, 0.);
            assert!(!row.scroll(-99.));
            assert!(row.track(&Event::End(width + 1.)));
            assert_eq!(row.x, row.limit);
            let end = Thumb::new(width, row.limit, row.x).unwrap();
            assert_eq!(end.left + end.width, width - INSET);
            assert!(!live.get() && !row.track(&Event::End(0.)));
        }
    }

    #[test]
    fn grabbing_interrupts_centering_and_capture_loss_cannot_move_the_row() {
        let choices = choices(&[], false);
        let mut row = Row::default();
        let now = Instant::now();
        row.update(&choices, &choices[0].id, 485., true, now);
        row.update(&choices, &choices[4].id, 485., true, now);
        assert!(row.update(&choices, &choices[4].id, 485., true, now + Duration::from_millis(70)));
        let before = row.x;
        let live = begin(&mut row, 485., 110.);
        assert!(row.animation.is_none());
        live.set(false);
        assert!(!row.track(&Event::End(300.)));
        row.update(&choices, &choices[4].id, 485., true, now + Duration::from_secs(1));
        assert_eq!(row.x, before);
        let next = begin(&mut row, 485., 110.);
        row.update(&choices, &choices[4].id, 500., false, now);
        assert!(!next.get() && !row.track(&Event::End(350.)));
    }

    #[test]
    fn indicator_fades_only_after_activity_ends() {
        let mut state = Indicator::default();
        let now = Instant::now();
        state.hover = true;
        assert!(!state.advance(now, true, false));
        assert_eq!(state.alpha, 1.);
        state.hover = false;
        state.moved(now);
        assert!(state.advance(now + Duration::from_millis(100), true, false));
        assert!((state.alpha - 0.5).abs() < 0.01);
        assert!(!state.advance(now + Duration::from_millis(200), true, false));
        assert_eq!(state.alpha, 0.);
        state.moved(now);
        assert!(!state.advance(now, false, false));
        assert_eq!(state.alpha, 0.);
    }
}
