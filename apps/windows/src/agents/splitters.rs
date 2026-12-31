//! DeckResizableDivider. The sidebar owns its trailing grab area. The other
//! two dividers sit between siblings and take up space of their own.
use super::*;

pub(super) const GRIP: f32 = 7.;
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Edge {
    Sidebar,
    Inspector,
    Terminal,
}

#[derive(Clone, Copy)]
pub(super) struct Drag {
    edge: Edge,
    start: f32,
    initial: f32,
}

impl Edge {
    fn coordinate(self, p: gpui::Point<Pixels>) -> f32 {
        if self == Self::Terminal {
            p.y.into()
        } else {
            p.x.into()
        }
    }
    fn id(self) -> &'static str {
        match self {
            Self::Sidebar => "agents-divider-left",
            Self::Inspector => "agents-divider-right",
            Self::Terminal => "agents-drawer-divider",
        }
    }
}
impl Drag {
    fn dimension(self, at: f32) -> f32 {
        let delta = at - self.start;
        if delta.abs() < 1. {
            return self.initial;
        }
        match self.edge {
            Edge::Sidebar => (self.initial + delta).clamp(220., 360.),
            Edge::Inspector => (self.initial - delta).clamp(310., 640.),
            Edge::Terminal => (self.initial - delta).clamp(140., 480.),
        }
    }
}

impl Agents {
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn split_sample(&self) -> ([f32; 3], f32, bool) {
        (
            [
                self.inspector.left,
                self.inspector.right,
                self.inspector.bottom,
            ],
            self.thread.bounds.unwrap().1 + column::HEADER + GRIP / 2.,
            self.resize.is_some(),
        )
    }

    pub(super) fn finish_resize(&mut self) {
        if self.resize.take().is_some() {
            self.inspector.persist_layout();
        }
    }
    pub(super) fn resize_to(
        &mut self,
        p: gpui::Point<Pixels>,
        released: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(drag) = self.resize else {
            return false;
        };
        let value = drag.dimension(drag.edge.coordinate(p));
        match drag.edge {
            Edge::Sidebar => self.inspector.left = value,
            Edge::Inspector => self.inspector.right = value,
            Edge::Terminal => self.inspector.bottom = value,
        }
        if released {
            self.finish_resize();
        }
        cx.notify();
        true
    }

    pub(super) fn splitter(
        &self,
        edge: Edge,
        initial: f32,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let horizontal = edge == Edge::Terminal;
        let trailing = edge == Edge::Sidebar;
        let group = edge.id();
        let held = self.resize.is_some_and(|d| d.edge == edge);
        let border = if self.theme.dark {
            hsla(0., 0., 1., 0.075)
        } else {
            hsla(0., 0., 0., 0.08)
        };
        let line = |active: bool| {
            let weight = if active { 2. } else { 1. };
            div()
                .absolute()
                .when(horizontal, |d| {
                    d.w_full().h(px(weight)).top(px((GRIP - weight) * 0.5))
                })
                .when(!horizontal, |d| {
                    d.h_full().w(px(weight)).right(px(if trailing {
                        0.
                    } else {
                        (GRIP - weight) * 0.5
                    }))
                })
                .bg(if active {
                    p.accent().opacity(0.45)
                } else {
                    border
                })
        };
        div()
            .absolute()
            .id(group)
            .group(group)
            .occlude()
            .when(!trailing, |s| s.bg(p.canvas))
            .when(horizontal, |s| {
                s.h(px(GRIP)).cursor(gpui::CursorStyle::ResizeRow)
            })
            .when(!horizontal, |s| {
                s.w(px(GRIP))
                    .h_full()
                    .top_0()
                    .cursor(gpui::CursorStyle::ResizeColumn)
            })
            .when(!held, |s| {
                s.child(line(false).group_hover(group, |l| l.opacity(0.)))
            })
            .child(line(true).when(!held, |l| {
                l.opacity(0.).group_hover(group, |l| l.opacity(1.))
            }))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, _, cx| {
                    v.resize = Some(Drag {
                        edge,
                        initial,
                        start: edge.coordinate(e.position),
                    });
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn drag_uses_original_size_and_global_cursor_in_both_directions() {
        let resize = |edge, initial| Drag {
            edge,
            initial,
            start: 400.,
        };
        let left = resize(Edge::Sidebar, 264.);
        assert_eq!(left.dimension(400.8), 264.);
        assert_eq!(left.dimension(500.), 360.);
        assert_eq!(left.dimension(200.), 220.);
        assert_eq!(left.dimension(425.), 289.);
        let right = resize(Edge::Inspector, 436.);
        assert_eq!(right.dimension(348.), 488.);
        assert_eq!(right.dimension(660.), 310.);
        assert_eq!(right.dimension(15.), 640.);
        let bottom = resize(Edge::Terminal, 236.);
        assert_eq!(bottom.dimension(440.), 196.);
        assert_eq!(bottom.dimension(0.), 480.);
        assert_eq!(bottom.dimension(600.), 140.);
    }
}
