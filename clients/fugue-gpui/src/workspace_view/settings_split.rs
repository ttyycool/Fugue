//! SettingsWindowChrome's split view uses logical points. Keep the requested
//! divider position while the detail pane temporarily constrains its width.
use super::*;

pub(super) const FRAME: (f32, f32) = (740., 572.);
pub(super) const MIN_FRAME: (f32, f32) = (740., 480.);
const INITIAL: f32 = 215.;
const MIN: f32 = 200.;
const MAX: f32 = 300.;
const DETAIL_MIN: f32 = 420.;

pub(super) struct Split {
    pub(super) scale: f32,
    preferred: f32,
    viewport: (f32, f32),
    grab_offset: Option<f32>,
}

impl Default for Split {
    fn default() -> Self {
        Self {
            scale: 1.,
            preferred: INITIAL,
            viewport: FRAME,
            grab_offset: None,
        }
    }
}

impl Split {
    pub(super) fn layout(&mut self, window: &Window) {
        self.scale = window.scale_factor();
        let size = window.viewport_size();
        self.viewport = (size.width.into(), size.height.into());
    }

    fn max_sidebar(&self) -> f32 {
        (self.viewport.0 - DETAIL_MIN).clamp(MIN, MAX)
    }

    pub(super) fn sidebar(&self) -> f32 {
        self.preferred.min(self.max_sidebar())
    }

    pub(super) fn content(&self) -> f32 {
        (self.viewport.0 - self.sidebar() - 40.).max(1.)
    }

    pub(super) fn popover_limit(&self, width: f32, height: f32) -> gpui::Point<gpui::Pixels> {
        gpui::point(
            px(self.viewport.0 - width - 10.),
            px(self.viewport.1 - height - 10.),
        )
    }

    pub(super) fn tile_width(&self) -> f32 {
        // Five tiles, 3 inner gaps, a rule flanked by 17pt gaps and 32.5pt of insets.
        ((self.content() - 105.) / 5.).clamp(55., 76.)
    }

    fn start(&mut self, x: f32) {
        self.grab_offset = Some(x - self.sidebar());
    }

    pub(super) fn drag(&mut self, x: f32) -> bool {
        let Some(offset) = self.grab_offset else {
            return false;
        };
        self.preferred = (x - offset).round().clamp(MIN, self.max_sidebar());
        true
    }

    // WM_LBUTTONUP may arrive beyond the last captured WM_MOUSEMOVE.
    // On deactivation release() alone cancels tracking at the current width.
    pub(super) fn finish(&mut self, x: f32) -> bool {
        let active = self.drag(x);
        self.release();
        active
    }

    pub(super) fn release(&mut self) {
        self.grab_offset = None;
    }
}

impl FugueWorkspace {
    pub(super) fn settings_divider(&self, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .id("settings-split-divider")
            .absolute()
            .top_0()
            .left(px(self.settings_split.sidebar() - 3.))
            .w(px(6.))
            .h_full()
            .occlude()
            .cursor(gpui::CursorStyle::ResizeColumn)
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, e: &MouseDownEvent, _, cx| {
                    this.settings_split.start(e.position.x.into());
                    cx.stop_propagation();
                }),
            )
    }
}

#[test]
fn settings_split_tracks_pointer_and_preserves_detail() {
    let mut split = Split::default();
    assert_eq!(
        (split.sidebar(), split.content(), split.tile_width()),
        (215., 485., 76.)
    );
    split.start(217.);
    for (x, expected) in [(196., 200.), (225., 223.), (650., 300.)] {
        assert!(split.drag(x));
        assert_eq!(split.sidebar(), expected);
        assert!(split.content() >= 5. * split.tile_width() + 105.);
    }
    split.release();
    assert!(!split.drag(215.));
    split.viewport.0 = 680.;
    assert_eq!(split.sidebar(), 260.);
    assert_eq!(split.content(), DETAIL_MIN - 40.);
    split.viewport.0 = 810.;
    assert_eq!(split.sidebar(), 300.);
    assert_eq!(split.tile_width(), 73.);
}

#[test]
fn release_uses_last_coordinate_once_and_blur_discards_the_grab() {
    let mut split = Split::default();
    split.start(213.);
    assert!(split.drag(230.));
    assert_eq!(split.sidebar(), 232.);
    assert!(split.finish(258.));
    assert_eq!(split.sidebar(), 260.);
    assert!(!split.finish(280.));
    split.start(261.);
    assert!(split.drag(251.));
    split.release();
    assert!(!split.finish(279.));
    assert_eq!(split.sidebar(), 250.);
}
