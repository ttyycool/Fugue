use super::*;
use crate::model::{Direction, TabModel};

#[derive(Clone, Copy)]
struct Frame {
    id: Uuid,
    rect: Rect,
    layer: Option<usize>,
}

// PaneNavigation.target in PaneGeometry.swift. Keep traversal order on ties,
// including panes whose edges differ by at most half a logical pixel.
fn target(frames: &[Frame], from: Uuid, direction: Direction, moving: bool) -> Option<Uuid> {
    let source = frames.iter().find(|f| f.id == from)?;
    let edges = |r: Rect| {
        if direction.axis() == SplitAxis::Columns {
            (r.x, r.x + r.w, r.y, r.y + r.h)
        } else {
            (r.y, r.y + r.h, r.x, r.x + r.w)
        }
    };
    let (a, b, c, d) = edges(source.rect);
    let candidates = frames.iter().filter(|f| !moving || f.layer == source.layer);
    let (near, far) = candidates.clone().fold((a, b), |(lo, hi), f| {
        let (x, y, ..) = edges(f.rect);
        (lo.min(x), hi.max(y))
    });
    let mut best: Option<(Uuid, bool, f32, f32)> = None;
    for f in candidates.filter(|f| f.id != from) {
        let (x, y, u, v) = edges(f.rect);
        if d.min(v) <= c.max(u) {
            continue;
        }
        let gap = if direction.before() { a - y } else { x - b };
        let wraps = gap < -0.5;
        let distance = if wraps { gap + far - near } else { gap.max(0.) };
        let offset = ((c + d - u - v) * 0.5).abs();
        if let Some((_, wrapped, dist, off)) = best {
            if (!wrapped && wraps)
                || (wrapped == wraps
                    && (dist < distance - 0.5
                        || ((dist - distance).abs() <= 0.5 && off <= offset + 0.5)))
            {
                continue;
            }
        }
        best = Some((f.id, wraps, distance, offset));
    }
    best.map(|b| b.0)
}

#[derive(Default)]
pub(super) struct PaneActions {
    pub(super) fullscreen: bool,
    pub(super) floating: Option<bool>,
    layers: bool,
    zoomed: bool,
    frames: Vec<Frame>,
    source: Uuid,
    columns: bool,
    rows: bool,
    can_detach: bool,
    can_join: bool,
    can_present: bool,
    tab_position: Option<(usize, usize)>,
}

impl PaneActions {
    pub(super) fn for_tab(
        tab: &TabModel,
        canvas: Rect,
        gap: f32,
        scale: f32,
        prefs: &FuguePreferences,
    ) -> Self {
        Self::for_target(tab, tab.focused_pane, canvas, gap, scale, prefs)
    }

    fn for_target(
        tab: &TabModel,
        source: Uuid,
        canvas: Rect,
        gap: f32,
        scale: f32,
        prefs: &FuguePreferences,
    ) -> Self {
        let layer = tab.layer_index(source);
        let mut frames = Vec::new();
        let tiled = Space::tiled(canvas, gap, scale, prefs);
        tiled.collect(&tab.layout, None, &mut frames);
        for (index, group) in tab
            .floating
            .iter()
            .enumerate()
            .filter(|(_, l)| !l.minimized)
        {
            let frame =
                group
                    .unit
                    .project(canvas, group.layout.minimum(tiled.floating_leaf), scale);
            Space::floating(frame, tiled.floating_leaf).collect(
                &group.layout,
                Some(index),
                &mut frames,
            );
        }
        let fits = |axis| {
            if let Some(i) = layer {
                let candidate = tab.floating[i].layout.split_leaf(source, axis, Uuid::nil());
                let (w, h) = candidate.minimum(tiled.floating_leaf);
                w <= canvas.w && h <= canvas.h
            } else {
                let candidate = tab.layout.split_leaf(source, axis, Uuid::nil());
                let (w, h) = minimum(&candidate, tiled.leaf, gap);
                w <= tiled.area.w && h <= tiled.area.h
            }
        };
        Self {
            source,
            frames,
            fullscreen: false,
            can_detach: tab.pane_ids().len() > 1,
            can_join: false,
            can_present: false,
            tab_position: None,
            columns: fits(SplitAxis::Columns),
            rows: fits(SplitAxis::Rows),
            floating: if layer.is_some() {
                Some(true)
            } else if tab.layout.pane_ids().len() > 1 {
                Some(false)
            } else {
                None
            },
            zoomed: tab.zoomed_pane.is_some(),
            layers: !tab.floating.is_empty(),
        }
    }
    pub(super) fn destination(&self, d: Direction, moving: bool) -> Option<Uuid> {
        if moving && self.zoomed {
            return None;
        }
        target(&self.frames, self.source, d, moving)
    }
    pub(super) fn split(&self, command: AppCommand) -> Option<Direction> {
        use AppCommand::*;
        match command {
            SplitLeft if self.columns => Some(Direction::Left),
            SplitUp if self.rows => Some(Direction::Up),
            SplitColumns if self.columns => Some(Direction::Right),
            SplitRows if self.rows => Some(Direction::Down),
            SplitBestFit => {
                let r = self
                    .frames
                    .iter()
                    .find(|frame| frame.id == self.source)?
                    .rect;
                if self.columns && (r.w >= r.h || !self.rows) {
                    Some(Direction::Right)
                } else if self.rows {
                    Some(Direction::Down)
                } else {
                    None
                }
            }
            _ => None,
        }
    }
    // CommandPaletteView omits redundant navigation rows. The Window
    // menu and Ctrl+Tab still select the only tab, restoring its split.
    pub(super) fn listed_in_palette(&self, cmd: AppCommand) -> bool {
        match cmd {
            AppCommand::PreviousTab | AppCommand::NextTab => {
                self.tab_position.is_some_and(|(_, count)| count > 1)
            }
            _ => self.allowed(cmd),
        }
    }

    pub(super) fn allowed(&self, cmd: AppCommand) -> bool {
        use AppCommand::*;
        match cmd {
            SplitLeft | SplitUp | SplitColumns | SplitRows | SplitBestFit => {
                self.split(cmd).is_some()
            }
            CloseOtherPanes => self.layers || self.frames.len() > 1,
            PreviousTab | NextTab => self.tab_position.is_some(),
            CloseOtherTabs => {
                self.tab_position.is_some_and(|(_, count)| count > 1)
            }
            MoveTab(delta) => self.tab_position.is_some_and(|(i, count)| {
                i.checked_add_signed(delta as isize)
                    .is_some_and(|next| next < count)
            }),
            MoveTabToWindow => self.can_present,
            MovePaneToTab => self.can_join,
            MovePaneToNewTab => self.can_detach,
            MovePane(d) => self.destination(d, true).is_some(),
            FocusPane(_) | FocusPreviousPane | FocusNextPane | BalanceSplits | ClosePane => {
                self.frames.len() > 1
            }
            ZoomPane => self.zoomed || self.layers || self.frames.len() > 1,
            MinimizeAllFloating | MinimizeFloating => self.layers,
            ToggleFloating => self.floating.is_some(),
            NewFloatingPane => !self.frames.is_empty(),
            _ => true,
        }
    }
    #[cfg(test)]
    pub(super) fn sample() -> Self {
        let source = Uuid::new_v4();
        Self {
            source,
            frames: vec![Frame {
                id: source,
                rect: Rect::new(0., 0., 1200., 720.),
                layer: None,
            }],
            columns: true,
            rows: true,
            ..Self::default()
        }
    }
}

// Rendering and navigation must agree about the constrained divider position.
// Keep the model ratio intact across temporary undersized window bounds.
#[derive(Clone, Copy)]
pub(super) struct Space {
    pub(super) area: Rect,
    leaf: (f32, f32),
    pub(super) floating_leaf: (f32, f32),
    pub(super) gap: f32,
}
impl Space {
    pub(super) fn tiled(canvas: Rect, gap: f32, scale: f32, prefs: &FuguePreferences) -> Self {
        let cell = prefs.terminal_cell(scale);
        let leaf = cell.pane_minimum(prefs.show_pane_headers);
        Self {
            area: Rect::new(0., 0., canvas.w + 2. * canvas.x, canvas.h + 2. * canvas.y),
            leaf,
            floating_leaf: cell.pane_minimum(true),
            gap,
        }
    }
    pub(super) fn floating(area: Rect, leaf: (f32, f32)) -> Self {
        Self {
            area,
            leaf,
            floating_leaf: leaf,
            gap: 0.,
        }
    }
    pub(super) fn required_size(self, tabs: &[TabModel], float_margin: f32) -> (f32, f32) {
        let mut required = self.leaf;
        for tab in tabs {
            let (w, h) = minimum(&tab.layout, self.leaf, self.gap);
            required.0 = required.0.max(w);
            required.1 = required.1.max(h);
            for group in &tab.floating {
                let (w, h) = minimum(&group.layout, self.floating_leaf, 0.);
                required.0 = required.0.max(w + float_margin);
                required.1 = required.1.max(h + float_margin);
            }
        }
        required
    }
    /// Use the same clamped frames as the tiled renderer. Compact mode
    /// includes the outer four points that are reserved for floating handles.
    pub(super) fn float_placement(self, tab: &TabModel, pane: Uuid) -> (Option<Rect>, SplitAxis) {
        let mut frames = Vec::new();
        self.collect(&tab.layout, None, &mut frames);
        let source = frames
            .iter()
            .find(|f| f.id == pane)
            .map(|f| f.rect);
        if source.is_some() {
            return (source, SplitAxis::Columns);
        }
        let first = frames[0];
        let axes = if first.rect.w >= first.rect.h {
            [SplitAxis::Columns, SplitAxis::Rows]
        } else {
            [SplitAxis::Rows, SplitAxis::Columns]
        };
        let best = axes
            .into_iter()
            .find(|&axis| self.fits(&tab.layout.split_leaf(first.id, axis, Uuid::nil())));
        (None, best.unwrap_or(SplitAxis::Columns))
    }

    pub(super) fn fits(self, tree: &PaneLayout) -> bool {
        let (w, h) = minimum(tree, self.leaf, self.gap);
        w <= self.area.w && h <= self.area.h
    }
    pub(super) fn divide(
        self,
        axis: SplitAxis,
        ratio: f32,
        first: &PaneLayout,
        second: &PaneLayout,
    ) -> (Self, Self, f32, (f32, f32)) {
        let horizontal = axis == SplitAxis::Columns;
        let span = |node| {
            let (w, h) = minimum(node, self.leaf, self.gap);
            if horizontal {
                w
            } else {
                h
            }
        };
        let available = ((if horizontal { self.area.w } else { self.area.h }) - self.gap).max(0.);
        let a = span(first);
        let b = span(second);
        let limits = if available > 0. && a + b <= available {
            let low = a / available;
            (low, (1. - b / available).max(low))
        } else {
            let shared = a / (a + b).max(1.);
            (shared, shared)
        };
        let ratio = ratio.clamp(limits.0, limits.1);
        let (mut left, mut right) = (self, self);
        let length = available * ratio;
        if horizontal {
            left.area.w = length;
            right.area.x += length + self.gap;
            right.area.w = available - length;
        } else {
            left.area.h = length;
            right.area.y += length + self.gap;
            right.area.h = available - length;
        }
        (left, right, ratio, limits)
    }
    fn collect(self, tree: &PaneLayout, layer: Option<usize>, out: &mut Vec<Frame>) {
        match tree {
            PaneLayout::Leaf(id) => out.push(Frame {
                id: *id,
                rect: self.area,
                layer,
            }),
            PaneLayout::Split {
                axis,
                ratio,
                first,
                second,
                ..
            } => {
                let (left, right, ..) = self.divide(*axis, *ratio, first, second);
                left.collect(first, layer, out);
                right.collect(second, layer, out);
            }
        }
    }
}

fn minimum(tree: &PaneLayout, leaf: (f32, f32), gap: f32) -> (f32, f32) {
    let PaneLayout::Split {
        axis,
        first,
        second,
        ..
    } = tree
    else {
        return leaf;
    };
    let (a, b) = minimum(first, leaf, gap);
    let (c, d) = minimum(second, leaf, gap);
    match axis {
        SplitAxis::Columns => (a + gap + c, b.max(d)),
        SplitAxis::Rows => (a.max(c), b + gap + d),
    }
}

impl FugueWorkspace {
    // A background header uses its own split geometry. Recheck it before
    // focusing anything, including when the window shrank during the press.
    pub(super) fn header_action_allowed(&self, id: Uuid, cmd: AppCommand, window: &Window) -> bool {
        let Some(tab) = self.active_session().and_then(|s| s.active_tab())
            .filter(|t| t.presents_pane(id)) else { return false };
        if cmd == AppCommand::ClosePane {
            return tab.pane_ids().len() > 1;
        }
        if matches!(cmd, AppCommand::SplitColumns | AppCommand::SplitRows) && tab.zoomed_pane.is_some() {
            return false;
        }
        PaneActions::for_target(
            tab, id, self.floating_canvas(window), self.prefs.pane_style.gap_px(),
            window.scale_factor(), &self.prefs,
        ).allowed(cmd)
    }

    pub(super) fn pane_actions(&self, window: &Window) -> PaneActions {
        let mut state = self.active_session()
            .and_then(|s| s.active_tab())
            .map(|tab| {
                let mut actions = PaneActions::for_tab(
                    tab,
                    self.floating_canvas(window),
                    self.prefs.pane_style.gap_px(),
                    window.scale_factor(),
                    &self.prefs,
                );
                let source = self.pane_source();
                actions.tab_position = self.active_session().and_then(|s| {
                    s.tabs
                        .iter()
                        .position(|t| t.id == tab.id)
                        .map(|i| (i, s.tabs.len()))
                });
                actions.can_present = self.can_present_tab(tab.id);
                actions.can_detach &= source.is_some();
                actions.can_join = source.is_some_and(|src| self.has_destination(src, window));
                actions
            })
            .unwrap_or_default();
        state.fullscreen = window.is_fullscreen();
        state
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use AppCommand::*;
    use Direction::*;

    #[test]
    fn window_menu_moves_only_toward_an_existing_neighbor() {
        let mut actions = PaneActions::default();
        assert!(!actions.allowed(NextTab));
        assert!(!actions.listed_in_palette(PreviousTab));
        for (index, count, previous, next) in [
            (0, 1, false, false), (0, 3, false, true),
            (1, 3, true, true), (2, 3, true, false),
        ] {
            actions.tab_position = Some((index, count));
            assert_eq!(actions.allowed(MoveTab(-1)), previous);
            assert_eq!(actions.allowed(MoveTab(1)), next);
            for command in [NextTab, PreviousTab] {
                assert!(actions.allowed(command));
                assert_eq!(actions.listed_in_palette(command), count > 1);
            }
            assert_eq!(actions.allowed(CloseOtherTabs), count > 1);
            assert_eq!(actions.listed_in_palette(CloseOtherTabs), count > 1);
        }
    }

    fn actions(tab: &TabModel, w: f32, h: f32) -> PaneActions {
        PaneActions::for_tab(
            tab,
            Rect::new(0., 0., w, h),
            6.,
            1.,
            &FuguePreferences::default(),
        )
    }
    #[test]
    fn floating_uses_displayed_bounds_and_docks_a_new_leaf_only() {
        let [a, b, c, divider] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split_at(a, Right, b, divider);
        tab.resize_split(divider, 0.9);
        let canvas = Rect::new(4., 4., 792., 592.);
        let space = Space::tiled(canvas, 0., 1., &FuguePreferences::default());
        let (source, axis) = space.float_placement(&tab, tab.focused_pane);
        assert_eq!(source.unwrap().w, 260.);
        assert!(tab.toggle_float_at(tab.focused_pane, canvas, space.floating_leaf, source, axis));
        let original = tab.floating[0].clone();
        tab.split(b, SplitAxis::Columns, c);
        let (source, axis) = space.float_placement(&tab, tab.focused_pane);
        assert_eq!(source, None);
        assert_eq!(axis, SplitAxis::Columns);
        assert!(tab.toggle_float_at(tab.focused_pane, canvas, space.floating_leaf, source, axis));
        assert_eq!(tab.layout.pane_ids(), vec![a, c]);
        assert_eq!(tab.floating, vec![original]);
        assert_eq!(tab.focused_pane, c);
    }
    #[test]
    fn nested_minimums_and_undersized_windows() {
        let a = Uuid::new_v4();
        let mut tab = TabModel::single(a);
        // Exercise the minimum-size clamps on an intentionally uneven tree.
        tab.autobalance = false;
        tab.split(a, SplitAxis::Columns, Uuid::new_v4());
        tab.split(a, SplitAxis::Columns, Uuid::new_v4());
        let fit = actions(&tab, 792., 500.);
        for f in fit.frames {
            assert!((f.rect.w - 260.).abs() < 0.01);
        }
        let small = actions(&tab, 470., 280.);
        let widths = small.frames.iter().map(|f| f.rect.w).collect::<Vec<_>>();
        assert!(widths.iter().all(|w| *w > 0.));
        assert!((widths.iter().sum::<f32>() + 12. - 470.).abs() < 0.01);
        assert!((widths[0] - widths[2]).abs() < 3.);
        let large = actions(&tab, 1400., 700.);
        assert_eq!(large.frames[2].rect.w, 697.);
    }

    #[test]
    fn split_order_ids_and_mirrored_frames() {
        for d in Direction::ALL {
            let (a, b, divider) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
            let tree = PaneLayout::Leaf(a).split_at(a, d, b, divider);
            let PaneLayout::Split {
                id,
                axis,
                first,
                second,
                ..
            } = &tree
            else {
                panic!()
            };
            assert_eq!(*id, divider);
            assert_eq!(*axis, d.axis());
            assert_eq!(
                tree.pane_ids(),
                if d.before() { vec![b, a] } else { vec![a, b] }
            );
            let (left, right, ..) = Space::floating(Rect::new(0., 0., 1200., 800.), (260., 82.))
                .divide(*axis, 0.5, first, second);
            let added = if d.before() { left.area } else { right.area };
            assert_eq!(added.x, if d == Right { 600. } else { 0. });
            assert_eq!(added.y, if d == Down { 400. } else { 0. });
            assert_eq!(PaneLayout::from_protocol(&tree.to_protocol()), tree);
        }
    }

    #[test]
    fn floating_action_is_searchable_with_a_terminal_and_hidden_without_one() {
        let tab = TabModel::single(Uuid::new_v4());
        let prefs = FuguePreferences {
            language: Language::English,
            ..Default::default()
        };
        for (actions, expected) in [
            (PaneActions::default(), false),
            (actions(&tab, 480., 300.), true),
            (actions(&tab, 1280., 800.), true),
        ] {
            let items = FugueWorkspace::filtered_palette_items("scratchpad", &prefs, &actions);
            assert_eq!(items.iter().any(|e| e.command == NewFloatingPane), expected);
        }
    }

    #[test]
    fn best_fit_fallback_and_palette_visibility() {
        let mut tab = TabModel::single(Uuid::new_v4());
        let wide = actions(&tab, 1000., 600.);
        assert_eq!(wide.split(SplitBestFit), Some(Right));
        assert_eq!(actions(&tab, 800., 1000.).split(SplitBestFit), Some(Down));
        assert_eq!(actions(&tab, 490., 300.).split(SplitBestFit), Some(Down));
        assert_eq!(actions(&tab, 260., 90.).split(SplitBestFit), None);
        let items = FugueWorkspace::filtered_palette_items(
            "split pane",
            &FuguePreferences {
                language: Language::English,
                tab_style: TabStyle::Above,
                ..Default::default()
            },
            &wide,
        );
        assert_eq!(
            &items
                .iter()
                .take(2)
                .map(|item| item.command)
                .collect::<Vec<_>>(),
            &[SplitUp, SplitLeft]
        );
        for cmd in [
            FocusPane(Right),
            MovePane(Left),
            BalanceSplits,
            ClosePane,
            ZoomPane,
            MinimizeFloating,
        ] {
            assert!(!wide.allowed(cmd));
        }
        tab.split(tab.focused_pane, SplitAxis::Columns, Uuid::new_v4());
        let two = actions(&tab, 700., 650.);
        assert!(!two.allowed(SplitLeft));
        assert!(two.allowed(SplitUp) && two.allowed(MovePane(Left)) && !two.allowed(MovePane(Up)));
        tab.zoomed_pane = Some(tab.focused_pane);
        let zoom = actions(&tab, 700., 650.);
        assert!(!zoom.allowed(MovePane(Left)) && zoom.allowed(FocusPane(Left)));
    }

    #[test]
    fn navigation_wrap_alignment_and_tie_order() {
        let [a, b, c, d] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        tab.split(b, SplitAxis::Rows, c);
        let initial = actions(&tab, 1200., 800.);
        assert_eq!(target(&initial.frames, a, Right, false), Some(b));
        assert_eq!(target(&initial.frames, c, Right, false), Some(a));
        assert_eq!(target(&initial.frames, b, Up, false), Some(c));
        assert_eq!(target(&initial.frames, a, Down, false), None);
        tab.split(a, SplitAxis::Rows, d);
        let grid = actions(&tab, 1200., 800.);
        assert_eq!(grid.destination(Right, true), Some(c));
        assert_eq!(grid.destination(Down, false), Some(a));
        tab.layout.swap(d, c);
        assert_eq!(tab.layout.pane_ids(), [a, c, b, d]);
        assert_eq!(tab.focused_pane, d);
    }

    #[test]
    fn focus_crosses_layers_but_moves_stay_inside() {
        let [a, b, c] = std::array::from_fn(|_| Uuid::new_v4());
        let mut tab = TabModel::single(a);
        tab.split(a, SplitAxis::Columns, b);
        assert!(tab.toggle_float(Rect::new(0., 0., 1200., 800.), 6., 12.));
        let one = actions(&tab, 1200., 800.);
        assert_eq!(one.destination(Left, false), Some(a));
        assert_eq!(one.destination(Left, true), None);
        tab.split(b, SplitAxis::Rows, c);
        let two = actions(&tab, 1200., 800.);
        assert_eq!(two.destination(Up, true), Some(b));
        tab.toggle_minimize(false);
        let hidden = actions(&tab, 1200., 800.);
        assert!(!hidden.allowed(FocusPane(Left)));
        assert!(hidden.allowed(MinimizeFloating) && hidden.allowed(ZoomPane));
    }

    #[test]
    fn shortcuts_route_all_directions() {
        let keys = FuguePreferences::default().shortcuts;
        for d in Direction::ALL {
            for (prefix, cmd) in [
                ("ctrl-alt-", FocusPane(d)),
                ("ctrl-alt-shift-", MovePane(d)),
            ] {
                let stroke = gpui::Keystroke::parse(&format!("{prefix}{}", d.wire())).unwrap();
                assert_eq!(
                    keys.lookup(&crate::shortcuts::stroke(&stroke))
                        .unwrap()
                        .command,
                    cmd
                );
            }
        }
    }
}
