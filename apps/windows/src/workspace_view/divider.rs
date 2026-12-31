//! Match DividerView's grab offset, physical limits, and final mouse-up delta.
use super::*;
mod material;
use gpui::{Bounds, CursorStyle, Point, Size};
use std::{cell::Cell, rc::Rc};

#[derive(Clone, Copy, PartialEq)]
pub(super) struct ContextKey {
    session: Uuid,
    tab: Uuid,
    side: TabStyle,
    sidebar: Option<f32>,
    style: PaneStyle,
    headers: bool,
    font: f32,
    viewport: Size<Pixels>,
    scale: f32,
}

#[derive(Clone, Copy)]
pub(super) struct Drag {
    owner: ContextKey,
    id: Uuid,
    axis: SplitAxis,
    bounds: Bounds<Pixels>,
    gap: f32,
    limits: (f32, f32),
    start: f32,
    initial: f32,
    current: f32,
    stored: f32,
    changed: bool,
    hovering: bool,
}

fn along(axis: SplitAxis, p: Point<Pixels>) -> f32 {
    match axis {
        SplitAxis::Columns => p.x.into(),
        SplitAxis::Rows => p.y.into(),
    }
}

fn cursor(axis: SplitAxis) -> CursorStyle {
    match axis {
        SplitAxis::Columns => CursorStyle::ResizeColumn,
        SplitAxis::Rows => CursorStyle::ResizeRow,
    }
}

// Keep the original grab point even after travelling beyond a minimum.
// The server protocol also bounds stored ratios to 5..95%.
fn target(initial: f32, delta: f32, available: f32, limits: (f32, f32)) -> f32 {
    if !available.is_finite() || available <= 0. || !delta.is_finite() || limits.0 >= limits.1 {
        return initial;
    }
    (initial + delta / available)
        .clamp(limits.0, limits.1)
        .clamp(0.05, 0.95)
}

// A layout snapshot can replace a split while preserving its UUID. Compare
// the stored ratio, not the one clamped to the local terminal minimums.
fn split_ratio(tree: &PaneLayout, needle: Uuid, direction: SplitAxis) -> Option<f32> {
    match tree {
        PaneLayout::Leaf(_) => None,
        PaneLayout::Split {
            id,
            axis,
            ratio,
            first,
            second,
        } => {
            if *id == needle {
                (*axis == direction).then_some(*ratio)
            } else {
                split_ratio(first, needle, direction)
                    .or_else(|| split_ratio(second, needle, direction))
            }
        }
    }
}

impl Drag {
    pub(super) fn save(self, sessions: &[SessionModel]) {
        if !self.changed {
            return;
        }
        self.owner.save(sessions)
    }
}

impl ContextKey {
    pub(super) fn save(self, sessions: &[SessionModel]) {
        // A tab switch may have ended the drag. Only persist its original tab.
        let Some(s) = sessions.iter().find(|s| s.id == self.session) else {
            return;
        };
        if let (Some(client), Some(tab)) = (&s.client, s.tabs.iter().find(|t| t.id == self.tab)) {
            if let Some(params) = tab.layout_request() {
                client.queue_layout(params)
            }
        }
    }
}

impl FugueWorkspace {
    fn divider_ratio(&self, id: Uuid, axis: SplitAxis) -> Option<f32> {
        let tab = self.active_session()?.active_tab()?;
        split_ratio(&tab.layout, id, axis).or_else(|| {
            tab.floating
                .iter()
                .filter(|layer| !layer.minimized)
                .find_map(|layer| split_ratio(&layer.layout, id, axis))
        })
    }

    pub(super) fn resize_context(&self, window: &Window) -> Option<ContextKey> {
        let session = self.active_session()?;
        let tab = session.active_tab()?;
        if tab.zoomed_pane.is_some()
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
        let p = &self.prefs;
        Some(ContextKey {
            session: session.id,
            tab: tab.id,
            side: p.tab_style,
            sidebar: (p.tab_style.is_sidebar() && p.sidebar_visible).then_some(p.sidebar_width),
            style: p.pane_style,
            headers: p.show_pane_headers,
            font: p.font_size,
            viewport: window.viewport_size(),
            scale: window.scale_factor(),
        })
    }

    pub(super) fn validate_divider(&mut self, window: &Window, cx: &mut Context<Self>) {
        if let Some(ResizeDrag::Split(d)) = self.resizing {
            if self.resize_context(window) != Some(d.owner) {
                self.end_resize(cx)
            } else if self.divider_ratio(d.id, d.axis) != Some(d.stored) {
                // The new snapshot is authoritative. Do not enqueue an old
                // layout on release, even if the earlier drag had moved.
                self.resizing = None;
                cx.notify()
            }
        }
    }

    pub(super) fn resize_cursor(&self) -> Option<CursorStyle> {
        match self.resizing {
            Some(ResizeDrag::Sidebar(_)) => Some(CursorStyle::ResizeColumn),
            Some(ResizeDrag::Split(d)) => Some(cursor(d.axis)),
            Some(ResizeDrag::Layer(d)) => Some(d.cursor()),
            None => None,
        }
    }

    pub(super) fn finish_resize(
        &mut self,
        e: &MouseUpEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        match self.resizing {
            Some(ResizeDrag::Sidebar(_)) => self.track_sidebar(e.position, w, cx),
            Some(ResizeDrag::Split(_)) => self.track_divider(e.position, w, cx),
            Some(ResizeDrag::Layer(_)) => self.track_layer(e.position, w, cx),
            None => return,
        }
        let zoom =
            e.click_count == 2 && matches!(self.resizing, Some(ResizeDrag::Layer(d)) if d.moving());
        self.end_resize(cx);
        if zoom && self.pane_actions(w).allowed(AppCommand::ZoomPane) {
            self.execute_command(AppCommand::ZoomPane, w, cx);
        }
    }

    pub(super) fn track_divider(&mut self, p: Point<Pixels>, w: &Window, cx: &mut Context<Self>) {
        self.validate_divider(w, cx);
        let Some(ResizeDrag::Split(mut d)) = self.resizing else {
            return;
        };
        let length = if d.axis == SplitAxis::Columns {
            d.bounds.size.width
        } else {
            d.bounds.size.height
        };
        let available = f32::from(length) - d.gap;
        let position = along(d.axis, p);
        let value = target(d.initial, position - d.start, available, d.limits);
        let center = along(d.axis, d.bounds.origin) + value * available + d.gap * 0.5;
        let hovering = d.bounds.contains(&p) && (position - center).abs() < 4.;
        if value == d.current && d.hovering == hovering {
            return;
        }
        if value != d.current {
            if let Some(tab) = self.active_session_mut().and_then(|s| s.active_tab_mut()) {
                tab.resize_split(d.id, value);
                d.current = value;
                d.stored = value;
                d.changed = true;
            }
        }
        d.hovering = hovering;
        self.resizing = Some(ResizeDrag::Split(d));
        cx.notify()
    }

    pub(super) fn divider_handle(
        &self,
        id: Uuid,
        axis: SplitAxis,
        ratio: f32,
        limits: (f32, f32),
        gap: f32,
        floating: bool,
        bounds: Rc<Cell<Bounds<Pixels>>>,
        cx: &mut Context<Self>,
    ) -> impl IntoElement {
        let columns = axis == SplitAxis::Columns;
        // The ratio divides the space left after subtracting the gutter.
        let offset = (0.5 - ratio) * gap - 4.;
        let active = matches!(self.resizing,Some(ResizeDrag::Split(d)) if d.id==id && d.hovering);
        let can_hover = self.resizing.is_none();
        let separator = (self.prefs.glass
            && (floating || self.prefs.pane_style == PaneStyle::Compact))
            .then(|| {
                material::separator(
                    &self.selected_theme(),
                    self.prefs.tint_with_theme,
                    self.window_active,
                )
            });
        div()
            .id(SharedString::from(format!("divider-{id}")))
            .map(|d| self.block_terminal_drop(d))
            .occlude()
            .absolute()
            .cursor(cursor(axis))
            .when(columns, |d| {
                d.left(gpui::relative(ratio))
                    .ml(px(offset))
                    .w(px(8.))
                    .h_full()
            })
            .when(!columns, |d| {
                d.top(gpui::relative(ratio))
                    .mt(px(offset))
                    .h(px(8.))
                    .w_full()
            })
            .child(
                gpui::canvas(
                    |bounds, w, _| w.insert_hitbox(bounds, Default::default()),
                    move |bounds, hit, w, cx| {
                        // During capture a full-window overlay owns the pointer.
                        // Between drags sample the final hit, including occlusion.
                        let over = hit.is_hovered(w);
                        let hover = w.is_window_active()
                            && (!cfg!(windows) || w.is_window_hovered())
                            && (active || (can_hover && over && !cx.has_active_drag()));
                        if hover {
                            let mut band = bounds;
                            if columns {
                                band.origin.y += px(24.);
                                band.size.height -= px(48.);
                            } else {
                                band.origin.x += px(24.);
                                band.size.width -= px(48.);
                            }
                            if band.size.width > px(0.) && band.size.height > px(0.) {
                                w.paint_quad(gpui::quad(
                                    band,
                                    px(3.),
                                    gpui::white().opacity(0.5),
                                    px(0.),
                                    gpui::transparent_black(),
                                    Default::default(),
                                ));
                            }
                        }
                        if let Some(line) = separator {
                            line.paint(bounds, columns, w);
                        }
                        if can_hover {
                            w.on_mouse_event(move |_: &MouseMoveEvent, phase, w, _| {
                                if phase.capture() && hit.is_hovered(w) != over {
                                    w.refresh();
                                }
                            });
                        }
                    },
                )
                .absolute()
                .inset_0(),
            )
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    cx.stop_propagation();
                    let (Some(owner), Some(stored)) =
                        (v.resize_context(w), v.divider_ratio(id, axis))
                    else {
                        return;
                    };
                    v.end_resize(cx);
                    v.tab_preview.clear();
                    v.resizing = Some(ResizeDrag::Split(Drag {
                        owner,
                        id,
                        axis,
                        bounds: bounds.get(),
                        gap,
                        limits,
                        start: along(axis, e.position),
                        initial: ratio,
                        current: ratio,
                        stored,
                        changed: false,
                        hovering: true,
                    }));
                    cx.notify()
                }),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn a_replaced_split_cannot_inherit_an_old_drag() {
        let [a, b, c, split, nested] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = crate::model::TabModel::single(a);
        tab.split_at(a, crate::model::Direction::Right, b, split);
        tab.split_at(b, crate::model::Direction::Down, c, nested);
        assert_eq!(split_ratio(&tab.layout, nested, SplitAxis::Columns), None);
        assert_eq!(split_ratio(&tab.layout, nested, SplitAxis::Rows), Some(0.5));
        tab.resize_split(nested, 0.73);
        assert_eq!(
            split_ratio(&tab.layout, nested, SplitAxis::Rows),
            Some(0.73)
        );
        assert_eq!(
            split_ratio(&tab.layout, split, SplitAxis::Columns),
            Some(0.5)
        );
    }
    #[test]
    fn edge_grab_and_double_click_keep_the_displayed_ratio() {
        for start in [397., 400., 403.] {
            assert_eq!(target(0.4, start - start, 1000., (0.26, 0.74)), 0.4);
            assert_eq!(target(0.4, start + 100. - start, 1000., (0.26, 0.74)), 0.5);
        }
    }
    #[test]
    fn reversing_beyond_minimum_keeps_original_grab_offset() {
        for (delta, expected) in [
            (600., 0.74),
            (300., 0.74),
            (100., 0.6),
            (-600., 0.26),
            (-300., 0.26),
            (0., 0.5),
        ] {
            assert_eq!(target(0.5, delta, 1000., (0.26, 0.74)), expected);
        }
    }
    #[test]
    fn undersized_or_invalid_drag_does_not_change_layout() {
        assert_eq!(target(0.3, 90., 220., (0.3, 0.3)), 0.3);
        for size in [0., -1., f32::NAN, f32::INFINITY] {
            assert_eq!(target(0.3, 100., size, (0.2, 0.8)), 0.3);
        }
        assert_eq!(target(0.3, f32::NAN, 1000., (0.2, 0.8)), 0.3);
    }
}
