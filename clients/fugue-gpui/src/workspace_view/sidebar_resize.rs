//! SidebarResizeView uses absolute window positions, even when the handle
//! has stopped at a limit. Escape commits the last visible width.
use super::*;
use crate::model::TabModel;

#[derive(Clone, Copy, PartialEq)]
pub(super) struct Drag {
    side: TabStyle,
    style: PaneStyle,
    session: Uuid,
    tab: Option<Uuid>,
    width: f32,
    font: f32,
    headers: bool,
}

// WorkspaceView holds terminal grids until the chrome spring is logically
// complete. Natural crosses its target before the overshoot, so wait for
// its first extremum (pi / damped frequency) before testing the tail.
pub(super) fn moving_fraction(motion: Motion, from: f32, target: f32, elapsed: f32) -> Option<f32> {
    if motion == Motion::Off || from == target {
        return None;
    }
    let progress = motion.progress(elapsed, true);
    let before_peak = motion == Motion::Natural && elapsed < 0.324;
    if !before_peak && (1. - progress).abs() <= 0.001 {
        return None;
    }
    Some(from + (target - from) * progress)
}

// The splitter belongs to the fixed-width sidebar. Its parent clips
// the inner edge as the terminal slides across it, even on spring reversal.
pub(super) fn handle(width: f32, revealed: f32) -> Option<(f32, f32)> {
    let start = width - 6.;
    let visible = revealed.min(width) - start;
    (visible > 0.).then_some((start, visible))
}

fn limit(viewport: f32, tabs: &[TabModel], prefs: &FuguePreferences, scale: f32) -> f32 {
    let (required, _) = window_size::content(tabs, prefs, scale, Some(0.));
    (viewport - required).floor().clamp(167., 480.)
}

fn width(side: TabStyle, x: f32, viewport: f32, maximum: f32) -> Option<f32> {
    let requested = match side {
        TabStyle::Left => x,
        TabStyle::Right => viewport - x,
        TabStyle::Above => return None,
    };
    requested
        .is_finite()
        .then(|| requested.round().clamp(167., maximum))
}

impl FugueWorkspace {
    fn sidebar_context(&self) -> Option<Drag> {
        let p = &self.prefs;
        if !p.tab_style.is_sidebar()
            || !p.sidebar_visible
            || self.paste_prompt.is_some()
            || self.close_prompt.is_some()
            || self.settings_sheet_visible()
            || self.footer.popup.is_some()
            || self.imports.alert(false)
            || !matches!(
                self.overlay,
                ActiveOverlay::None | ActiveOverlay::Find { .. }
            )
        {
            return None;
        }
        Some(Drag {
            side: p.tab_style,
            style: p.pane_style,
            session: self.active_session,
            tab: self.active_session().map(|s| s.selected_tab),
            width: p.sidebar_width,
            font: p.font_size,
            headers: p.show_pane_headers,
        })
    }

    pub(super) fn begin_sidebar_resize(&mut self, cx: &mut Context<Self>) {
        let Some(context) = self.sidebar_context() else {
            return;
        };
        self.end_resize(cx);
        self.tab_preview.clear();
        self.sidebar_motion = None;
        self.resizing = Some(ResizeDrag::Sidebar(context));
        cx.notify();
    }

    pub(super) fn validate_sidebar_resize(&mut self, cx: &mut Context<Self>) {
        if let Some(ResizeDrag::Sidebar(drag)) = self.resizing {
            if self.sidebar_context() != Some(drag) {
                self.end_resize(cx);
            }
        }
    }

    pub(super) fn track_sidebar(
        &mut self,
        point: Point<Pixels>,
        window: &Window,
        cx: &mut Context<Self>,
    ) {
        self.validate_sidebar_resize(cx);
        let Some(ResizeDrag::Sidebar(mut drag)) = self.resizing else {
            return;
        };
        let viewport = f32::from(window.viewport_size().width);
        let tabs = self.active_session().map_or(&[][..], |s| s.tabs.as_slice());
        let maximum = limit(viewport, tabs, &self.prefs, window.scale_factor());
        let Some(value) = width(drag.side, point.x.into(), viewport, maximum) else {
            return;
        };
        if value != self.prefs.sidebar_width {
            self.prefs.sidebar_width = value;
            drag.width = value;
            self.resizing = Some(ResizeDrag::Sidebar(drag));
            self.pane_drag.reset();
            cx.notify();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::floating::Layer;

    #[test]
    fn splitter_stays_at_the_inner_edge_and_only_its_exposed_pixels_are_live() {
        for width in [167., 240., 480.] {
            assert_eq!(handle(width, width * 0.6), None);
            assert_eq!(handle(width, width - 6.), None);
            assert_eq!(handle(width, width - 4.), Some((width - 6., 2.)));
            assert_eq!(handle(width, width), Some((width - 6., 6.)));
            assert_eq!(handle(width, width + 3.), Some((width - 6., 6.)));
        }
    }

    #[test]
    fn chrome_motion_holds_through_overshoot_then_releases_the_final_grid() {
        assert_eq!(moving_fraction(Motion::Off, 1., 0., 0.), None);
        assert_eq!(moving_fraction(Motion::Natural, 1., 1., 0.), None);
        for (motion, end) in [(Motion::Snappy, 0.34), (Motion::Natural, 0.5)] {
            let halfway = moving_fraction(motion, 1., 0., 0.07).unwrap();
            assert!(halfway > 0. && halfway < 1.);
            assert_eq!(moving_fraction(motion, halfway, 1., 0.), Some(halfway));
            assert_eq!(moving_fraction(motion, halfway, 1., end), None);
            assert_eq!(moving_fraction(motion, 1., 0., end), None);
        }
        assert!(moving_fraction(Motion::Natural, 0., 1., 0.266).is_some());
        assert!(moving_fraction(Motion::Natural, 0., 1., 0.32).unwrap() > 1.);
    }

    #[test]
    fn absolute_position_tracks_both_sides_and_rounds_before_clamping() {
        for side in [TabStyle::Left, TabStyle::Right] {
            for (raw, expected) in [
                (300., 300.),
                (900., 480.),
                (450., 450.),
                (90., 167.),
                (200.5, 201.),
                (340., 340.),
            ] {
                let x = if side == TabStyle::Left {
                    raw
                } else {
                    1280. - raw
                };
                assert_eq!(width(side, x, 1280., 480.), Some(expected));
            }
            assert_eq!(width(side, f32::NAN, 1280., 480.), None);
        }
        assert_eq!(width(TabStyle::Above, 340., 1280., 480.), None);
    }

    #[test]
    fn every_tab_and_minimized_layer_constrains_the_handle() {
        let mut prefs = FuguePreferences::default();
        prefs.pane_style = PaneStyle::Comfortable;
        let a = Uuid::new_v4();
        let b = Uuid::new_v4();
        let mut tabs = vec![TabModel::single(a), TabModel::single(b)];
        let columns = PaneLayout::Leaf(b).split_leaf(b, SplitAxis::Columns, Uuid::new_v4());
        assert_eq!(limit(800., &tabs, &prefs, 1.), 480.);
        tabs[1].layout = columns.clone();
        assert_eq!(limit(800.9, &tabs, &prefs, 1.), 264.);
        assert_eq!(limit(620., &tabs, &prefs, 1.), 167.);
        prefs.pane_style = PaneStyle::Compact;
        assert_eq!(limit(800., &tabs, &prefs, 1.), 282.);
        tabs[1].layout = PaneLayout::Leaf(b).split_leaf(b, SplitAxis::Rows, Uuid::new_v4());
        assert_eq!(limit(800., &tabs, &prefs, 1.), 480.);
        tabs[1].floating.push(Layer {
            id: "fixture".into(),
            unit: Rect::default(),
            layout: columns,
            minimized: true,
            anchors: vec![],
        });
        assert_eq!(limit(800., &tabs, &prefs, 1.), 272.);
        // Use the standard 7 × 14 fallback cell to make this independent of installed fonts.
        prefs.font_family = "Missing test face".into();
        prefs.font_size = 30.;
        prefs.typography.percent = false;
        prefs.typography.spacing = 2.;
        assert_eq!(limit(1000., &tabs, &prefs, 1.), 312.);
        // Two physical pixels of spacing at 2× give 18.5 points per cell.
        assert_eq!(limit(1000., &tabs, &prefs, 2.), 360.);
    }
}
