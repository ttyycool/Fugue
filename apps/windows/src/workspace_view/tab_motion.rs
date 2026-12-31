//! Animate tab membership along either axis, independently of drag reordering.
//! Slots remain in the scroll document at their destination while the labels
//! and hitboxes follow the presentation geometry.
use crate::config::Motion;
use std::{collections::HashMap, time::Instant};
use uuid::Uuid;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Slot {
    pub x: f32,
    pub width: f32,
    pub opacity: f32,
}

impl Slot {
    fn at(index: usize, width: f32) -> Self {
        Self {
            x: index as f32 * (width - 1.),
            width,
            opacity: 1.,
        }
    }
    fn towards(self, end: Self, t: f32) -> Self {
        let lerp = |a, b| a + (b - a) * t;
        Self {
            x: lerp(self.x, end.x),
            width: lerp(self.width, end.width),
            opacity: lerp(self.opacity, 1.).clamp(0., 1.),
        }
    }
}

/// HorizontalTabGeometry has a three-point inset on each side. As in
/// NativeTabStrip.startsWindowDrag, empty space between moving labels is
/// caption, but the label itself (including its close button) never is.
pub(super) fn gaps(slots: Option<&[Slot]>, extent: f32) -> Vec<(f32, f32)> {
    let Some(slots) = slots else {
        return vec![(0., 3.), (extent + 4., 3.)];
    };
    let mut gaps = Vec::new();
    let mut edge = 0.;
    for slot in slots.iter().filter(|slot| slot.width > 1.) {
        let left = 3. + slot.x;
        if left > edge {
            gaps.push((edge, left - edge));
        }
        edge = left + slot.width;
    }
    if edge < extent + 7. {
        gaps.push((edge, extent + 7. - edge));
    }
    gaps
}

// A closing label keeps only what was painted. In particular it cannot
// retain a terminal, send a command or participate in the drag hit map.
pub(super) struct Label {
    pub title: String,
    pub path: String,
    pub selected: bool,
    pub attention: super::tab_attention::Frame,
    pub icons: Vec<super::tab_icons::Tile>,
    pub badge: super::interface_ui::BadgeSlot,
    // None means hidden, Some records whether the pointer was on the glyph.
    pub close: Option<bool>,
    pub hint: Option<usize>,
    pub divider: bool,
}

struct Exit {
    id: Uuid,
    from: Slot,
    end: f32,
    label: Option<Label>,
}

impl Exit {
    fn sample(&self, t: f32) -> Slot {
        // The shared pixel stays in the geometry but is never a visible tab.
        let left = 1. - t;
        Slot {
            x: self.end + (self.from.x - self.end) * left,
            width: 1. + (self.from.width - 1.) * left,
            opacity: self.from.opacity * left,
        }
    }
}

#[derive(Default)]
pub(super) struct Strip {
    session: Option<Uuid>,
    ids: Vec<Uuid>,
    width: f32,
    start: Option<Instant>,
    from_extent: f32,
    from_track: f32,
    pub(super) track: f32,
    pub(super) extent: f32,
    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fixture_elapsed: Option<std::time::Duration>,
    from: Vec<Slot>,
    pub(super) labels: HashMap<Uuid, Label>,
    exits: Vec<Exit>,
    phase: f32,
}

impl Strip {
    pub fn frame(
        &mut self,
        session: Uuid,
        ids: Vec<Uuid>,
        width: f32,
        motion: Motion,
        now: Instant,
    ) -> Option<Vec<Slot>> {
        if motion == Motion::Off
            || self.session != Some(session)
            || ids.is_empty()
            || self.ids.is_empty()
        {
            self.start = None;
        } else if self.ids != ids {
            // A reorder is already animated by tab_drag. Never double its offset.
            let old: HashMap<_, _> = self
                .ids
                .iter()
                .enumerate()
                .map(|(i, id)| (*id, i))
                .collect();
            let survivors = ids.iter().filter_map(|id| old.get(id));
            let reordered = !survivors.clone().is_sorted();
            if reordered || (ids.len() == old.len() && survivors.count() == old.len()) {
                self.start = None;
            } else {
                // A model update can arrive after a stalled frame. Retarget
                // every live and retiring label from the last displayed pose,
                // including the track and the offset of the next session.
                let progress = self.start.map(|_| self.phase);
                self.from_extent = self.extent;
                self.from_track = self.track;
                let revived = self.rebase_exits(&ids, width, progress);
                // A new label fades into the space opened by its neighbours.
                // Starting it at full size covers the next row and lets an
                // invisible close button intercept clicks. Each slot includes
                // one shared point in addition to its layout advance.
                let mut edge = 0.;
                self.from = ids
                    .iter()
                    .map(|id| {
                        let slot = match old.get(id) {
                            Some(&i) => self.slot(i, progress),
                            None => revived.get(id).copied().unwrap_or(Slot {
                                x: edge,
                                width: 1.,
                                opacity: 0.,
                            }),
                        };
                        edge = slot.x + slot.width - 1.;
                        slot
                    })
                    .collect();
                self.start = Some(now);
            }
        } else if (self.width - width).abs() > 0.5 {
            // A live window resize tracks the pointer without spring lag.
            self.start = None;
        }
        self.session = Some(session);
        self.width = width;
        self.ids = ids;
        let progress = self.progress(now, motion);
        self.extent = self.measure(progress);
        self.track = self.track_alpha(progress);
        self.phase = progress.unwrap_or(1.);
        if self.phase >= 1. {
            self.exits.clear();
        }
        // Labels are recorded again from this frame, including changed
        // titles, selection and program artwork, without keeping old rows.
        self.labels.clear();
        let t = progress?;
        Some((0..self.ids.len()).map(|i| self.slot(i, Some(t))).collect())
    }

    fn rebase_exits(
        &mut self,
        ids: &[Uuid],
        width: f32,
        progress: Option<f32>,
    ) -> HashMap<Uuid, Slot> {
        let next: HashMap<_, _> = ids.iter().enumerate().map(|(i, id)| (*id, i)).collect();
        let mut exits = std::mem::take(&mut self.exits);
        let mut revived = HashMap::new();
        // If another close interrupts this one, resume from the visible
        // width and opacity. Reappearing IDs must have only one label.
        exits.retain_mut(|exit| {
            exit.from = exit.sample(progress.unwrap_or(1.));
            if exit.from.width <= 1. || exit.from.opacity <= 0. {
                return false;
            }
            if next.contains_key(&exit.id) {
                revived.insert(exit.id, exit.from);
                return false;
            }
            true
        });
        let mut survivors = Vec::with_capacity(ids.len());
        for (i, &id) in self.ids.iter().enumerate() {
            let from = self.slot(i, progress);
            if let Some(&index) = next.get(&id) {
                survivors.push((from, index));
            } else if from.width > 1. && from.opacity > 0. {
                exits.push(Exit { id, from, end: 0., label: self.labels.remove(&id) });
            }
        }
        // A server update can bring a tab back mid-close. Reverse in
        // place only if that slot still fits between its new neighbours.
        // Otherwise enter at the new position without crossing a live hitbox.
        if !revived.is_empty() {
            for (i, id) in ids.iter().enumerate() {
                let Some(&slot) = revived.get(id) else { continue };
                let right = survivors.partition_point(|&(_, index)| index < i);
                let left_edge = if right == 0 { 0. } else {
                    let prev = survivors[right - 1].0;
                    prev.x + prev.width - 1.
                };
                let right_edge = survivors.get(right).map_or(self.from_extent, |&(next, _)| next.x);
                if slot.x + 0.001 >= left_edge && slot.x + slot.width - 1. <= right_edge + 0.001 {
                    survivors.insert(right, (slot, i));
                } else {
                    revived.remove(id);
                }
            }
        }
        // Collapse into the next surviving leading edge. A run of adjacent
        // closes shares that destination, including a trailing run at the end.
        for exit in &mut exits {
            // A just-inserted zero-width tab can start at exactly the
            // same coordinate. It is on the leading side of the gap.
            let right = survivors.partition_point(|&(slot, _)| slot.x <= exit.from.x);
            let index = survivors.get(right).map_or(ids.len(), |&(_, i)| i);
            exit.end = index as f32 * (width - 1.);
        }
        self.exits = exits;
        revived
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn running(&self) -> bool {
        self.start.is_some()
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn closing_label(&self) -> Option<(Uuid, Slot, &Label)> {
        let exit = self.exits.first()?;
        Some((exit.id, exit.sample(self.phase), exit.label.as_ref()?))
    }

    fn track_alpha(&self, progress: Option<f32>) -> f32 {
        let end = if self.ids.len() > 1 { 1. } else { 0. };
        progress.map_or(end, |t| self.from_track + (end - self.from_track) * t)
    }

    fn measure(&self, progress: Option<f32>) -> f32 {
        let end = self.ids.len() as f32 * (self.width - 1.);
        progress.map_or(end, |t| self.from_extent + (end - self.from_extent) * t)
    }

    fn slot(&self, index: usize, progress: Option<f32>) -> Slot {
        let dest = Slot::at(index, self.width);
        progress.map_or(dest, |t| self.from[index].towards(dest, t))
    }

    fn progress(&mut self, now: Instant, motion: Motion) -> Option<f32> {
        let elapsed = now.saturating_duration_since(self.start?).as_secs_f32();
        #[cfg(all(windows, feature = "visual-tests"))]
        let elapsed = self.fixture_elapsed.map_or(elapsed, |d| d.as_secs_f32());
        // Layout cannot overshoot without overlapping adjacent hit areas.
        // Settle at the first crossing and stay there even if a slow frame
        // skips the entire positive lobe of the natural spring.
        let t = motion.progress(elapsed, false);
        if t >= 1. || elapsed >= 0.55 || (motion == Motion::Natural && elapsed >= 0.29) {
            self.start = None;
            return None;
        }
        Some(t)
    }
}

impl super::FugueWorkspace {
    // Draw in the strip's document coordinates so scrolling and the native
    // edge mask also apply to the retiring labels. No hover, close, drag,
    // titlebar or preview handlers are installed on these elements.
    pub(super) fn closing_tabs(
        &self,
        strip: &Strip,
        sidebar: bool,
        row_height: f32,
        outset: f32,
    ) -> Vec<gpui::Div> {
        use gpui::{div, prelude::*, px};
        if strip.exits.is_empty() {
            return Vec::new();
        }
        let theme = self.theme();
        let compact = self.prefs.pane_style == crate::config::PaneStyle::Compact;
        let tinted = !self.prefs.glass && self.prefs.tint_with_theme && self.window_active;
        let mut elements = Vec::new();
        for exit in &strip.exits {
            let Some(label) = &exit.label else { continue };
            let pose = exit.sample(strip.phase);
            let visible = if sidebar { pose.width - 3. } else { pose.width };
            if visible <= 0. || pose.opacity <= 0.001 {
                continue;
            }
            let badges = self.closing_badges(label);
            let frame = &label.attention;
            let slot = label.badge;
            let color = if label.selected { theme.foreground } else { theme.fg_alpha(0.7) };
            let inset = if sidebar || compact { 10. } else { 12. };
            let limit = super::tab_attention::foreground_limit(
                visible.max(66.), inset, !sidebar && label.close.is_some(),
            );
            let icon = frame.icon(badges, !sidebar && !compact, slot.width > 0., theme.dark, 0.);
            let caption = frame.label(
                label.title.clone(), label.path.clone(),
                if sidebar { self.sidebar_size() } else { 12. },
                Default::default(), if sidebar { 21. + slot.width + slot.spacing } else { 0. },
                color, (limit - slot.width - slot.spacing).max(0.),
            );
            let caption = if sidebar {
                caption.ml(px(1.))
            } else {
                div().ml(px(slot.spacing)).flex().flex_1().min_w_0()
                    .when(label.hint.is_some(), |d| d.mr(px(34.)).overflow_hidden())
                    .child(caption)
            };
            let row = div()
                .relative().flex().items_center().h(px(row_height))
                .px(px(inset))
                .when(sidebar, |d| d.w_full().gap(px(slot.spacing))
                    .when(!label.selected && label.close.is_some(), |d| {
                        d.rounded(px(row_height / 2.)).bg(theme.fg_alpha(0.04))
                    }))
                .when(!sidebar, |d| d.w(px(visible.max(66.))))
                .when(label.selected, |d| d.child(
                    crate::chrome::tab_selection::selected(theme, sidebar, tinted)))
                .when(label.divider, |d| d.child(div().absolute().right_0()
                    .top(px(if compact { 6. } else { 7. })).w(px(1.)).h(px(18.))
                    .bg(theme.horizontal_tab_divider)))
                .child(super::tab_attention::clipped_icon(icon, slot.width, limit, inset))
                .child(caption)
                .when(frame.muted, |d| d.child(
                    div().flex().flex_shrink_0().when(!sidebar, |d| d.ml(px(slot.spacing)))
                        .when(!sidebar && label.close.is_some(), |d| d.opacity(0.))
                        .child(super::tab_attention::mute_icon(theme.tertiary, 0))))
                .when(frame.working, |d| d.child(
                    div().w(px(14.)).flex_shrink_0().when(!sidebar, |d| d.ml(px(slot.spacing)))))
                .when(sidebar, |d| d.child(div().w(px(9.5)).flex_shrink_0()))
                .when(frame.working || label.close.is_some(), |d| {
                    let end = div().absolute().right(px(5.75)).top(px(row_height / 2. - 11.))
                        .size(px(22.)).flex().items_center().justify_center();
                    d.child(match label.close {
                        Some(hovered) => end.child(super::tab_attention::close_mark(
                            crate::chrome::toolbar::ink(theme.foreground), Some(hovered),
                        )),
                        None => end.child(crate::chrome::working_dots(theme.foreground, false)),
                    })
                })
                .when_some(label.hint, |d, n| d.child(self.tab_badge(
                    n, if sidebar { row_height + 2. } else { row_height },
                )));
            elements.push(
                div().absolute().overflow_hidden().opacity(pose.opacity)
                    .when(sidebar, |d| d.left(px(10.)).right(px(10.))
                        .top(px(pose.x)).h(px(visible)))
                    .when(!sidebar, |d| d.left(px(3. + pose.x)).top(px(outset))
                        .w(px(visible)).h(px(row_height)))
                    .child(row),
            );
        }
        elements
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    #[test]
    fn insertion_and_removal_reverse_from_the_current_geometry() {
        for motion in [Motion::Natural, Motion::Snappy] {
            let mut strip = Strip::default();
            let session = Uuid::new_v4();
            let [a, b, c] = [1, 2, 3].map(Uuid::from_u128);
            let start = Instant::now();
            let mid = start + Duration::from_millis(55);
            assert!(strip
                .frame(session, vec![a, c], 231., motion, start)
                .is_none());
            let enter = strip
                .frame(session, vec![a, b, c], 155., motion, start)
                .unwrap();
            assert_eq!(enter[2], Slot::at(1, 231.));
            assert_eq!(enter[1].opacity, 0.);
            let middle = strip
                .frame(session, vec![a, b, c], 155., motion, mid)
                .unwrap();
            assert!((0.01..0.99).contains(&middle[1].opacity));
            assert!((230.1..307.9).contains(&middle[2].x));
            let reverse = strip.frame(session, vec![a, c], 231., motion, mid).unwrap();
            assert_eq!(reverse[1], middle[2]);
            assert!(strip
                .frame(
                    session,
                    vec![a, c],
                    231.,
                    motion,
                    mid + Duration::from_secs(1)
                )
                .is_none());
        }
    }

    #[test]
    fn delayed_interrupt_keeps_the_painted_label_track_and_session_positions() {
        let [s, a, b] = [1, 2, 3].map(Uuid::from_u128);
        let start = Instant::now();
        let paint = start + Duration::from_millis(55);
        let next = paint + Duration::from_millis(600);
        for motion in [Motion::Natural, Motion::Snappy] {
            for (one, two) in [(33., 33.), (242., 166.)] {
                let mut strip = Strip::default();
                strip.frame(s, vec![a], one, motion, start);
                strip.frame(s, vec![b, a], two, motion, start);
                let live = strip.frame(s, vec![b, a], two, motion, paint).unwrap();
                let track = (strip.extent, strip.track);
                assert!((0.01..0.99).contains(&strip.track));
                let closing = strip.frame(s, vec![a], one, motion, next).unwrap();
                assert_eq!(closing[0], live[1]);
                assert_eq!(strip.exits[0].from, live[0]);
                assert_eq!((strip.extent, strip.track), track);

                strip.frame(s, vec![a], one, motion, next + Duration::from_millis(40));
                let fading = strip.exits[0].sample(strip.phase);
                let track = (strip.extent, strip.track);
                let revived = strip.frame(s, vec![b, a], two, motion,
                    next + Duration::from_secs(1)).unwrap();
                assert_eq!(revived[0], fading);
                assert_eq!((strip.extent, strip.track), track);
                assert!(strip.exits.is_empty());
            }
        }
    }

    #[test]
    fn insertion_cancelled_before_its_first_paint_leaves_no_ghost() {
        let [s, a, b] = [1, 2, 3].map(Uuid::from_u128);
        let mut strip = Strip::default();
        let start = Instant::now();
        strip.frame(s, vec![a], 242., Motion::Natural, start);
        strip.frame(s, vec![b, a], 161., Motion::Natural, start);
        let live = strip.frame(s, vec![a], 242., Motion::Natural,
            start + Duration::from_millis(100)).unwrap();
        assert_eq!(live, [Slot::at(0, 242.)]);
        assert_eq!((strip.extent, strip.track), (241., 0.));
        assert!(strip.exits.is_empty());
    }

    #[test]
    fn sidebar_rows_and_following_sessions_move_together() {
        let [s, a, b, c] = [1, 2, 3, 4].map(Uuid::from_u128);
        let mut strip = Strip::default();
        let now = Instant::now();
        let m = Motion::Snappy;
        strip.frame(s, vec![a, b, c], 33., m, now);
        assert_eq!(strip.extent, 96.);
        strip.frame(s, vec![b, c], 33., m, now);
        let rows = strip
            .frame(s, vec![b, c], 33., m, now + Duration::from_millis(55))
            .unwrap();
        assert!((0.1..31.9).contains(&rows[0].x));
        assert!((strip.extent - rows[1].x - 32.).abs() < 0.01);
        strip.frame(s, vec![b, c], 33., m, now + Duration::from_secs(1));
        assert_eq!(strip.extent, 64.);
    }

    #[test]
    fn interrupted_insertions_never_cover_a_neighbour_or_outgrow_the_track() {
        let [s, a, b, c, d] = [1, 2, 3, 4, 5].map(Uuid::from_u128);
        for motion in [Motion::Natural, Motion::Snappy] {
            for step in [32., 241.] {
                let mut strip = Strip::default();
                let now = Instant::now();
                let at = |ms| now + Duration::from_millis(ms);
                strip.frame(s, vec![a, d], step + 1., motion, now);
                let w = if step == 32. { 33. } else { 151. };
                for ms in [0, 1, 15, 50, 75, 94, 155, 250, 350, 490] {
                    let ids = if ms < 75 {
                        vec![a, b, d]
                    } else {
                        vec![c, a, b, d]
                    };
                    let slots = strip.frame(s, ids, w, motion, at(ms));
                    if motion == Motion::Natural && ms >= 350 {
                        assert!(slots.is_none());
                        assert_eq!(strip.extent, 4. * (w - 1.));
                        continue;
                    }
                    let mut edge = 0.;
                    let slots = slots.unwrap();
                    for slot in slots {
                        assert!(slot.width >= 1.);
                        assert!((slot.x - edge).abs() < 0.001, "overlap at {ms} ms");
                        edge = slot.x + slot.width - 1.;
                    }
                    assert!((strip.extent - edge).abs() < 0.001);
                }
            }
        }
    }

    #[test]
    fn natural_layout_stays_settled_after_the_first_spring_crossing() {
        let [s, a, b, c, d] = [1, 2, 3, 4, 5].map(Uuid::from_u128);
        for first_frame in [260, 520] {
            let mut strip = Strip::default();
            let now = Instant::now();
            let m = Motion::Natural;
            strip.frame(s, vec![a, b, c, d], 242., m, now);
            strip.frame(s, vec![d], 242., m, now);
            assert_eq!(strip.exits.len(), 3);
            for ms in [first_frame, 540] {
                let t = now + Duration::from_millis(ms);
                assert!(strip.frame(s, vec![d], 242., m, t).is_none());
                assert!(strip.exits.is_empty());
                assert_eq!(strip.extent, 241.);
                assert_eq!(strip.track, 0.);
            }
        }
    }

    #[test]
    fn interrupted_close_keeps_the_last_hover_and_shortcut_until_revival() {
        use super::super::{interface_ui::BadgeSlot, tab_attention::Timeline};
        let [session, a, b, c] = [1, 2, 3, 4].map(Uuid::from_u128);
        let now = Instant::now();
        let mut strip = Strip::default();
        let motion = Motion::Natural;
        strip.frame(session, vec![a, b, c], 200., motion, now);
        let clock = Timeline::default();
        for (id, close, hint) in [(a, Some(true), None), (b, None, Some(2))] {
            let mut attention = clock.activity_frame(id, None, false, false, false);
            attention.working = true;
            strip.labels.insert(id, Label {
                title: "Running".into(), path: String::new(), selected: false,
                attention, badge: BadgeSlot::new(1, true), icons: Vec::new(),
                close, hint, divider: false,
            });
        }
        strip.frame(session, vec![c], 200., motion, now);
        let mid = now + Duration::from_millis(55);
        strip.frame(session, vec![c], 200., motion, mid);
        assert_eq!(strip.exits.len(), 2);
        let first = strip.exits[0].label.as_ref().unwrap();
        assert!(first.attention.working);
        assert_eq!(first.close, Some(true));
        assert_eq!(strip.exits[1].label.as_ref().unwrap().hint, Some(2));
        strip.frame(session, vec![a, c], 200., motion, mid);
        assert_eq!(strip.exits.len(), 1);
        assert_eq!(strip.exits[0].id, b);
        assert_eq!(strip.exits[0].label.as_ref().unwrap().hint, Some(2));
        assert!(!strip.labels.contains_key(&a));
    }

    #[test]
    fn closing_first_tab_keeps_the_moving_label_and_exposes_draggable_space() {
        let [s, a, b] = [1, 2, 3].map(Uuid::from_u128);
        let mut strip = Strip::default();
        let now = Instant::now();
        let m = Motion::Snappy;
        strip.frame(s, vec![a, b], 242., m, now);
        let start = strip.frame(s, vec![b], 242., m, now).unwrap();
        assert_eq!(
            gaps(Some(&start), strip.extent),
            vec![(0., 244.), (486., 3.)]
        );
        assert_eq!(strip.track, 1.);
        let mid = strip
            .frame(s, vec![b], 242., m, now + Duration::from_millis(60))
            .unwrap();
        assert!((0.01..0.99).contains(&strip.track));
        assert!((strip.extent - mid[0].x - 241.).abs() < 0.001);
        assert_eq!(gaps(Some(&mid), strip.extent)[0], (0., 3. + mid[0].x));
        strip.frame(s, vec![b], 242., m, now + Duration::from_secs(1));
        assert_eq!(strip.track, 0.);
        assert_eq!(gaps(None, strip.extent), vec![(0., 3.), (245., 3.)]);
    }

    #[test]
    fn retiring_labels_fill_only_the_gap_and_retarget_from_the_visible_pose() {
        let [s, a, b, c, d] = [1, 2, 3, 4, 5].map(Uuid::from_u128);
        let start = Instant::now();
        for motion in [Motion::Natural, Motion::Snappy] {
            for (wide, narrow) in [(33., 33.), (180., 112.)] {
                let mut strip = Strip::default();
                strip.frame(s, vec![a, b, c, d], narrow, motion, start);
                strip.frame(s, vec![a, d], wide, motion, start);
                let mid = start + Duration::from_millis(53);
                let live = strip.frame(s, vec![a, d], wide, motion, mid).unwrap();
                let closing: Vec<_> = strip.exits.iter().map(|e| e.sample(strip.phase)).collect();
                assert_eq!(closing.len(), 2);
                let mut edge = live[0].x + live[0].width - 1.;
                for slot in &closing {
                    assert!((slot.x - edge).abs() < 0.001);
                    assert!((0.01..0.99).contains(&slot.opacity));
                    edge = slot.x + slot.width - 1.;
                }
                assert!((edge - live[1].x).abs() < 0.001);
                let live = strip.frame(s, vec![d], wide, motion, mid).unwrap();
                assert_eq!(strip.exits.len(), 3);
                assert_eq!(strip.exits[0].from, closing[0]);
                assert_eq!(strip.exits[1].from, closing[1]);
                assert!((live[0].x - edge).abs() < 0.001);
                assert!(strip.exits.iter().all(|exit| exit.end == 0.));
                strip.frame(s, vec![d], wide, motion, mid + Duration::from_secs(1));
                assert!(strip.exits.is_empty());
            }
        }
    }

    #[test]
    fn closing_during_insertion_and_disabling_motion_never_resurrect_a_label() {
        let [s, a, b] = [1, 2, 3].map(Uuid::from_u128);
        let start = Instant::now();
        let mid = start + Duration::from_millis(41);
        let mut strip = Strip::default();
        strip.frame(s, vec![a], 33., Motion::Natural, start);
        strip.frame(s, vec![a, b], 33., Motion::Natural, start);
        let before = strip.frame(s, vec![a, b], 33., Motion::Natural, mid).unwrap();
        strip.frame(s, vec![a], 33., Motion::Natural, mid);
        assert_eq!(strip.exits[0].from, before[1]);
        assert_eq!(strip.exits[0].end, 32.);
        let later = mid + Duration::from_millis(33);
        strip.frame(s, vec![a], 33., Motion::Natural, later);
        let partial = strip.exits[0].sample(strip.phase);
        let restored = strip.frame(s, vec![a, b], 33., Motion::Natural, later).unwrap();
        assert!((restored[1].x - partial.x).abs() < 0.001);
        assert!((restored[1].width - partial.width).abs() < 0.001);
        assert_eq!(restored[1].opacity, partial.opacity);
        assert!(strip.exits.is_empty());
        strip.frame(s, vec![b], 33., Motion::Natural, later);
        assert_eq!(strip.exits.len(), 1);
        strip.frame(s, vec![b], 33., Motion::Off, later);
        assert!(strip.exits.is_empty());
    }

    #[test]
    fn drag_resize_session_changes_and_motion_off_skip_layout_tweening() {
        let mut strip = Strip::default();
        let [s, a, b] = [1, 2, 3].map(Uuid::from_u128);
        let now = Instant::now();
        let m = Motion::Natural;
        assert!(strip.frame(s, vec![a], 200., m, now).is_none());
        assert!(strip.frame(s, vec![a, b], 200., Motion::Off, now).is_none());
        assert!(strip.frame(s, vec![b, a], 200., m, now).is_none());
        assert!(strip.frame(s, vec![b], 200., m, now).is_some());
        assert!(strip.frame(s, vec![b], 180., m, now).is_none());
        assert!(strip.frame(a, vec![a, b], 180., m, now).is_none());
    }
}
