//! ProgramIconStack. Pane identity survives focus changes and program replacement.
use super::interface_ui::BadgeSlot;
use super::*;
use crate::{config::ShellIcon, model::TabModel, theme::hex};
use std::time::Instant;

impl BadgeSlot {
    // NativeTabStripView.iconPane tests the full tab height, with the
    // foremost tile winning each overlap. Use the logical layer widths,
    // not the extra padding around the painted and rotated artwork.
    pub(super) fn icon_index(self, tab_x: f32) -> Option<usize> {
        let (inset, side) = if self.prominent { (12., 22.) } else { (10., 18.) };
        let x = tab_x - inset;
        if self.count < 2 || !(0.0..=self.width).contains(&x) {
            return None;
        }
        (0..self.count).find(|&i| {
            let (start, scale, _) = self.layer(i);
            (start..=start + side * scale).contains(&x)
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
struct Pose {
    x: f32,
    scale: f32,
    tilt: f32,
    alpha: f32,
}
impl Pose {
    fn hidden(self) -> Self {
        Self {
            scale: self.scale * 0.85,
            alpha: 0.,
            ..self
        }
    }
    fn mix(self, to: Self, t: f32) -> Self {
        let lerp = |a: f32, b: f32| a + (b - a) * t;
        Self {
            x: lerp(self.x, to.x),
            scale: lerp(self.scale, to.scale),
            tilt: lerp(self.tilt, to.tilt),
            alpha: lerp(self.alpha, to.alpha).clamp(0., 1.),
        }
    }
}

// Keep a value snapshot for each layer. A fading pane or a released
// tear-off no longer has to exist in the source window's session.
#[derive(Clone)]
pub(super) struct Icon {
    id: Uuid,
    program: usize,
    mark: Option<SharedString>,
}

pub(super) fn tab_icons(tab: &TabModel, session: &SessionModel, count: usize) -> Vec<Icon> {
    tab.icon_panes(count)
        .into_iter()
        .filter_map(|id| {
            let pane = session.panes.get(&id)?;
            Some(Icon {
                id,
                program: crate::program::for_pane(pane),
                mark: pane.command_initial(),
            })
        })
        .collect()
}

// The closing row reuses the last painted layers, including partially
// faded programs and panes already on their way out. No live pane handles.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Tile {
    mark: Option<SharedString>,
    program: usize,
    pose: Pose,
    colored: bool,
    offset: f32,
}

fn fade(seconds: f32) -> f32 {
    crate::config::Motion::ease_in_out(seconds / 0.09)
}

struct Layer {
    id: Uuid,
    mark: Option<SharedString>,
    front: bool,
    from: Pose,
    to: Pose,
    program: usize,
    outgoing: Vec<(usize, f32)>,
    changed: Instant,
}
impl Layer {
    fn artwork(&self, now: Instant) -> impl Iterator<Item = (usize, f32)> + '_ {
        let t = if self.outgoing.is_empty() {
            1.
        } else {
            fade(now.saturating_duration_since(self.changed).as_secs_f32())
        };
        self.outgoing
            .iter()
            .map(move |&(id, w)| (id, w * (1. - t)))
            .chain(std::iter::once((self.program, t)))
            .filter(|&(_, w)| w > 0.001)
    }
    fn update_program(&mut self, program: usize, now: Instant, animate: bool) {
        if !animate || now.saturating_duration_since(self.changed) >= Duration::from_millis(90) {
            self.outgoing.clear();
        }
        if self.program != program {
            if animate {
                self.outgoing = self.artwork(now).collect();
            }
            self.program = program;
            self.changed = now;
        }
    }
}

#[derive(Default)]
pub(super) struct Stack {
    layers: Vec<Layer>,
    slot: Option<BadgeSlot>,
    start_width: f32,
    start_spacing: f32,
    started: Option<Instant>,
    #[cfg(feature = "visual-tests")]
    pub(super) sample_time: Option<Instant>,
}

impl Stack {
    fn tiles(
        &self,
        now: Instant,
        t: f32,
        offset: f32,
        mode: crate::config::TabIconColor,
        selected: bool,
    ) -> impl Iterator<Item = Tile> + '_ {
        self.layers.iter().rev().flat_map(move |layer| {
            let pose = layer.from.mix(layer.to, t);
            let colored = mode.colored(selected, layer.front);
            layer.artwork(now).filter_map(move |(program, weight)| {
                let alpha = weight * pose.alpha;
                (alpha > 0.001).then_some(Tile {
                    mark: layer.mark.clone(),
                    program,
                    pose: Pose { alpha, ..pose },
                    colored,
                    offset,
                })
            })
        })
    }

    fn progress(&self, now: Instant, motion: Motion) -> f32 {
        self.started.map_or(1., |at| {
            motion.progress(now.saturating_duration_since(at).as_secs_f32(), false)
        })
    }
    fn advance(
        &mut self,
        slot: BadgeSlot,
        panes: &[Icon],
        motion: Motion,
        now: Instant,
    ) -> (BadgeSlot, f32, bool) {
        let animate =
            motion != Motion::Off && self.slot.is_some_and(|s| s.prominent == slot.prominent);
        if !animate
            || self
                .started
                .is_some_and(|at| now.saturating_duration_since(at) >= Duration::from_millis(600))
        {
            self.started = None;
            self.layers.retain(|l| l.to.alpha > 0.);
        }
        let mut t = self.progress(now, motion);
        let changed = self.slot.is_none_or(|s| s.prominent != slot.prominent)
            || !self
                .layers
                .iter()
                .filter(|l| l.to.alpha > 0.)
                .map(|l| l.id)
                .eq(panes.iter().map(|p| p.id));
        if changed {
            let old = self.slot.unwrap_or(slot);
            self.start_width += (old.width - self.start_width) * t;
            self.start_spacing += (old.spacing - self.start_spacing) * t;
            let mut prev = std::mem::take(&mut self.layers);
            for (index, &Icon { id, program, ref mark }) in panes.iter().enumerate() {
                let (x, scale, tilt) = slot.layer(index);
                let to = Pose {
                    x,
                    scale,
                    tilt: tilt as f32,
                    alpha: 1.,
                };
                let front = index == 0;
                let layer = if let Some(i) = prev.iter().position(|l| l.id == id) {
                    let mut l = prev.remove(i);
                    l.from = l.from.mix(l.to, t);
                    l.front = front;
                    l.to = to;
                    l
                } else {
                    Layer {
                        id,
                        mark: mark.clone(),
                        front,
                        from: to.hidden(),
                        to,
                        program,
                        outgoing: vec![],
                        changed: now,
                    }
                };
                self.layers.push(layer);
            }
            if animate {
                for mut l in prev {
                    l.from = l.from.mix(l.to, t);
                    if l.to.alpha > 0. {
                        l.to = l.to.hidden();
                    }
                    self.layers.push(l);
                }
            }
            self.started = animate.then_some(now);
            t = if animate { 0. } else { 1. };
        }
        self.slot = Some(slot);
        let mut running = self.started.is_some();
        for (l, icon) in self.layers.iter_mut().zip(panes) {
            l.mark = icon.mark.clone();
            l.update_program(icon.program, now, animate);
            running |= !l.outgoing.is_empty();
        }
        let mut size = slot;
        size.width = (self.start_width + (slot.width - self.start_width) * t).max(0.);
        size.spacing = (self.start_spacing + (slot.spacing - self.start_spacing) * t).max(0.);
        (size, t, running)
    }
}

impl FugueWorkspace {
    pub(super) fn tab_badges(
        &self,
        tab: &TabModel,
        sidebar: bool,
        selected: bool,
        session: &SessionModel,
        window: &Window,
        lean: session_header::Tilt,
    ) -> (BadgeSlot, gpui::Div, Vec<Tile>) {
        self.render_badges(tab, sidebar, selected, session, Some(window), None, lean)
    }

    pub(super) fn closing_badges(&self, label: &tab_motion::Label) -> gpui::Div {
        self.paint_badges(label.badge, 1., label.icons.iter().cloned(), Default::default())
    }

    pub(super) fn lift_badges(
        &self,
        tab: &TabModel,
        sidebar: bool,
        session: &SessionModel,
        expansion: f32,
    ) -> (BadgeSlot, gpui::Div) {
        let (slot, badges, _) = self.render_badges(tab, sidebar, true, session, None, Some(expansion), Default::default());
        (slot, badges)
    }

    fn render_badges(
        &self,
        tab: &TabModel,
        sidebar: bool,
        selected: bool,
        session: &SessionModel,
        window: Option<&Window>,
        expansion: Option<f32>,
        lean: session_header::Tilt,
    ) -> (BadgeSlot, gpui::Div, Vec<Tile>) {
        let initial = self.badge_slot(Some(tab), sidebar);
        let panes = tab_icons(tab, session, initial.count);
        self.draw_badges(tab.id, initial, &panes, sidebar, selected, window, expansion, lean)
    }

    pub(super) fn retiring_badges(
        &self,
        tab: Uuid,
        card: &tearoff::Retiring,
        sidebar: bool,
        expansion: f32,
    ) -> (BadgeSlot, gpui::Div) {
        let (slot, badges, _) = self.draw_badges(
            tab, card.slot, &card.icons, sidebar, true, None, Some(expansion), Default::default(),
        );
        (slot, badges)
    }

    fn draw_badges(
        &self,
        tab_id: Uuid,
        initial: BadgeSlot,
        panes: &[Icon],
        sidebar: bool,
        selected: bool,
        window: Option<&Window>,
        expansion: Option<f32>,
        lean: session_header::Tilt,
    ) -> (BadgeSlot, gpui::Div, Vec<Tile>) {
        let slot = if expansion.is_some() && sidebar {
            BadgeSlot::new(
                initial.count,
                self.prefs.pane_style == PaneStyle::Comfortable,
            )
        } else {
            initial
        };
        // The strip and right sidebar have different leading insets. Move
        // only the artwork, keeping the reserved caption and dot positions.
        let offset = if sidebar {
            if self.prefs.tab_style == TabStyle::Right {
                -1.
            } else {
                0.
            }
        } else if slot.prominent {
            -0.5
        } else {
            0.5
        };
        let render = |stack: &mut Stack| {
            let motion = if window.is_some()
                && self.prefs.motion != Motion::Off
                && !crate::config::reduce_motion()
            {
                self.prefs.motion
            } else {
                Motion::Off
            };
            let now = Instant::now();
            #[cfg(feature = "visual-tests")]
            let now = stack.sample_time.unwrap_or(now);
            let (mut slot, t, running) = stack.advance(slot, panes, motion, now);
            let mut scale = 1.;
            if let Some(f) = expansion {
                // TabTearoffCard scales the whole stack around its centre.
                let width = initial.width + (slot.width - initial.width) * f;
                if slot.width > 0. {
                    scale = width / slot.width;
                }
                slot.width = width;
                slot.spacing = initial.spacing;
            }
            if running {
                if let Some(window) = window {
                    window.request_animation_frame();
                }
            }
            let tiles = stack.tiles(now, t, offset, self.prefs.tab_icon_color, selected);
            if motion == Motion::Off {
                return (slot, self.paint_badges(slot, scale, tiles, lean), Vec::new());
            }
            let mut painted = Vec::with_capacity(stack.layers.len());
            let base = self.paint_badges(slot, scale, tiles.inspect(|tile| painted.push(tile.clone())), lean);
            (slot, base, painted)
        };
        // A detached drag preview must not advance the source tab's timeline.
        if window.is_some() {
            self.tab_attention.icons(tab_id, render)
        } else {
            render(&mut Stack::default())
        }
    }

    fn paint_badges(
        &self,
        slot: BadgeSlot,
        scale: f32,
        tiles: impl Iterator<Item = Tile>,
        lean: session_header::Tilt,
    ) -> gpui::Div {
        let height = if slot.prominent { 24. } else { 20. };
        let mut base = div().relative().w(px(slot.width)).h(px(height)).flex_shrink_0();
        for tile in tiles {
            let pose = tile.pose;
            let side = height * pose.scale * scale;
            let left = (height * scale - side) * 0.5 + pose.x * scale;
            // Apply the card transform after the icon stack's own animation.
            // Each layer has its own centre, including the smaller rear tiles.
            let angle = (pose.tilt + lean.degrees()).round() as i32;
            let rise = lean.rise(left - 1. + side * 0.5 - slot.width * 0.5);
            let image = self
                .tab_art(tile.program, angle, tile.colored, tile.offset, side, slot.prominent, tile.mark)
                .left(px(left - 1.))
                .top(px((height - side) * 0.5 + rise))
                .size(px(side))
                .opacity(pose.alpha);
            base = base.child(image);
        }
        base
    }

    // ActivityTabRow and FloatingTaskbar use a single, always-coloured
    // ProgramIconStack, independent of the strip's icon-count preference.
    pub(super) fn single_program_tile(
        &self, program: usize, mark: Option<SharedString>, scale: f32,
    ) -> gpui::Div {
        let side = 20. * scale;
        div().relative().size(px(side)).flex_shrink_0().child(
            self.tab_art(program, 0, true, 0., side, false, mark)
                .left(px(-scale)).top_0().size_full(),
        )
    }

    fn tab_art(
        &self,
        program: usize,
        angle: i32,
        colored: bool,
        offset: f32,
        side: f32,
        prominent: bool,
        letter: Option<SharedString>,
    ) -> gpui::Div {
        let t = self.selected_theme().colors;
        let cut = letter.as_ref().map(|_| crate::program::Mark::tab(prominent));
        let mut layer = div().absolute();
        if crate::program::shell(program) && self.prefs.shell_icon != ShellIcon::Standard && colored
        {
            let (bg, fg) = match self.prefs.shell_icon {
                ShellIcon::Theme => (hex(t.background), hex(t.foreground)),
                _ => (hex(t.accent_solid), hex(t.accent_on_solid)),
            };
            let center = 12. + 24. * offset / side.max(1.);
            let (defs, mask) = cut.map(|m| (m.svg_mask(), r##"mask="url(#command)""##)).unwrap_or_default();
            let svg = format!(
                r##"<svg xmlns="http://www.w3.org/2000/svg" width="72" height="72" viewBox="0 0 24 24">
                  {defs}<g {mask}><g transform="translate({center} 12) rotate({angle})">
                    <rect x="-10.5" y="-8.5" width="21" height="17" rx="4" fill="#{bg:06x}" stroke="#98999e"/>
                    <path d="M-5 -3 L-2 0 L-5 3 M0 3 H5" fill="none" stroke="#{fg:06x}" stroke-width="1.3" stroke-linecap="round"/>
                  </g></g></svg>"##
            );
            layer = layer.child(server_ui::svg_image(svg.into_bytes()).size_full());
        } else {
            layer = layer.child(crate::program::masked_tile(
                program, t.dark, angle, colored, offset, cut,
            ));
        }
        layer.when_some(cut.zip(letter), |layer, (mark, letter)| {
            layer.child(mark.draw(letter, side, t.foreground, t.background))
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn sample(
        stack: &mut Stack,
        ids: &[(u128, usize)],
        now: Instant,
        motion: Motion,
    ) -> (BadgeSlot, f32, bool) {
        let panes = ids
            .iter()
            .map(|&(id, program)| Icon { id: Uuid::from_u128(id), program, mark: None })
            .collect::<Vec<_>>();
        stack.advance(BadgeSlot::new(ids.len(), true), &panes, motion, now)
    }
    #[test]
    fn context_click_follows_exposed_icon_layers_front_to_back() {
        for (prominent, inset, edge, second, third) in [
            (true, 12., 34., 36., 40.),
            (false, 10., 28., 30., 34.),
        ] {
            for count in 0..=1 {
                assert_eq!(BadgeSlot::new(count, prominent).icon_index(inset), None);
            }
            let slot = BadgeSlot::new(3, prominent);
            assert_eq!(slot.icon_index(inset - 0.01), None);
            assert_eq!(slot.icon_index(inset), Some(0));
            assert_eq!(slot.icon_index(edge), Some(0));
            assert_eq!(slot.icon_index(second), Some(1));
            assert_eq!(slot.icon_index(third), Some(2));
            assert_eq!(slot.icon_index(inset + slot.width), None);
            assert_eq!(slot.icon_index(80.), None);
        }
        let five = BadgeSlot::new(5, true);
        assert_eq!(five.icon_index(46.), Some(3));
        assert_eq!(five.icon_index(52.), Some(4));
        let sidebar = BadgeSlot::new(5, false);
        assert_eq!(sidebar.icon_index(39.5), Some(3));
        assert_eq!(sidebar.icon_index(45.5), Some(4));
        assert_eq!(sidebar.icon_index(49.), None);
    }

    #[test]
    fn command_mark_follows_the_pane_through_removal_and_release() {
        use crate::config::TabIconColor;
        let mut stack = Stack::default();
        let now = Instant::now();
        let mid = now + Duration::from_millis(45);
        let (pane, _wire) = TerminalPane::fixture_focus();
        let session = SessionModel::local_with_pane("Desktop".into(), pane.clone()).unwrap();
        let tab = &session.tabs[0];
        let slot = BadgeSlot::new(1, true);
        let motion = Motion::Snappy;
        stack.advance(slot, &tab_icons(tab, &session, 1), motion, now);
        pane.sample_run(Some(&fugue_protocol::AgentCommandRun {
            id: "cmd_studio".into(), name: "Studio".into(), state: "running".into(),
            ..Default::default()
        }));
        let released = tab_icons(tab, &session, 1);
        stack.advance(slot, &released, motion, now);
        pane.sample_run(None);
        stack.advance(BadgeSlot::new(0, true), &[], motion, now);
        let fading = stack.tiles(mid, stack.progress(mid, motion), 0., TabIconColor::Always, true)
            .next().unwrap();
        assert_eq!(fading.mark, Some("S".into()));
        assert!(fading.pose.alpha > 0. && fading.pose.alpha < 1.);
        let mut card = Stack::default();
        card.advance(slot, &released, Motion::Off, mid);
        let mark = |s: &Stack| s.tiles(mid, 1., 0., TabIconColor::Always, true).next().unwrap().mark;
        assert_eq!(mark(&card), Some("S".into()));
        card.advance(slot, &tab_icons(tab, &session, 1), Motion::Off, mid);
        assert_eq!(mark(&card), None);
    }

    #[test]
    fn replacement_fades_for_ninety_ms_without_restarting_on_redraw() {
        let mut stack = Stack::default();
        let now = Instant::now();
        let at = |ms| now + Duration::from_millis(ms);
        assert!(!sample(&mut stack, &[(1, 1)], now, Motion::Natural).2);
        assert!(sample(&mut stack, &[(1, 2)], now, Motion::Natural).2);
        assert!(sample(&mut stack, &[(1, 2)], at(45), Motion::Natural).2);
        assert_eq!(
            stack.layers[0].artwork(at(45)).collect::<Vec<_>>(),
            vec![(1, 0.5), (2, 0.5)]
        );
        assert!(!sample(&mut stack, &[(1, 2)], at(90), Motion::Natural).2);
        assert_eq!(
            stack.layers[0].artwork(at(90)).collect::<Vec<_>>(),
            vec![(2, 1.)]
        );
        assert!(!sample(&mut stack, &[(1, 3)], at(91), Motion::Off).2);
        assert_eq!(
            stack.layers[0].artwork(at(91)).collect::<Vec<_>>(),
            vec![(3, 1.)]
        );
    }
    #[test]
    fn closing_snapshot_keeps_outgoing_panes_and_both_programs_mid_fade() {
        use crate::config::TabIconColor;
        let mut stack = Stack::default();
        let now = Instant::now();
        let mid = now + Duration::from_millis(45);
        let m = Motion::Snappy;
        sample(&mut stack, &[(1, 1), (2, 2)], now, m);
        sample(&mut stack, &[(1, 3)], now, m);
        let (slot, t, _) = sample(&mut stack, &[(1, 3)], mid, m);
        let snapshot: Vec<_> = stack.tiles(mid, t, -0.5, TabIconColor::ActivePanes, true).collect();
        assert!((24.1..27.9).contains(&slot.width));
        assert_eq!(snapshot.iter().map(|tile| tile.program).collect::<Vec<_>>(), [2, 1, 3]);
        assert!(!snapshot[0].colored);
        assert!((0.01..0.99).contains(&snapshot[0].pose.alpha));
        assert_eq!(snapshot[1].pose, snapshot[2].pose);
        assert_eq!(snapshot[1].pose.alpha, 0.5);
        assert!(snapshot[1].colored && snapshot[2].colored);
        assert!((-5.0..0.).contains(&snapshot[2].pose.tilt));

        // The closing label is independent of the next live stack.
        sample(&mut stack, &[(1, 4)], mid, Motion::Off);
        assert_eq!(stack.tiles(mid, 1., -0.5, TabIconColor::Always, true).count(), 1);
        assert_eq!(snapshot[2].program, 3);
    }

    #[test]
    fn interrupted_fade_preserves_current_mix() {
        let mut stack = Stack::default();
        let now = Instant::now();
        let mid = now + Duration::from_millis(36);
        for p in [1, 2] {
            sample(&mut stack, &[(1, p)], now, Motion::Snappy);
        }
        let before = stack.layers[0].artwork(mid).collect::<Vec<_>>();
        sample(&mut stack, &[(1, 3)], mid, Motion::Snappy);
        assert_eq!(before, stack.layers[0].artwork(mid).collect::<Vec<_>>());
        assert!(fade(0.02) < 0.2 && fade(0.07) > 0.8);
    }
    #[test]
    fn split_focus_and_removal_retarget_from_visible_geometry() {
        let mut stack = Stack::default();
        let now = Instant::now();
        let at = |ms| now + Duration::from_millis(ms);
        let render = |s: &mut Stack, p: &[(u128, usize)], ms| sample(s, p, at(ms), Motion::Snappy);
        render(&mut stack, &[(1, 1)], 0);
        assert_eq!(render(&mut stack, &[(2, 2), (1, 1)], 0).0.width, 24.);
        let (slot, t, _) = render(&mut stack, &[(2, 2), (1, 1)], 55);
        assert!((24.1..27.9).contains(&slot.width));
        let pose = stack.layers[1].from.mix(stack.layers[1].to, t);
        assert_eq!(
            render(&mut stack, &[(1, 1), (2, 2)], 55).0.width,
            slot.width
        );
        assert_eq!(stack.layers[0].from, pose);
        assert_eq!(stack.layers[0].to.tilt, -5.);
        assert!(stack.layers.iter().all(|l| l.outgoing.is_empty()));
        render(&mut stack, &[(1, 1)], 120);
        assert_eq!(stack.layers.len(), 2);
        assert_eq!(stack.layers[1].to.alpha, 0.);
        assert!(!render(&mut stack, &[(1, 1)], 730).2);
        assert_eq!(stack.layers.len(), 1);
    }
}
