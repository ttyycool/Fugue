//! Floating layers use window-relative coordinates and retain their own split tree.
//! See FloatingPane.swift and WorkspaceSessionDomain.swift.
use crate::model::{PaneLayout, SplitAxis, TabModel};
use fugue_protocol::{DockAnchor, FloatingLayerSnapshot, LayoutNode};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, Default, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Rect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
}

impl Rect {
    pub fn new(x: f32, y: f32, w: f32, h: f32) -> Self {
        Self { x, y, w, h }
    }

    pub fn normalized(self, canvas: Self) -> Self {
        let w = canvas.w.max(1.);
        let h = canvas.h.max(1.);
        Self::new(
            (self.x - canvas.x) / w,
            (self.y - canvas.y) / h,
            self.w / w,
            self.h / h,
        )
    }

    fn clamp(self, canvas: Self, minimum: (f32, f32)) -> Self {
        let w = self.w.max(minimum.0).min(canvas.w);
        let h = self.h.max(minimum.1).min(canvas.h);
        Self::new(
            self.x.clamp(canvas.x, canvas.x + (canvas.w - w)),
            self.y.clamp(canvas.y, canvas.y + (canvas.h - h)),
            w,
            h,
        )
    }

    pub fn project(self, canvas: Self, min: (f32, f32), scale: f32) -> Self {
        let r = Self::new(
            canvas.x + self.x * canvas.w,
            canvas.y + self.y * canvas.h,
            self.w * canvas.w,
            self.h * canvas.h,
        )
        .clamp(canvas, min);
        let align = |v: f32| (v * scale).round() / scale;
        Self::new(
            align(r.x),
            align(r.y),
            align(r.x + r.w) - align(r.x),
            align(r.y + r.h) - align(r.y),
        )
    }

    // A zero axis pair means a header drag. Otherwise the opposite edge
    // stays fixed even when the pointer crosses the minimum or the canvas.
    pub fn drag(self, canvas: Self, min: (f32, f32), edges: (i8, i8), dx: f32, dy: f32) -> Self {
        if edges == (0, 0) {
            return Self::new(self.x + dx, self.y + dy, self.w, self.h).clamp(canvas, min);
        }
        let axis =
            |origin: f32, length: f32, low: f32, limit: f32, minimum: f32, edge: i8, delta: f32| {
                let end = origin + length;
                let minimum = minimum.min(length);
                match edge {
                    -1 => {
                        let start = (origin + delta).clamp(low, (end - minimum).max(low));
                        (start, end - start)
                    }
                    1 => (
                        origin,
                        (length + delta).clamp(minimum, (low + limit - origin).max(minimum)),
                    ),
                    _ => (origin, length),
                }
            };
        let (x, w) = axis(self.x, self.w, canvas.x, canvas.w, min.0, edges.0, dx);
        let (y, h) = axis(self.y, self.h, canvas.y, canvas.h, min.1, edges.1, dy);
        Self::new(x, y, w, h)
    }
}

pub fn block(id: Uuid) -> String {
    format!("block:{}", id.to_string().to_uppercase())
}

impl PaneLayout {
    pub fn to_protocol(&self) -> LayoutNode {
        match self {
            Self::Leaf(id) => LayoutNode::Terminal {
                block_id: block(*id),
            },
            Self::Split {
                id,
                axis,
                ratio,
                first,
                second,
            } => LayoutNode::Split {
                split_id: id.to_string().to_uppercase(),
                axis: match axis {
                    SplitAxis::Columns => fugue_protocol::SplitAxis::Columns,
                    SplitAxis::Rows => fugue_protocol::SplitAxis::Rows,
                },
                ratio: *ratio as f64,
                first: Box::new(first.to_protocol()),
                second: Box::new(second.to_protocol()),
            },
        }
    }

    pub fn minimum(&self, leaf: (f32, f32)) -> (f32, f32) {
        match self {
            Self::Leaf(_) => leaf,
            Self::Split {
                axis,
                first,
                second,
                ..
            } => {
                let (a, b) = first.minimum(leaf);
                let (c, d) = second.minimum(leaf);
                match axis {
                    SplitAxis::Columns => (a + c, b.max(d)),
                    SplitAxis::Rows => (a.max(c), b + d),
                }
            }
        }
    }

    pub fn pane_rect(&self, target: Uuid, r: Rect, gap: f32) -> Option<Rect> {
        match self {
            Self::Leaf(id) => (*id == target).then_some(r),
            Self::Split {
                first,
                second,
                axis,
                ratio,
                ..
            } => {
                let mut a = r;
                let mut b = r;
                if *axis == SplitAxis::Columns {
                    a.w = (r.w - gap).max(0.) * ratio;
                    b.x += a.w + gap;
                    b.w = (r.w - gap - a.w).max(0.);
                } else {
                    a.h = (r.h - gap).max(0.) * ratio;
                    b.y += a.h + gap;
                    b.h = (r.h - gap - a.h).max(0.);
                }
                first
                    .pane_rect(target, a, gap)
                    .or_else(|| second.pane_rect(target, b, gap))
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Layer {
    pub id: String,
    pub unit: Rect,
    pub layout: PaneLayout,
    pub minimized: bool,
    pub(crate) anchors: Vec<DockAnchor>,
}

impl Layer {
    pub fn from_snapshot(s: &FloatingLayerSnapshot) -> Self {
        Self {
            id: s.layer_id.clone(),
            layout: PaneLayout::from_protocol(&s.layout),
            unit: Rect::new(s.x as f32, s.y as f32, s.width as f32, s.height as f32),
            minimized: s.minimized,
            anchors: s.anchors.clone(),
        }
    }
    pub fn snapshot(&self) -> FloatingLayerSnapshot {
        FloatingLayerSnapshot {
            layer_id: self.id.clone(),
            layout: self.layout.to_protocol(),
            x: self.unit.x as f64,
            y: self.unit.y as f64,
            width: self.unit.w as f64,
            height: self.unit.h as f64,
            minimized: self.minimized,
            anchors: self.anchors.clone(),
        }
    }
}

impl TabModel {
    pub fn pane_ids(&self) -> Vec<Uuid> {
        let mut ids = self.layout.pane_ids();
        for layer in &self.floating {
            ids.extend(layer.layout.pane_ids());
        }
        ids
    }

    pub fn visible_ids(&self) -> Vec<Uuid> {
        let mut ids = self.layout.pane_ids();
        for layer in self.floating.iter().filter(|l| !l.minimized) {
            ids.extend(layer.layout.pane_ids());
        }
        ids
    }

    // visible_ids also includes the siblings needed to restore a zoomed
    // layout. Only the presented pane may accept a fresh pointer event.
    pub(crate) fn presents_pane(&self, id: Uuid) -> bool {
        fn contains(layout: &PaneLayout, id: Uuid) -> bool {
            match layout {
                PaneLayout::Leaf(pane) => *pane == id,
                PaneLayout::Split { first, second, .. } => contains(first, id) || contains(second, id),
            }
        }
        self.zoomed_pane.is_none_or(|zoomed| zoomed == id)
            && (contains(&self.layout, id)
                || self.floating.iter().any(|layer| !layer.minimized && contains(&layer.layout, id)))
    }

    pub fn layer_index(&self, pane: Uuid) -> Option<usize> {
        self.floating
            .iter()
            .position(|l| l.layout.pane_ids().contains(&pane))
    }

    pub fn focus(&mut self, pane: Uuid) {
        if !self.pane_ids().contains(&pane) {
            return;
        }
        if let Some(i) = self.layer_index(pane) {
            // Notification clicks and server reveals can restore a layer
            // without going through the minimize menu.
            let layer = &mut self.floating[i];
            layer.minimized = false;
            self.last_minimized.retain(|id| *id != layer.id);
        }
        if self.zoomed_pane != Some(pane) {
            self.zoomed_pane = None;
        }
        self.recent_focus.retain(|id| *id != pane);
        self.recent_focus.insert(0, pane);
        if self.focused_pane != pane {
            self.local_focus_changed(pane);
            self.focused_pane = pane;
        }
    }

    /// Follow the focused leaf up to the nearest divider on the requested
    /// axis. Left and up move the divider, regardless of which side has focus.
    pub fn resize_from_key(&mut self, direction: crate::model::Direction, amount: f64) -> bool {
        fn nearest(
            tree: &PaneLayout,
            target: Uuid,
            axis: SplitAxis,
            ancestor: Option<(Uuid, f32)>,
        ) -> Option<(Uuid, f32)> {
            match tree {
                PaneLayout::Leaf(id) => {
                    if *id == target {
                        ancestor
                    } else {
                        None
                    }
                }
                PaneLayout::Split {
                    id,
                    axis: split,
                    ratio,
                    first,
                    second,
                } => {
                    let next = if axis == *split {
                        Some((*id, *ratio))
                    } else {
                        ancestor
                    };
                    nearest(first, target, axis, next)
                        .or_else(|| nearest(second, target, axis, next))
                }
            }
        }
        if self.zoomed_pane.is_some() || !amount.is_finite() || amount <= 0. {
            return false;
        }
        let pane = self.focused_pane;
        let layout = match self.layer_index(pane) {
            Some(i) if self.floating[i].minimized => return false,
            Some(i) => &self.floating[i].layout,
            None => &self.layout,
        };
        let Some((id, ratio)) = nearest(layout, pane, direction.axis(), None) else {
            return false;
        };
        let sign = if direction.before() { -1. } else { 1. };
        let desired = (f64::from(ratio) + sign * amount / 100.).clamp(0.15, 0.85) as f32;
        if desired == ratio {
            return false;
        }
        self.resize_split(id, desired);
        true
    }

    pub fn resize_split(&mut self, id: Uuid, ratio: f32) {
        if self.layout.resize(id, ratio)
            || self.floating.iter_mut().any(|l| l.layout.resize(id, ratio))
        {
            self.pinned_dividers.insert(id);
        }
    }

    #[cfg(test)]
    pub fn split(&mut self, target: Uuid, axis: SplitAxis, new: Uuid) {
        self.split_at(target, axis.into(), new, Uuid::new_v4())
    }
    pub fn split_at(
        &mut self,
        target: Uuid,
        direction: crate::model::Direction,
        new: Uuid,
        divider: Uuid,
    ) {
        self.insert_split(target, direction, new, divider);
        self.focus(new);
    }

    // A server reply can arrive after the user has moved to another pane.
    // Inserting the divider must not also change focus or unminimize a layer.
    pub(crate) fn insert_split(
        &mut self,
        target: Uuid,
        direction: crate::model::Direction,
        new: Uuid,
        divider: Uuid,
    ) {
        let layout = match self.layer_index(target) {
            Some(i) => &mut self.floating[i].layout,
            None => &mut self.layout,
        };
        *layout = layout.split_at(target, direction, new, divider);
        if self.autobalance {
            layout.balance_unpinned(&self.pinned_dividers);
        }
    }

    fn take_from_layer(&mut self, i: usize, target: Uuid) {
        let layer = &mut self.floating[i];
        if let Some(remaining) = layer.layout.remove_leaf(target) {
            layer.layout = remaining;
            layer.anchors.retain(|a| a.block_id != block(target));
        } else {
            let removed = self.floating.remove(i);
            self.last_minimized.retain(|id| *id != removed.id);
        }
    }

    /// Closing selects the neighbour in layout order, unlike moving a
    /// terminal to another tab or minimizing a group (which use recency).
    pub(crate) fn close_leaf(&mut self, target: Uuid) -> bool {
        // On close the first group takes the tiled position, even if it
        // was minimized. Match WorkspaceSessionDomain and block.close.
        if matches!(&self.layout, PaneLayout::Leaf(id) if *id == target) {
            if let Some(first) = self.floating.first_mut() {
                first.minimized = false;
                let next = first.layout.pane_ids()[0];
                if self.focused_pane == target {
                    self.focus(next);
                }
            }
        }
        if target == self.focused_pane {
            let order = if self.layer_index(target).is_some() {
                self.visible_ids()
            } else {
                self.layout.pane_ids()
            };
            if let Some(i) = order.iter().position(|id| *id == target) {
                if let Some(&next) = order.get(i + 1).or_else(|| i.checked_sub(1).map(|j| &order[j])) {
                    self.focus(next);
                }
            }
        }
        if self.zoomed_pane == Some(target) {
            self.zoomed_pane = None;
        }
        let empty = self.remove_pane(target);
        if !empty && !self.pinned_dividers.is_empty() {
            fn contains(layout: &PaneLayout, divider: Uuid) -> bool {
                match layout {
                    PaneLayout::Leaf(_) => false,
                    PaneLayout::Split { id, first, second, .. } => {
                        *id == divider || contains(first, divider) || contains(second, divider)
                    }
                }
            }
            self.pinned_dividers.retain(|id| {
                contains(&self.layout, *id)
                    || self.floating.iter().any(|layer| contains(&layer.layout, *id))
            });
        }
        empty
    }

    /// If the final tiled leaf closes, the first visible floating group
    /// becomes tiled. Only close the tab when no layer survives.
    pub fn remove_pane(&mut self, target: Uuid) -> bool {
        if let Some(i) = self.layer_index(target) {
            let remains = self.floating[i].layout.pane_ids().len() > 1;
            self.take_from_layer(i, target);
            if self.autobalance && remains {
                self.floating[i]
                    .layout
                    .balance_unpinned(&self.pinned_dividers);
            }
        } else if let Some(remaining) = self.layout.remove_leaf(target) {
            self.layout = remaining;
            if self.autobalance {
                self.layout.balance_unpinned(&self.pinned_dividers);
            }
        } else if !self.floating.is_empty() {
            let i = self.floating.iter().position(|l| !l.minimized).unwrap_or(0);
            let layer = self.floating.remove(i);
            self.last_minimized.retain(|id| *id != layer.id);
            self.layout = layer.layout;
        } else {
            return true;
        }
        self.recent_focus.retain(|id| *id != target);
        self.forget_shared_pane(target);
        if self.focused_pane == target {
            let visible = self.visible_ids();
            let next = self
                .recent_focus
                .iter()
                .copied()
                .find(|id| visible.contains(id))
                .unwrap_or(visible[0]);
            self.focus(next);
        }
        false
    }

    #[cfg(any(test, feature = "visual-tests"))]
    pub fn toggle_float(&mut self, canvas: Rect, gap: f32, font: f32) -> bool {
        let source = self.layout.pane_rect(self.focused_pane, canvas, gap);
        let axis = if canvas.w >= canvas.h {
            SplitAxis::Columns
        } else {
            SplitAxis::Rows
        };
        let cell = crate::typography::Typography::default().cell(&crate::typography::default_family(), font, 1.);
        self.toggle_float_at(self.focused_pane, canvas, cell.pane_minimum(true), source, axis)
    }

    pub fn toggle_float_at(
        &mut self,
        pane: Uuid,
        canvas: Rect,
        leaf: (f32, f32),
        source: Option<Rect>,
        fallback: SplitAxis,
    ) -> bool {
        let key = block(pane);
        if let Some(i) = self.layer_index(pane) {
            let restored = self.floating[i]
                .anchors
                .iter()
                .find(|a| a.block_id == key)
                .and_then(|a| self.layout.to_protocol().restoring(&key, a));
            self.layout = if let Some(layout) = restored {
                PaneLayout::from_protocol(&layout)
            } else {
                let sibling = self.layout.pane_ids()[0];
                let mut tree = self.layout.split_leaf(sibling, fallback, pane);
                if self.autobalance {
                    tree.balance_unpinned(&self.pinned_dividers);
                }
                tree
            };
            self.take_from_layer(i, pane);
        } else {
            let Some(anchor) = self.layout.to_protocol().dock_anchor(&key) else {
                return false;
            };
            let Some(source) = source else {
                return false;
            };
            let h = source.h.min(canvas.h * 0.6);
            let layout = PaneLayout::Leaf(pane);
            let rect = Rect::new(source.x, source.y + (source.h - h) * 0.5, source.w, h)
                .clamp(canvas, leaf);
            let Some(remaining) = self.layout.remove_leaf(pane) else {
                return false;
            };
            self.layout = remaining;
            self.floating.push(Layer {
                id: Uuid::new_v4().to_string().to_uppercase(),
                layout,
                unit: rect.normalized(canvas),
                anchors: vec![anchor],
                minimized: false,
            });
        }
        // A newly created pane may finish in an inactive tab, or the
        // user may already have zoomed or focused a different terminal.
        if self.focused_pane == pane {
            self.zoomed_pane = None;
            self.focus(pane);
        }
        true
    }

    pub fn layer_focus(&self, layer: &Layer) -> Option<Uuid> {
        let ids = layer.layout.pane_ids();
        self.recent_focus
            .iter()
            .copied()
            .find(|id| ids.contains(id))
            .or_else(|| ids.first().copied())
    }

    pub fn restore_layer(&mut self, index: usize) {
        let Some(layer) = self.floating.get(index) else {
            return;
        };
        let Some(focus) = self.layer_focus(layer) else {
            return;
        };
        self.focus(focus);
    }

    pub fn toggle_minimize(&mut self, all: bool) {
        let Some(last) = self.floating.iter().rposition(|l| !l.minimized) else {
            if all {
                let restore_all = !self
                    .floating
                    .iter()
                    .any(|l| self.last_minimized.contains(&l.id));
                for l in &mut self.floating {
                    if restore_all || self.last_minimized.contains(&l.id) {
                        l.minimized = false;
                    }
                }
                self.last_minimized.clear();
            } else if let Some(i) = self
                .last_minimized
                .iter()
                .rev()
                .find_map(|id| self.floating.iter().position(|l| l.id == *id))
                .or_else(|| self.floating.len().checked_sub(1))
            {
                self.restore_layer(i);
            }
            return;
        };
        let active = self.layer_index(self.focused_pane).unwrap_or(last);
        self.last_minimized.clear();
        for (i, l) in self.floating.iter_mut().enumerate() {
            if !l.minimized && (all || i == active) {
                self.last_minimized.push(l.id.clone());
                l.minimized = true;
            }
        }
        let visible = self.visible_ids();
        if !visible.contains(&self.focused_pane) {
            let focus = self
                .recent_focus
                .iter()
                .copied()
                .find(|id| visible.contains(id))
                .unwrap_or(visible[0]);
            self.focus(focus);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CANVAS: Rect = Rect {
        x: 0.,
        y: 0.,
        w: 1264.,
        h: 746.,
    };

    #[test]
    fn keyboard_resize_uses_nearest_axis_without_crossing_layer_or_zoom() {
        use crate::model::Direction::*;
        let [a, b, c, d, e, outer, vertical, inner, group] =
            std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.autobalance = false;
        tab.split_at(a, Right, b, outer);
        tab.split_at(b, Down, c, vertical);
        tab.split_at(c, Right, d, inner);
        assert!(tab.resize_from_key(Left, 10.));
        assert_eq!(
            tab.pinned_dividers,
            std::collections::HashSet::from([inner])
        );
        let r = tab
            .layout
            .pane_rect(d, Rect::new(0., 0., 1000., 800.), 0.)
            .unwrap();
        assert_eq!(r, Rect::new(700., 400., 300., 400.));
        assert!(tab.resize_from_key(Up, 150.));
        assert!(tab.pinned_dividers.contains(&vertical));
        assert!(!tab.resize_from_key(Up, 10.));
        assert!(tab.resize_from_key(Down, 150.));
        assert!(!tab.resize_from_key(Down, 10.));
        tab.zoomed_pane = Some(d);
        assert!(!tab.resize_from_key(Right, 10.));
        tab.zoomed_pane = None;
        assert!(tab.toggle_float(CANVAS, 8., 12.));
        tab.split_at(d, Down, e, group);
        let tiled = tab.layout.clone();
        assert!(!tab.resize_from_key(Right, 10.));
        assert!(tab.resize_from_key(Up, 5.));
        assert_eq!(tab.layout, tiled);
        assert!(tab.pinned_dividers.contains(&group));
        for bad in [0., -1., f64::NAN, f64::INFINITY] {
            assert!(!tab.resize_from_key(Down, bad));
        }
    }

    #[test]
    fn close_uses_the_layout_neighbour_and_prunes_only_removed_dividers() {
        let [a, b, c, outer, inner] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split_at(a, crate::model::Direction::Right, b, outer);
        tab.split_at(b, crate::model::Direction::Down, c, inner);
        tab.resize_split(outer, 0.4);
        tab.resize_split(inner, 0.6);
        tab.focus(a);
        tab.focus(b);
        tab.zoomed_pane = Some(b);
        assert!(!tab.close_leaf(b));
        assert_eq!(tab.focused_pane, c);
        assert_eq!(tab.zoomed_pane, None);
        assert_eq!(tab.pinned_dividers, std::collections::HashSet::from([outer]));
        assert!(!tab.close_leaf(c));
        assert_eq!(tab.focused_pane, a);
        assert!(tab.pinned_dividers.is_empty());
    }

    #[test]
    fn last_tile_promotes_the_first_group_even_when_minimized() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        assert!(tab.toggle_float(CANVAS, 8., 12.));
        tab.split(b, SplitAxis::Rows, c);
        tab.toggle_minimize(false);
        tab.split(a, SplitAxis::Columns, d);
        assert!(tab.toggle_float(CANVAS, 8., 12.));
        tab.focus(d);
        let mut background = tab.clone();
        assert!(!background.close_leaf(a));
        assert_eq!(background.focused_pane, d);
        assert_eq!(background.layout.pane_ids(), [b, c]);

        tab.focus(a);
        tab.zoomed_pane = Some(a);
        assert!(!tab.close_leaf(a));
        assert_eq!(tab.layout.pane_ids(), [b, c]);
        assert_eq!(tab.focused_pane, b);
        assert!(tab.zoomed_pane.is_none());
        assert_eq!(tab.visible_ids(), [b, c, d]);
    }

    #[test]
    fn close_in_floating_split_skips_a_minimized_neighbour() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        assert!(tab.toggle_float(CANVAS, 8., 12.));
        tab.split(b, SplitAxis::Rows, c);
        tab.split(a, SplitAxis::Columns, d);
        assert!(tab.toggle_float(CANVAS, 8., 12.));
        tab.toggle_minimize(false);
        tab.focus(a);
        tab.focus(b);
        assert!(!tab.close_leaf(b));
        assert_eq!(tab.focused_pane, c);
        assert!(!tab.close_leaf(c));
        assert_eq!(tab.visible_ids(), [a]);
        assert_eq!(tab.focused_pane, a);
        assert_eq!(tab.floating[0].layout.pane_ids(), [d]);
    }

    #[test]
    fn background_split_keeps_the_current_focus_zoom_and_history() {
        let [a, b, c, divider] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        tab.zoomed_pane = Some(b);
        let history = tab.recent_focus.clone();
        tab.insert_split(a, crate::model::Direction::Up, c, divider);
        assert_eq!(tab.layout.pane_ids(), [c, a, b]);
        assert_eq!(tab.focused_pane, b);
        assert_eq!(tab.zoomed_pane, Some(b));
        assert_eq!(tab.recent_focus, history);
        assert!(tab.layout.resize(divider, 0.36));
    }

    #[test]
    fn float_restores_split_axis_side_ratio_and_id() {
        let [a, b, c] = std::array::from_fn(|_| Uuid::new_v4());
        let mut t = TabModel::single(a);
        assert!(!t.toggle_float(CANVAS, 8., 12.));
        t.split(a, SplitAxis::Columns, b);
        t.split(a, SplitAxis::Rows, c);
        if let PaneLayout::Split { ratio, .. } = &mut t.layout {
            *ratio = 0.37;
        }
        let original = t.layout.to_protocol();
        for pane in [a, b, c] {
            t.focus(pane);
            assert!(t.toggle_float(CANVAS, 8., 12.));
            let snapshot = t.floating[0].snapshot();
            t.floating[0] = Layer::from_snapshot(&snapshot);
            assert_eq!(t.floating[0].snapshot(), snapshot);
            assert!(t.toggle_float(CANVAS, 8., 12.));
            assert_eq!(t.layout.to_protocol(), original);
        }
    }

    #[test]
    fn focusing_a_hidden_pane_removes_only_its_layer_from_minimize_history() {
        let [a, b, c] = std::array::from_fn(|_| Uuid::new_v4());
        let mut t = TabModel::single(a);
        for pane in [b, c] {
            t.split(a, SplitAxis::Columns, pane);
            t.toggle_float(CANVAS, 8., 12.);
            t.focus(a);
        }
        let remaining = t.floating[t.layer_index(c).unwrap()].id.clone();
        t.toggle_minimize(true);
        assert_eq!(t.last_minimized.len(), 2);
        t.focus(b);
        assert!(t.presents_pane(b) && !t.presents_pane(c));
        assert_eq!(t.last_minimized, [remaining]);
    }

    #[test]
    fn minimize_restores_only_last_group_and_promotes_on_close() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut t = TabModel::single(a);
        t.split(a, SplitAxis::Columns, b);
        t.toggle_float(CANVAS, 8., 12.);
        t.split(b, SplitAxis::Rows, c);
        t.toggle_minimize(false);
        assert_eq!(t.visible_ids(), [a]);
        assert!(t.presents_pane(a) && !t.presents_pane(b) && !t.presents_pane(c));
        t.split(a, SplitAxis::Columns, d);
        t.toggle_float(CANVAS, 8., 12.);
        t.toggle_minimize(true);
        assert_eq!(t.visible_ids(), [a]);
        t.toggle_minimize(true);
        assert_eq!(t.visible_ids(), [a, d]);
        assert!(t.presents_pane(d) && !t.presents_pane(c));
        assert!(!t.remove_pane(a));
        assert_eq!(t.layout.pane_ids(), [d]);
        t.toggle_minimize(false);
        assert_eq!(t.focused_pane, c);
        assert!(!t.remove_pane(c));
        assert_eq!(t.pane_ids(), [d, b]);
        assert!(!t.remove_pane(d));
        assert!(t.floating.is_empty());
        assert!(t.remove_pane(b));
    }

    #[test]
    fn mac_frame_and_all_resize_edges() {
        let a = Uuid::new_v4();
        let mut t = TabModel::single(a);
        t.split(a, SplitAxis::Columns, Uuid::new_v4());
        t.toggle_float(CANVAS, 8., 12.);
        let min = (260., 79.);
        let frame = t.floating[0].unit.project(CANVAS, min, 1.);
        assert_eq!(frame, Rect::new(636., 149., 628., 448.));
        let frame = frame.drag(CANVAS, min, (0, 0), -200., -30.);
        for x in -1..=1 {
            for y in -1..=1 {
                let moved = frame.drag(CANVAS, min, (x, y), -10000. * x as f32, -10000. * y as f32);
                assert_eq!(moved.w, if x == 0 { frame.w } else { min.0 });
                assert_eq!(moved.h, if y == 0 { frame.h } else { min.1 });
                if x < 0 {
                    assert_eq!(frame.x + frame.w, moved.x + moved.w);
                }
                if y < 0 {
                    assert_eq!(frame.y + frame.h, moved.y + moved.h);
                }
                assert_eq!(moved, moved.normalized(CANVAS).project(CANVAS, min, 1.));
            }
        }
    }
}

/// Top left, top right, bottom left and bottom right, in that order.
/// Only the outside corners of a floating group are rounded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LayerCorners(pub [bool; 4]);

impl LayerCorners {
    pub fn split(self, axis: SplitAxis, first: bool) -> Self {
        let [tl, tr, bl, br] = self.0;
        match axis {
            SplitAxis::Columns => Self([tl && first, tr && !first, bl && first, br && !first]),
            SplitAxis::Rows => Self([tl && first, tr && first, bl && !first, br && !first]),
        }
    }
}

#[test]
fn zoomed_siblings_stay_in_the_layout_but_cannot_receive_pointer_input() {
    let [a, b, other] = std::array::from_fn(|_| Uuid::new_v4());
    let mut tab = TabModel::single(a);
    tab.layout = tab.layout.split_leaf(a, SplitAxis::Columns, b);
    assert!(tab.presents_pane(a) && tab.presents_pane(b));
    tab.zoomed_pane = Some(b);
    assert!(tab.visible_ids().contains(&a));
    assert!(!tab.presents_pane(a) && tab.presents_pane(b));
    tab.zoomed_pane = None;
    assert!(tab.presents_pane(a) && !tab.presents_pane(other));
}

#[test]
fn only_round_the_group_perimeter() {
    let outer = LayerCorners([true; 4]);
    let left = outer.split(SplitAxis::Columns, true);
    assert_eq!(left.0, [true, false, true, false]);
    assert_eq!(
        left.split(SplitAxis::Rows, false).0,
        [false, false, true, false]
    );
    assert_eq!(left.split(SplitAxis::Columns, false).0, [false; 4]);
}

#[test]
fn automatic_balance_preserves_dragged_dividers_and_counts_parallel_regions() {
    use crate::model::Direction;
    let [a, b, c, d, e, first, second, third, fourth] = std::array::from_fn(|_| Uuid::new_v4());
    let mut tab = TabModel::single(a);
    let ratio = |t: &TabModel| match t.layout {
        PaneLayout::Split { ratio, .. } => ratio,
        _ => panic!("split expected"),
    };
    tab.split_at(a, Direction::Right, b, first);
    tab.split_at(b, Direction::Right, c, second);
    assert_eq!(ratio(&tab), 1. / 3.);
    tab.split_at(c, Direction::Down, d, third);
    assert_eq!(ratio(&tab), 1. / 3.);
    tab.resize_split(first, 0.42);
    tab.split_at(a, Direction::Right, e, fourth);
    assert_eq!(ratio(&tab), 0.42);
    tab.remove_pane(e);
    assert_eq!(ratio(&tab), 0.42);
    assert_eq!(
        ratio(&TabModel {
            layout: tab.layout.balanced(),
            ..tab.clone()
        }),
        1. / 3.
    );
    tab.pinned_dividers.clear();
    tab.autobalance = false;
    tab.remove_pane(b);
    assert_eq!(ratio(&tab), 0.42);
    tab.autobalance = true;
    tab.remove_pane(d);
    assert_eq!(ratio(&tab), 0.5);
}
