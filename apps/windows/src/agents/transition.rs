//! Outgoing Deck overlays remain visible without competing for input.
use super::*;
use gpui::{
    AnyElement, Bounds, ContentMask, Element, ElementId, GlobalElementId, InspectorElementId,
    LayoutId, Pixels,
};

/// GPUI registers the hitboxes of the entire subtree in prepaint. Limit just
/// that pass to an offscreen mask. The paint pass still uses the real clip.
/// Unlike a transparent blocker, the layer lets the new content receive clicks.
struct Painting(AnyElement);
impl IntoElement for Painting {
    type Element = Self;
    fn into_element(self) -> Self {
        self
    }
}
impl Element for Painting {
    type RequestLayoutState = ();
    type PrepaintState = ();
    fn id(&self) -> Option<ElementId> {
        None
    }
    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }
    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        w: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, ()) {
        (self.0.request_layout(w, cx), ())
    }
    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        _: Bounds<Pixels>,
        _: &mut (),
        w: &mut Window,
        cx: &mut App,
    ) {
        let mask = ContentMask {
            bounds: Bounds::new(gpui::point(px(-2.), px(-2.)), gpui::size(px(1.), px(1.))),
        };
        w.with_content_mask(Some(mask), |w| {
            self.0.prepaint(w, cx);
        });
    }
    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        _: Bounds<Pixels>,
        _: &mut (),
        _: &mut (),
        w: &mut Window,
        cx: &mut App,
    ) {
        self.0.paint(w, cx);
    }
}

pub(super) fn layer(child: impl IntoElement, interactive: bool) -> AnyElement {
    let child = child.into_any_element();
    if interactive {
        child
    } else {
        Painting(child).into_any_element()
    }
}

#[derive(Clone, Copy)]
pub(super) struct Clock {
    start: Instant,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) sample: Option<f32>,
}
impl Clock {
    pub(super) fn start() -> Self {
        Self {
            start: Instant::now(),
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            sample: None,
        }
    }
    pub(super) fn elapsed(self) -> f32 {
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if let Some(t) = self.sample {
            return t;
        }
        self.start.elapsed().as_secs_f32()
    }
}

// A click can reverse a card while it is still moving. Use the same sample
// for layout, opacity, chevrons and the decision to schedule another frame.
#[derive(Clone, Copy)]
pub(super) struct Expansion {
    clock: Clock,
    from: f32,
    duration: f32,
}

impl Expansion {
    pub(super) fn start(from: f32, duration: f32) -> Self {
        Self { clock: Clock::start(), from, duration }
    }

    pub(super) fn frame(run: Option<Self>, expanded: bool, enabled: bool) -> (f32, bool) {
        let end = if expanded { 1. } else { 0. };
        let Some(run) = run.filter(|_| enabled) else { return (end, false) };
        let (value, running) = run.at(end, run.clock.elapsed());
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        if run.clock.sample.is_some() {
            return (value, false);
        }
        (value, running)
    }

    fn at(self, end: f32, seconds: f32) -> (f32, bool) {
        if seconds >= self.duration || self.from == end {
            return (end, false);
        }
        let t = Motion::ease_in_out(seconds / self.duration);
        (self.from + (end - self.from) * t, true)
    }

    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(super) fn pin(&mut self, phase: Option<f32>) {
        self.clock.sample = phase.map(|phase| phase * self.duration);
    }
}

// DeckSidebarGeometry always uses mass 1, stiffness 800 and critical damping.
// Reopening reveals the full column in the first frame, even mid-collapse.
pub(super) fn sidebar(visible: bool, motion: Motion, seconds: f32) -> f32 {
    if visible {
        return 1.;
    }
    if motion == Motion::Off || seconds >= 0.38 {
        return 0.;
    }
    1. - Motion::Snappy.progress(seconds, false)
}

// Use the same short ease-out timings as the neighboring model picker.
// Reversing an unfinished transition begins at its current opacity.
pub(super) fn fade(from: f32, opening: bool, seconds: f32) -> f32 {
    let (end, duration) = if opening { (1., 0.14) } else { (0., 0.12) };
    if seconds >= duration {
        return end;
    }
    from + (end - from) * settings_switch::ease_out(seconds / duration)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn card_reversal_uses_the_visible_height_and_finishes_on_the_last_frame() {
        for duration in [0.14, 0.15] {
            let open = Expansion::start(0., duration);
            assert_eq!(open.at(1., 0.), (0., true));
            let (quarter, running) = open.at(1., duration * 0.25);
            assert!(running && (quarter - 0.12916).abs() < 0.001);
            let close = Expansion::start(quarter, duration);
            assert_eq!(close.at(0., 0.), (quarter, true));
            assert!((close.at(0., duration * 0.5).0 - quarter / 2.).abs() < 0.001);
            assert_eq!(close.at(0., duration), (0., false));
            assert_eq!(Expansion::frame(Some(open), true, false), (1., false));
            assert_eq!(Expansion::frame(Some(close), false, false), (0., false));
        }
    }
    #[test]
    fn sidebar_uses_the_deck_spring_and_reappears_in_one_frame() {
        for motion in [Motion::Snappy, Motion::Natural] {
            assert_eq!(sidebar(false, motion, 0.), 1.);
            let half = sidebar(false, motion, 0.06);
            assert!((half - 0.494).abs() < 0.002);
            assert_eq!(sidebar(true, motion, 0.06), 1.);
            assert_eq!(sidebar(false, motion, 0.38), 0.);
        }
        assert_eq!(sidebar(false, Motion::Off, 0.), 0.);
        assert_eq!(sidebar(true, Motion::Off, 0.), 1.);
    }
    #[test]
    fn reversals_continue_from_current_opacity_and_stop_at_the_endpoint() {
        let opening = fade(0., true, 0.045);
        assert!(opening > 0. && opening < 1.);
        assert_eq!(fade(opening, false, 0.), opening);
        let closing = fade(opening, false, 0.055);
        assert!(closing > 0. && closing < opening);
        assert_eq!(fade(closing, true, 0.), closing);
        assert_eq!(fade(closing, true, 0.14), 1.);
        assert_eq!(fade(opening, false, 0.12), 0.);
    }
}
