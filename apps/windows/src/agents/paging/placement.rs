//! Resolve a bookmark or a fold against the new layout before painting any
//! children. Moving the scroll handle after prepaint would show a stale frame
//! and leave the row's hit targets behind until the next frame.
use super::*;
use gpui::{
    AnyElement, Bounds, Element, ElementId, GlobalElementId, InspectorElementId, LayoutId, Pixels,
};

const HOLD: Duration = Duration::from_millis(600);

#[derive(Clone, Copy)]
pub(super) struct Geometry {
    pub top: f32,
    pub height: f32,
}

pub(super) struct Hold {
    start: Instant,
    id: String,
    index: usize,
    original: Geometry,
    from_end: bool,
}

impl Hold {
    pub fn active(&self) -> bool {
        self.start.elapsed() < HOLD
    }
    fn index(&self, rows: &[Message]) -> Option<usize> {
        if rows.get(self.index).is_some_and(|m| m.id == self.id) {
            Some(self.index)
        } else {
            rows.iter()
                .position(|m| m.id == self.id && !self.id.is_empty())
        }
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn keep_row(
        &mut self,
        row: usize,
        fold_top: Option<Pixels>,
        cx: &mut Context<Self>,
    ) {
        let t = &mut self.thread;
        let Some(message) = t.messages.get(row) else {
            return;
        };
        let r = &mut t.reading;
        let Some(original) = r.rows.borrow().get(row).copied() else {
            return;
        };
        let start = Instant::now();
        r.entry = None;
        r.restore.set(None);
        r.detach(true);
        r.hold = Some(Hold {
            start,
            id: message.id.clone(),
            index: row,
            original,
            from_end: fold_top.is_some_and(|top| top < t.scroll.bounds().top()),
        });
        // A collapse can land exactly at the bottom with no later bounds
        // change. Recheck once when this particular hold settles.
        cx.spawn(async move |weak, cx| {
            cx.background_executor()
                .timer(HOLD + Duration::from_millis(50))
                .await;
            let _ = weak.update(cx, |v, cx| {
                if v.thread
                    .reading
                    .hold
                    .as_ref()
                    .is_some_and(|h| h.start == start)
                {
                    v.thread.observe_reading();
                    cx.notify();
                }
            });
        })
        .detach();
    }
}

#[derive(Clone, Copy)]
struct TargetRow {
    row: Option<(usize, f32)>,
    offset: f32,
    old_height: Option<f32>,
}
impl TargetRow {
    fn desired_top(self, height: f32) -> Option<f32> {
        let (_, top) = self.row?;
        let shrink = self.old_height.map_or(0., |h| h - height);
        Some(top + if shrink > 0.5 { shrink } else { 0. })
    }
}

impl Conversation {
    pub(in crate::workspace_view::deck) fn placement(&self) -> Placement {
        let r = &self.reading;
        let p = r.position.get();
        let offset = -f32::from(self.scroll.offset().y);
        let restore = r.restore.take();
        let target = if let Some((h, row)) = r
            .hold
            .as_ref()
            .and_then(|h| h.index(&self.messages).map(|row| (h, row)))
        {
            Some(TargetRow {
                row: Some((row, h.original.top)),
                offset,
                old_height: h.from_end.then_some(h.original.height),
            })
        } else if let Some(place) = restore {
            Some(TargetRow {
                row: place.row,
                offset: place.offset,
                old_height: None,
            })
        } else if r.detached {
            // Apply the wheel movement to the previous geometry first. Measuring
            // newly reached rows above this anchor must not add to that movement.
            let delta = offset - p.offset;
            let row = if delta.abs() <= 0.5 {
                p.row
            } else {
                let rows = r.rows.borrow();
                let i = rows.partition_point(|b| b.top + b.height <= delta);
                rows.get(i).map(|b| (i, b.top - delta))
            };
            row.map(|anchor| TargetRow {
                row: Some(anchor),
                offset,
                old_height: None,
            })
        } else {
            None
        };
        Placement(target.map(|target| (target, Rc::new(Cell::new(None)))))
    }
}

type Marker = Rc<Cell<Option<LayoutId>>>;
pub(in crate::workspace_view::deck) struct Placement(Option<(TargetRow, Marker)>);
impl Placement {
    pub(in crate::workspace_view::deck) fn mark(
        &self,
        index: usize,
        inner: AnyElement,
    ) -> AnyElement {
        if let Some((target, marker)) = &self.0 {
            if target.row.is_some_and(|(row, _)| row == index) {
                return Placed {
                    inner,
                    marker: marker.clone(),
                    plan: None,
                }
                .into_any_element();
            }
        }
        inner
    }
    pub(in crate::workspace_view::deck) fn wrap(
        self,
        body: gpui::Div,
        scroll: &ScrollHandle,
    ) -> AnyElement {
        let inner = body.into_any_element();
        let Some((target, marker)) = self.0 else {
            return inner;
        };
        Placed {
            inner,
            marker,
            plan: Some((target, scroll.clone())),
        }
        .into_any_element()
    }
}

// A pair of transparent layout wrappers: one records the anchor row's layout
// id, the other places the whole column, including its interaction regions.
struct Placed {
    inner: AnyElement,
    marker: Marker,
    plan: Option<(TargetRow, ScrollHandle)>,
}
impl IntoElement for Placed {
    type Element = Self;
    fn into_element(self) -> Self {
        self
    }
}
impl Element for Placed {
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
        let id = self.inner.request_layout(w, cx);
        if self.plan.is_none() {
            self.marker.set(Some(id));
        }
        (id, ())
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
        let Some((target, scroll)) = &self.plan else {
            self.inner.prepaint(w, cx);
            return;
        };
        let mut offset = scroll.offset();
        let next = self
            .marker
            .get()
            .and_then(|id| {
                let row = w.layout_bounds(id);
                let y = target.desired_top(row.size.height.into())?;
                Some(offset.y + scroll.bounds().top() + px(y) - row.top())
            })
            .unwrap_or(-px(target.offset))
            .clamp(-scroll.max_offset().height, px(0.));
        let shift = next - offset.y;
        if shift.abs() > px(0.5) {
            offset.y = next;
            scroll.set_offset(offset);
            w.with_element_offset(gpui::point(px(0.), shift), |w| {
                self.inner.prepaint(w, cx);
            });
        } else {
            self.inner.prepaint(w, cx);
        }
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
        self.inner.paint(w, cx);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn end_collapse_tracks_only_measured_shrinkage() {
        let end = TargetRow {
            row: Some((4, -610.)),
            offset: 800.,
            old_height: Some(950.),
        };
        assert_eq!(end.desired_top(950.), Some(-610.));
        assert_eq!(end.desired_top(949.6), Some(-610.));
        assert_eq!(end.desired_top(1030.), Some(-610.));
        assert_eq!(end.desired_top(230.), Some(110.));
        let top = TargetRow {
            old_height: None,
            ..end
        };
        assert_eq!(top.desired_top(230.), Some(-610.));
    }
}
