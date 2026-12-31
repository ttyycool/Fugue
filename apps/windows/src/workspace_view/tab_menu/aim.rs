//! A slanted path to a submenu can cross several other commands. Keep the
//! current branch until the pointer turns away, enters it, or pauses.
use super::*;

pub(in crate::workspace_view) const GRACE: Duration = HOVER.saturating_mul(2);

#[derive(Clone, Copy)]
pub(in crate::workspace_view) struct Edge {
    x: f32,
    top: f32,
    bottom: f32,
    parent_left: f32,
    parent_right: f32,
}

impl Edge {
    pub(in crate::workspace_view) fn new(parent: (f32, f32), child: (f32, f32, f32), height: f32) -> Self {
        let (left, top, width) = child;
        Self {
            x: if left < parent.0 { left + width } else { left },
            top,
            bottom: top + height,
            parent_left: parent.0,
            parent_right: parent.0 + parent.1,
        }
    }

    pub(in crate::workspace_view) fn towards(self, origin: Point<Pixels>, last: Point<Pixels>, next: Point<Pixels>) -> bool {
        let x = f32::from(origin.x);
        let distance = self.x - x;
        let step = f32::from(next.x - last.x);
        if !(self.parent_left..=self.parent_right).contains(&x)
            || step * distance <= 0.
            || (self.x - f32::from(next.x)) * distance < 0.
        {
            return false;
        }
        // Project the path from the departure point onto the near edge of
        // the actual menu, including viewport clipping and leftward flips.
        let y = f32::from(origin.y)
            + f32::from(next.y - origin.y) * distance / f32::from(next.x - origin.x);
        (self.top - PAD..=self.bottom + PAD).contains(&y)
    }
}

#[derive(Clone, Copy)]
pub(super) struct Travel {
    level: Level,
    row: usize,
    origin: Point<Pixels>,
    start: Instant,
}

impl Menu {
    pub(super) fn point_at(
        &mut self,
        level: Level,
        row: usize,
        position: Point<Pixels>,
        edge: Option<Edge>,
        now: Instant,
    ) {
        let last = std::mem::replace(&mut self.last, position);
        let parent = match level {
            Level::Root if self.expanded => Some(self.parent()),
            Level::Child => self.nested.parent,
            _ => None,
        };
        let previous = self.travel.take().filter(|t| t.level == level);
        if let Some(edge) = edge {
            if parent.is_some() && self.selection(level) == parent && parent != Some(row) {
                let origin = previous.map_or(last, |t| t.origin);
                let start = previous.map_or(now, |t| t.start);
                if now < start + GRACE && edge.towards(origin, last, position) {
                    self.switch = None;
                    self.nested.pending = None;
                    self.travel = Some(Travel {
                        level,
                        row,
                        origin,
                        start,
                    });
                    return;
                }
            }
        }
        self.hover(level, row, now);
    }

    pub(super) fn finish_travel(&mut self, now: Instant) -> bool {
        if let Some(t) = self.travel.filter(|t| now >= t.start + GRACE) {
            self.travel = None;
            // The dwell time is already paid. The caller processes the
            // pending branch switch in this same tick.
            self.hover(t.level, t.row, t.start);
            return true;
        }
        false
    }

    #[cfg(test)]
    pub(super) fn tracking_row(&self, level: Level, row: usize) -> bool {
        // A drag-release activates the row under the pointer, even while
        // the previous branch is still highlighted during diagonal travel.
        self.travel.map_or_else(
            || self.selection(level) == Some(row),
            |t| t.level == level && t.row == row,
        )
    }
}
