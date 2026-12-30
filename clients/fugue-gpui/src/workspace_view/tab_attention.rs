//! Match TabAttentionRule, TabAttentionCaption and ServerActivityRollup in the Mac client.
use super::*;
use crate::{model::TabModel, notifications::Notifications};
use std::{
    cell::{Cell, RefCell},
    cmp::Reverse,
    rc::Rc,
    time::{Instant, SystemTime, UNIX_EPOCH},
};

#[derive(Default, Debug)]
pub(super) struct Status {
    phase: Option<Phase>,
    message: Option<String>,
    unread: Option<Phase>,
    muted: bool,
    local_working: bool,
}
impl Status {
    fn resolve(
        tab: &TabModel,
        panes: &HashMap<Uuid, Arc<TerminalPane>>,
        prefs: &Notifications,
    ) -> Self {
        let mut result = Self {
            muted: tab.muted,
            ..Self::default()
        };
        let mut focused = Self { muted: tab.muted, ..Self::default() };
        let mut server = false;
        let mut idle = false;
        let mut legacy_unread = None;
        let mut best = None;
        for id in tab.pane_ids() {
            let Some(pane) = panes.get(&id) else { continue };
            if pane.exit.finished() { continue; }
            let raw = pane.reports.lock().unwrap();
            let activity = pane.activity.lock().unwrap();
            if let Some(a) = activity.as_ref().filter(|_| pane.local_status.is_none() || raw.is_none()) {
                server = true;
                idle |= a.phase == Phase::Idle;
                result.include(a, raw.as_ref(), prefs, &mut best);
            } else if let Some(map) = raw.as_ref() {
                // An older server supplies only raw reports. A local PTY
                // also has a synthetic summary, which can hide a running
                // process or a second, unread report from the same pane.
                use crate::terminal::status::{phase, priority};
                let shown = || map.values().filter(|r| {
                    phase(r.state).is_some_and(|p| prefs.shows(p, Channel::Tabs))
                });
                let unread = shown()
                    .filter(|r| !r.seen && matches!(r.state, 2..=4))
                    .min_by_key(|r| priority(r))
                    .and_then(|r| phase(r.state));
                legacy_unread = legacy_unread.or(unread);
                if id == tab.focused_pane {
                    focused.unread = unread;
                    focused.local_working = shown().any(|r| r.state == 1);
                    if let Some(r) = shown().min_by_key(|r| priority(r)) {
                        focused.phase = phase(r.state);
                        if focused.phase == Some(Phase::Blocked) {
                            focused.message = caption(&r.message);
                        }
                    }
                }
            }
        }
        // TabPill uses the focused pane without a server rollup. In mixed
        // tabs, tabUnseenPane ranks unread blocks ahead of legacy panes.
        if !server {
            return focused;
        }
        if best.is_none() && !idle {
            result = focused;
        }
        result.unread = result.unread.or(legacy_unread);
        result
    }
    fn include(
        &mut self,
        a: &BlockActivity,
        reports: Option<&crate::remote::Reports>,
        prefs: &Notifications,
        best: &mut Option<(fugue_protocol::Group, bool, Reverse<i64>)>,
    ) {
        let Some(group) = a.phase.group() else { return };
        if !prefs.enabled(a.phase) {
            return;
        }
        let visible = prefs.shows(a.phase, Channel::Tabs);
        // Unread and current are separate. A finished shell can leave a dot while
        // an agent in another pane of the same tab is still working.
        if visible && !a.seen
            && a.phase.is_attention()
            && self
                .unread
                .and_then(Phase::group)
                .is_none_or(|old| group < old)
        {
            self.unread = Some(a.phase);
        }
        let key = (group, a.agent.is_none(), Reverse(a.since_ms));
        if best.is_none_or(|rank| key < rank) {
            *best = Some(key);
            // tabStatusPane chooses by enabled state before the chosen
            // pane applies its per-channel visibility preference.
            self.phase = visible.then_some(a.phase);
            self.message = if self.phase == Some(Phase::Blocked) {
                tab_preview::server_message(a, reports).and_then(caption)
            } else {
                None
            };
        }
    }
    pub(super) fn working(&self) -> bool {
        !self.muted && (self.phase == Some(Phase::Working) || self.local_working)
    }
    fn asks(&self, enabled: bool, activity: bool, selected: bool, active: bool) -> bool {
        enabled && !self.muted && !activity && !(selected && active)
    }
}

pub(super) fn caption(s: &str) -> Option<String> {
    s.split([
        '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
    ])
    .find(|line| !line.trim().is_empty())
    .map(|line| line.split_whitespace().collect::<Vec<_>>().join(" "))
}
const FADE: f32 = 0.15;
const HOP_RISE: f32 = 0.2;
const HOP_FALL: f32 = 0.25;
const HOP_HEIGHT: f32 = 6.5;

// TabAttention.secondsToNextBounce uses Foundation's reference date.
// Only read the wall clock when scheduling. Animate on the monotonic clock.
fn next_hop(unix: Duration) -> Duration {
    let reference = Duration::from_secs(978_307_200);
    let phase = unix.saturating_sub(reference).as_micros() % 3_700_000;
    Duration::from_micros((3_700_000 - phase as u64).max(50_000))
}

fn hop(t: f32) -> f32 {
    // SwiftUI easeOut and easeIn cubic curves, evaluated at elapsed time.
    if !(0.0..HOP_RISE + HOP_FALL).contains(&t) {
        return 0.;
    }
    let x = if t < HOP_RISE { t / HOP_RISE } else { (HOP_RISE + HOP_FALL - t) / HOP_FALL };
    let (mut lo, mut hi) = (0., 1.);
    for _ in 0..12 {
        let s = (lo + hi) * 0.5;
        if s * s * (1.74 - 0.74 * s) < x {
            lo = s
        } else {
            hi = s
        }
    }
    HOP_HEIGHT * lo * lo * (3. - 2. * lo)
}

#[derive(Default)]
struct IconHop {
    start: Option<Instant>,
    falling: Option<(Instant, f32)>,
}

impl IconHop {
    // A new waiting tab joins the next shared hop, never the middle of
    // one in progress. Selecting the tab lets the icon settle from its
    // current height, even if the report remains blocked.
    fn sample(&mut self, now: Instant, active: bool) -> (f32, Option<f32>) {
        if !active {
            if let Some(start) = self.start.take().filter(|at| *at <= now) {
                let t = now.duration_since(start).as_secs_f32();
                if t < HOP_RISE {
                    self.falling = Some((now, hop(t)));
                } else if t < HOP_RISE + HOP_FALL {
                    self.falling = Some((start + Duration::from_secs_f32(HOP_RISE), HOP_HEIGHT));
                }
            }
        } else if self.start.is_none_or(|at| {
            now.saturating_duration_since(at).as_secs_f32() >= HOP_RISE + HOP_FALL
        }) {
            let unix = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
            self.start = Some(now + next_hop(unix));
        }
        if let Some((at, height)) = self.falling {
            let t = now.duration_since(at).as_secs_f32();
            if t < HOP_FALL {
                return (height * hop(HOP_RISE + t) / HOP_HEIGHT, Some(0.));
            }
            self.falling = None;
        }
        match self.start {
            Some(at) if at <= now => (hop(now.duration_since(at).as_secs_f32()), Some(0.)),
            Some(at) => (0., Some(at.duration_since(now).as_secs_f32())),
            None => (0., None),
        }
    }
}
// DeckSidebarThreadRowView moves the target by 3.5pt, then reverses it
// after 160 ms. Superpose the two step responses to preserve velocity.
fn deck_spring(t: f32) -> f32 {
    fn step(t: f32) -> f32 {
        if t <= 0. { return 0.; }
        let w = (360_f32 - 8. * 8.).sqrt();
        let (sin, cos) = (w * t).sin_cos();
        3.5 * (1. - (-8. * t).exp() * (cos + (8. / w) * sin))
    }
    step(t) - step(t - 0.16)
}

fn spring(t: f32) -> f32 {
    // Unit-mass damped spring. Reverse the target after the initial 160 ms.
    fn at(t: f32, k: f32, d: f32, x: f32, v: f32) -> (f32, f32) {
        let a = d * 0.5;
        let w = (k - a * a).sqrt();
        let (s, c) = (w * t).sin_cos();
        let decay = (-a * t).exp();
        (
            decay * (x * c + (v + a * x) / w * s),
            decay * (v * c - (a * v + k * x) / w * s),
        )
    }
    let (x, v) = at(t.min(0.16), 380., 14., -3.5, 0.);
    if t < 0.16 {
        3.5 + x
    } else {
        at(t - 0.16, 340., 18., 3.5 + x, v).0
    }
}

#[derive(Clone, Copy, Default)]
struct CaptionFrame {
    alpha: f32,
    offset: f32,
    next: f32,
}
const TITLE_HOLD: f32 = 4.2;

fn message_duration(distance: f32) -> f32 {
    if distance > 0. {
        1.4 + distance / 34. + 1.5
    } else {
        5.1
    }
}

// AppKit restarts only the ticker when its available width changes.
// The title's timer and the crossfade belong to the surrounding caption.
fn resized_phase(elapsed: f32, old_distance: f32, new_distance: f32) -> f32 {
    let end = message_duration(old_distance);
    let phase = elapsed % (end + TITLE_HOLD);
    if phase < end {
        phase.min(FADE)
    } else {
        message_duration(new_distance) + (phase - end)
    }
}

fn cycle(t: f32, distance: f32) -> CaptionFrame {
    let end = message_duration(distance);
    let t = t % (end + TITLE_HOLD);
    let offset = ((t - 1.4) * 34.).clamp(0., distance);
    let fade = if t < end {
        t / FADE
    } else {
        1. - (t - end) / FADE
    }
    .clamp(0., 1.);
    let next = if t < FADE {
        0.
    } else if t >= end + FADE {
        end + TITLE_HOLD - t
    } else if t >= end {
        0.
    } else if distance == 0. || offset >= distance {
        end - t
    } else if t < 1.4 {
        1.4 - t
    } else {
        0.
    };
    CaptionFrame {
        alpha: Motion::ease_in_out(fade),
        offset,
        next,
    }
}

#[derive(Default)]
struct Track {
    icons: super::tab_icons::Stack,
    hop: IconHop,
    visited: bool,
    initialized: bool,
    phase: Option<Phase>,
    changed: Option<Instant>,
    message: Option<String>,
    started: Option<Instant>,
    layout: Option<(f32, f32)>,
    // The caption's actual clip width is only known after GPUI layout.
    measured: Rc<Cell<Option<(f32, f32)>>>,
}
#[derive(Default)]
pub(super) struct Timeline {
    tracks: RefCell<HashMap<Uuid, Track>>,
    next: Cell<Option<Instant>>,
    sampled_at: Option<Instant>,
    timer: settings_line::DeadlineTimer,
}
impl Timeline {
    pub(super) fn icons<R>(&self, id: Uuid, render: impl FnOnce(&mut super::tab_icons::Stack) -> R) -> R {
        render(&mut self.tracks.borrow_mut().entry(id).or_default().icons)
    }
    pub(super) fn begin(&mut self) {
        self.next.set(None);
        self.tracks
            .get_mut()
            .retain(|_, t| std::mem::take(&mut t.visited));
    }
    pub(super) fn begin_deck(&mut self, now: Instant) {
        self.begin();
        self.sampled_at = Some(now);
    }
    pub(super) fn schedule_deck<T: 'static>(&mut self, w: &mut Window, cx: &mut Context<T>) {
        // Request frames during motion, then sleep until the next hop or caption.
        if self.due() {
            self.timer.stop();
            w.request_animation_frame();
        } else {
            self.timer.schedule(self.next.get(), cx);
        }
    }
    pub(super) fn due(&self) -> bool {
        if self.next.get().is_some_and(|t| Instant::now() >= t) {
            self.next.set(None);
            true
        } else {
            false
        }
    }
    fn wake(&self, now: Instant, seconds: f32) {
        let target = now + Duration::from_secs_f32(seconds.max(0.));
        self.next
            .set(Some(self.next.get().map_or(target, |t| t.min(target))));
    }
}
pub(super) struct Frame {
    pub(super) working: bool,
    pub(super) muted: bool,
    dot: Option<Phase>,
    lift: f32,
    message: Option<String>,
    measured: Rc<Cell<Option<(f32, f32)>>>,
    caption: CaptionFrame,
}
impl FugueWorkspace {
    pub(super) fn tab_status(&self, s: &SessionModel, tab: &TabModel) -> Status {
        Status::resolve(tab, &s.panes, &self.prefs.notifications)
    }
    pub(super) fn tab_frame(
        &self,
        id: Uuid,
        status: Status,
        selected: bool,
        activity_detail: bool,
    ) -> Frame {
        let enabled = self.prefs.bounces_tab_icons
            && self.prefs.motion != Motion::Off
            && !crate::config::reduce_motion();
        let asks = status.asks(
            enabled,
            activity_detail,
            selected,
            self.window_active,
        );
        self.tab_attention.frame(id, status, selected, enabled, asks, || self.tr("Waiting for you").into(), false)
    }
}

impl Timeline {
    // Deck tracks one entry per pane, independently from the terminal's tabs.
    // Its Inbox already prints a permanent subtitle instead of a ticker.
    pub(super) fn deck_frame(
        &self, id: Uuid, phase: Option<Phase>, unread: bool, selected: bool,
        waiting: Option<&str>, animate: bool, foreground: bool,
    ) -> Frame {
        let status = Status {
            phase,
            message: waiting.filter(|_| phase == Some(Phase::Blocked)).map(str::to_owned),
            unread: phase.filter(|_| unread),
            ..Default::default()
        };
        let asks = animate && !(selected && foreground);
        self.frame(id, status, selected, animate, asks, String::new, true)
    }

    // In Activity the group already communicates the phase. A transition
    // still springs once, without a repeating hop or a scrolling subtitle.
    pub(super) fn activity_frame(
        &self, id: Uuid, phase: Option<Phase>, unread: bool, selected: bool, animate: bool,
    ) -> Frame {
        let status = Status {
            phase,
            unread: phase.filter(|_| unread),
            ..Default::default()
        };
        self.frame(id, status, selected, animate, false, String::new, true)
    }

    fn frame(
        &self, id: Uuid, status: Status, selected: bool, enabled: bool, asks: bool,
        fallback: impl FnOnce() -> String, deck: bool,
    ) -> Frame {
        let now = self.sampled_at.unwrap_or_else(Instant::now);
        let timeline = self;
        let mut tracks = self.tracks.borrow_mut();
        let track = tracks.entry(id).or_default();
        let waiting = asks && status.phase == Some(Phase::Blocked);
        let mut lift = 0.;
        if enabled
            && track.initialized
            && track.phase != status.phase
            && status.phase.is_some_and(Phase::is_attention)
        {
            track.changed = Some(now);
        }
        track.visited = true;
        track.initialized = true;
        track.phase = status.phase;
        // The one-shot spring finishes even if the report clears.
        // Muting suppresses the repeating hop and caption separately.
        if !enabled {
            track.changed = None;
        }
        if let Some(at) = track.changed {
            let elapsed = now.duration_since(at).as_secs_f32();
            if elapsed < 0.95 {
                lift += if deck { deck_spring(elapsed) } else { spring(elapsed) };
                timeline.wake(now, 0.)
            } else {
                track.changed = None;
            }
        }
        if enabled {
            let active = waiting || (asks && (!deck || !selected) && status.unread == Some(Phase::Error));
            let (offset, wake) = track.hop.sample(now, active);
            lift += offset;
            if let Some(delay) = wake {
                timeline.wake(now, delay);
            }
        } else {
            track.hop = IconHop::default();
        }
        let working = status.working();
        let message = waiting.then(|| {
            status
                .message
                .unwrap_or_else(fallback)
        });
        if message != track.message {
            track.message = message.clone();
            track.started = message.as_ref().map(|_| now);
            track.measured.set(None);
            track.layout = None;
        }
        let mut caption = CaptionFrame::default();
        if let Some(at) = track.started {
            let mut elapsed = now.duration_since(at).as_secs_f32();
            let measured = track.measured.get();
            if let (Some(old), Some(new)) = (track.layout, measured) {
                if layout_changed(old, new) {
                    elapsed = resized_phase(elapsed, old.1, new.1);
                    track.started = Some(now.checked_sub(Duration::from_secs_f32(elapsed)).unwrap_or(now));
                }
            }
            track.layout = measured;
            caption = cycle(elapsed, measured.map_or(0., |(_, distance)| distance));
            timeline.wake(now, caption.next);
        }
        Frame {
            working,
            muted: status.muted,
            dot: status.unread.filter(|_| !selected),
            lift,
            message,
            measured: track.measured.clone(),
            caption,
        }
    }
}

pub(super) fn deck_mark(eye: bool, dark: bool, failed: bool) -> impl IntoElement {
    let (x, y) = if eye { (22.5, 8.5) } else { (17., 5.) };
    unseen::mark(x, y, dark, failed)
}
pub(super) fn indicator(content: impl IntoElement, unseen: bool, dark: bool) -> impl IntoElement {
    div()
        .relative()
        .flex_shrink_0()
        .child(content)
        .when(unseen, |d| d.child(unseen::mark(20.5, 8.5, dark, false)))
}

mod unseen;
mod rotation;

pub(super) fn mute_icon(color: Hsla, angle: i32) -> impl IntoElement {
    let hex = crate::theme::hex(color);
    let svg = format!(
        r##"<svg xmlns="http://www.w3.org/2000/svg" width="33" height="33" viewBox="0 0 11 11">
        <path transform="rotate({angle} 5.5 5.5)" d="M1.4 4H3L6.3 1.5V9.5L3 7H1.4ZM8.2 3Q10 5 8.9 6.6M1 1L10 10" stroke="#{hex:06x}" stroke-width="1.1" stroke-linejoin="round" stroke-linecap="round" fill="none"/>
        </svg>"##
    );
    server_ui::svg_image(svg.into_bytes())
        .size(px(11.))
        .flex_shrink_0()
}
/// The path shares the same line as the title. Shape the complete string
/// before clipping so a long path never squeezes the program name.
fn layout_changed(old: (f32, f32), new: (f32, f32)) -> bool {
    (old.0 - new.0).abs() >= 0.5 || (old.1 - new.1).abs() >= 0.5
}

// Rotation translates the row by a fractional point. GPUI snaps its two
// edges independently, which can change the measured width by one device
// pixel even when the slot is unchanged. Keep scrolling on the old timeline
// and clip to the actual bounds. Never accumulate rounding across frames.
fn ticker_layout(
    previous: Option<(f32, f32)>, room: f32, width: f32, leaning: bool, scale: f32,
) -> (f32, f32) {
    let stable = previous
        .filter(|(old, _)| leaning && (room - *old).abs() * scale <= 1.001)
        .map_or(room, |(old, _)| old);
    (stable, if width > stable + 0.5 { width + 30. } else { 0. })
}

// Both FadingTabCaption and TabAttentionTickerView use a six-point
// linear mask. Sample once per device pixel after GPUI rounds the row.
fn caption_mask(width: f32, scale: f32) -> impl Iterator<Item = (f32, f32, f32)> {
    let count = (width.min(6.) * scale).round().max(1.) as usize;
    let start = (width - count as f32 / scale).max(0.);
    (0..=count).filter_map(move |i| {
        let (left, right, alpha) = if i == 0 {
            (0., start, 1.)
        } else {
            (
                start + (i - 1) as f32 / scale,
                (start + i as f32 / scale).min(width),
                1. - (i as f32 - 0.5) / count as f32,
            )
        };
        (left < right).then_some((left, right, alpha))
    })
}

const CLOSE_INSET: f32 = 5.75;
const CLOSE_SIZE: f32 = 22.;

// Keep two points clear of the 10 pt cross. Clip paint only, so hovering
// cannot resize a tab or restart a scrolling attention message.
pub(super) fn foreground_limit(width: f32, inset: f32, close: bool) -> f32 {
    if !close {
        return f32::INFINITY;
    }
    (width - inset - CLOSE_INSET - CLOSE_SIZE / 2. - 5. - 2.).max(0.)
}

// The session name and host pill each keep their natural width until
// flex layout compresses them. Shape the middle ellipsis in that final box.
pub(super) fn group_label(
    title: String,
    size: f32,
    tilt: session_header::Tilt,
    left: f32,
    color: Hsla,
) -> gpui::Div {
    caption_body(title, String::new(), 0., None, true, size, FontWeight::MEDIUM, tilt, left, color, f32::INFINITY)
}

pub(super) fn lift_caption(
    title: String,
    path: String,
    path_alpha: f32,
    sidebar: bool,
    expansion: f32,
    color: Hsla,
) -> gpui::Div {
    let weight = if sidebar && expansion == 0. {
        FontWeight::MEDIUM
    } else {
        FontWeight::NORMAL
    };
    caption_body(title, path, path_alpha, None, sidebar, 12., weight, Default::default(), 0., color, f32::INFINITY)
}

pub(super) fn activity_label(text: String, size: f32, medium: bool, ink: Hsla) -> gpui::Div {
    activity_title(text, String::new(), size, medium, ink)
}
pub(super) fn activity_title(text: String, detail: String, size: f32, medium: bool, ink: Hsla) -> gpui::Div {
    let weight = if medium { FontWeight::MEDIUM } else { FontWeight::NORMAL };
    div().min_w_0().flex_1().h_full().overflow_hidden().child(
        caption_body(text, detail, 1., None, true, size, weight, Default::default(), 0., ink, f32::INFINITY)
    )
}
pub(super) fn draft_caption(title: String, hint: &str, ink: Hsla, tint: Hsla) -> gpui::Div {
    div().flex_1().min_w_0().h(px(18.)).overflow_hidden().child(
        caption_body(title, hint.into(), 1., Some(tint), false, 13., FontWeight::NORMAL,
            Default::default(), 0., ink, f32::INFINITY)
    )
}
fn caption_body(
    mut title: String,
    path: String,
    path_alpha: f32,
    hint_ink: Option<Hsla>,
    middle: bool,
    size: f32,
    weight: FontWeight,
    tilt: session_header::Tilt,
    left: f32,
    color: Hsla,
    limit: f32,
) -> gpui::Div {
    let boundary = title.len();
    if path_alpha > 0. && !path.is_empty() {
        title.push(' ');
        title.push_str(&path);
    }
    // The session name is medium, but tab titles and paths are regular.
    // Preserve their point size through the six-point fade, including rows
    // using a custom sidebar text size.
    let latin = caption::latin(&title);
    let session = weight == FontWeight::MEDIUM;
    let size = if session {
        caption::label_size(&title, size)
    } else if latin && size >= 13. {
        // The wider Latin advances in the sidebar's small optical face
        // otherwise push the last partial character underneath the mask.
        size - 0.25
    } else {
        size
    };
    let text: SharedString = title.into();
    let label = div().size_full().when(latin && !session && size == 12., |d| {
        d.relative().bottom(px(0.75))
    });
    label.child(
        gpui::canvas(
            |_, _, _| (),
            move |bounds, _, window, cx| {
                let width = f32::from(bounds.size.width).min(limit);
                if width <= 0. || text.is_empty() {
                    return;
                }
                let mut font = window.text_style().font();
                if latin {
                    font.family = caption::LATIN_FACE.into();
                }
                font.weight = weight;
                let (text, boundary) = if middle {
                    let clipped = caption::middle_with_font(window, &text, size, width, font.clone());
                    // With no path, the ellipsis and suffix belong to the
                    // title too. Otherwise they would inherit the path tint.
                    let boundary = if boundary == text.len() {
                        clipped.len()
                    } else {
                        clipped.chars().zip(text[..boundary].chars())
                            .take_while(|(a,b)| a == b).map(|(c,_)| c.len_utf8()).sum()
                    };
                    (SharedString::from(clipped), boundary)
                } else {
                    (text.clone(), boundary)
                };
                let shape = |alpha: f32, w: &Window| {
                    let run = |len, ink: Hsla| gpui::TextRun {
                        len,
                        font: font.clone(),
                        color: ink.opacity(alpha),
                        background_color: None,
                        underline: None,
                        strikethrough: None,
                    };
                    let suffix = hint_ink.unwrap_or_else(|| color.opacity(0.6 * path_alpha));
                    let runs = [run(boundary, color), run(text.len() - boundary, suffix)];
                    let runs = if boundary == text.len() {
                        &runs[..1]
                    } else if boundary == 0 {
                        &runs[1..]
                    } else {
                        &runs[..]
                    };
                    w.text_system()
                        .shape_line(text.clone(), px(size), runs, None)
                };
                let line = shape(1., window);
                let end = f32::from(line.width);
                let h = bounds.size.height;
                if tilt.active() {
                    rotation::paint(
                        window, &line, bounds, tilt, left, 0., width, !middle,
                        |index| color.opacity(if index < boundary { 1. } else { 0.6 * path_alpha }),
                    );
                    return;
                }
                if middle || end <= width - 6. {
                    let _ = line.paint(bounds.origin, h, window, cx);
                    return;
                }
                for (x, right, a) in caption_mask(width, window.scale_factor()) {
                    if x >= end {
                        break;
                    }
                    let clip = gpui::Bounds::new(
                        bounds.origin + gpui::point(px(x), px(0.)),
                        gpui::size(px(right - x), h),
                    );
                    window.with_content_mask(Some(gpui::ContentMask { bounds: clip }), |w| {
                        let _ = if a == 1. {
                            line.paint(bounds.origin, h, w, cx)
                        } else {
                            shape(a, w).paint(bounds.origin, h, w, cx)
                        };
                    });
                }
            },
        )
        .size_full(),
    )
}
impl Frame {
    fn failed_mark(&self, activity: bool) -> bool {
        !activity && self.dot == Some(Phase::Error)
    }
    pub(super) fn deck_icon(&self, tile: gpui::Div, dark: bool, activity: bool) -> gpui::Div {
        tile.relative().bottom(px(self.lift)).when(self.dot.is_some(), |tile| {
            tile.child(deck_mark(false, dark, self.failed_mark(activity)))
        })
    }
    pub(super) fn icon(
        &self,
        badge: gpui::Div,
        prominent: bool,
        visible: bool,
        dark: bool,
        row_offset: f32,
    ) -> gpui::Div {
        let side = if prominent { 22. } else { 18. };
        badge.relative().bottom(px(self.lift - row_offset)).when_some(
            self.dot.filter(|_| visible),
            |d, phase| {
                d.child(unseen::mark(
                    side * 16. / 18.,
                    side * 4. / 18. + 1.,
                    dark,
                    phase == Phase::Error,
                ))
            },
        )
    }
    pub(super) fn label(
        &self,
        title: String,
        path: String,
        size: f32,
        tilt: session_header::Tilt,
        left: f32,
        color: Hsla,
        limit: f32,
    ) -> gpui::Div {
        let frame = self.caption;
        let measure = self.measured.clone();
        div()
            .relative()
            .flex_1()
            .min_w_0()
            .overflow_hidden()
            .h(px(if tilt.active() { 30. } else { size + 5. }))
            .child(
                caption_body(title, path, 1., None, false, size, FontWeight::NORMAL, tilt, left, color, limit)
                    .opacity(1. - frame.alpha),
            )
            .when_some(self.message.clone(), |d, message| {
                // Apply the crossfade to the element so colour emoji also
                // disappear when the normal title returns.
                d.child(div().absolute().inset_0().opacity(frame.alpha).child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, window, cx| {
                            let room = f32::from(bounds.size.width);
                            if room <= 0. {
                                return;
                            }
                            let text: SharedString = message.clone().into();
                            let font = window.text_style().font();
                            let shape = |alpha: f32, w: &Window| {
                                w.text_system().shape_line(
                                    text.clone(),
                                    px(size),
                                    &[gpui::TextRun {
                                        len: text.len(),
                                        font: font.clone(),
                                        color: color.opacity(alpha),
                                        background_color: None,
                                        underline: None,
                                        strikethrough: None,
                                    }],
                                    None,
                                )
                            };
                            let line = shape(1., window);
                            let width = f32::from(line.width).ceil();
                            let layout = ticker_layout(measure.get(), room, width, tilt.active(), window.scale_factor());
                            let distance = layout.1;
                            let offset = if measure.get().is_some_and(|old| layout_changed(old, layout)) {
                                // Never paint the old scroll position into the resized row.
                                // Recompute the timer even when the title is currently at rest.
                                measure.set(Some(layout));
                                window.request_animation_frame();
                                0.
                            } else {
                                if measure.get().is_none() {
                                    measure.set(Some(layout));
                                }
                                frame.offset
                            };
                            let room = room.min(limit);
                            if frame.alpha <= 0. || room <= 0. {
                                return;
                            }
                            for origin in
                                [0., distance]
                                    .into_iter()
                                    .take(if distance > 0. { 2 } else { 1 })
                            {
                                let x = origin - offset;
                                if x >= room || x + width <= 0. {
                                    continue;
                                }
                                if tilt.active() {
                                    rotation::paint(window, &line, bounds, tilt, left, x, room,
                                        true, |_| color);
                                    continue;
                                }
                                let start = bounds.origin + gpui::point(px(x), px(0.));
                                let height = bounds.size.height;
                                if x + width < room - 6. {
                                    let _ = line.paint(start, height, window, cx);
                                    continue;
                                }
                                for (from, to, a) in caption_mask(room, window.scale_factor()) {
                                    if from >= x + width {
                                        break;
                                    }
                                    if to <= x {
                                        continue;
                                    }
                                    let clip = gpui::Bounds::new(
                                        bounds.origin + gpui::point(px(from), px(0.)),
                                        gpui::size(px(to - from), height),
                                    );
                                    window.with_content_mask(
                                        Some(gpui::ContentMask { bounds: clip }),
                                        |w| {
                                            let _ = if a == 1. {
                                                line.paint(start, height, w, cx)
                                            } else {
                                                shape(a, w).paint(start, height, w, cx)
                                            };
                                        },
                                    );
                                }
                            }
                        },
                    )
                    .size_full(),
                ))
            })
    }
}

// A plain Close button keeps tracking its original row while the pointer
// is outside. Never expose two Close buttons during a captured press.
fn hover_owner(enabled: bool, hovered: Option<Uuid>, press: Option<ChromeControl>) -> Option<Uuid> {
    if !enabled {
        return None;
    }
    match press {
        Some(ChromeControl::Command(id, AppCommand::CloseTab)) => Some(id),
        Some(_) => None,
        None => hovered,
    }
}

// The same geometry is painted during removal, without a hover group,
// hit target, tooltip or command on a tab that has left the session.
pub(super) fn close_mark(ink: Hsla, frozen: Option<bool>) -> gpui::Div {
    div()
        .size(px(20.))
        .rounded_full()
        .flex()
        .items_center()
        .justify_center()
        .when(frozen == Some(true), |d| d.bg(ink.opacity(0.075)))
        .when(frozen.is_none(), |d| {
            d.group_hover("tab-close-hit", move |s| s.bg(ink.opacity(0.075)))
        })
        .child(
            div()
                .opacity(if frozen == Some(true) { 1. } else { 0.7 })
                .when(frozen.is_none(), |d| d.group_hover("tab-close-hit", |s| s.opacity(1.)))
                .child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |bounds, _, w, _| {
                            let p = |x, y| bounds.origin + gpui::point(px(x), px(y));
                            let mut path = gpui::PathBuilder::stroke(px(1.25));
                            path.move_to(p(1., 1.));
                            path.line_to(p(9., 9.));
                            path.move_to(p(9., 1.));
                            path.line_to(p(1., 9.));
                            if let Ok(path) = path.build() {
                                w.paint_path(path, ink);
                            }
                        },
                    )
                    .size(px(10.)),
                ),
        )
}

pub(super) fn clipped_icon(icon: gpui::Div, width: f32, limit: f32, inset: f32) -> gpui::Div {
    if width <= limit {
        return icon;
    }
    // Preserve the flex footprint and the vertical hop, clipping only
    // the part of the stack that would cover Close.
    div().relative().w(px(width)).h_full().flex_shrink_0().child(
        div().absolute().left(px(-inset)).top_0().bottom_0()
            .w(px(limit + inset)).pl(px(inset)).overflow_hidden()
            .flex().items_center().child(icon),
    )
}

impl FugueWorkspace {
    pub(super) fn tab_close_visible(&self, id: Uuid) -> bool {
        hover_owner(self.tab_hover_enabled(), self.hovered_tab, self.chrome_press) == Some(id)
    }

    // Working dots and Close occupy the same trailing position.
    pub(super) fn tab_trailing(
        &self,
        id: Uuid,
        working: bool,
        compact: bool,
        interactive: bool,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let base = div()
            .absolute()
            .right(px(CLOSE_INSET))
            .top(px(if compact { 3. } else { 4. }))
            .size(px(CLOSE_SIZE))
            .when(interactive, |d| {
                d.child(self.close_controls.measure_tab_control(id, self.close_anchors.clone()))
            })
            .flex()
            .items_center()
            .justify_center();
        let target = ChromeControl::Command(id, AppCommand::CloseTab);
        if !interactive || !self.tab_close_visible(id) {
            return base.when(working, |d| {
                d.child(crate::chrome::working_dots(
                    t.foreground,
                    self.prefs.motion == Motion::Off,
                ))
            });
        }
        let ink = crate::chrome::toolbar::ink(t.foreground);
        let controls = self.close_controls.clone();
        base.child(
            div()
                .id(("tab-close", id.as_u128() as u64))
                .group("tab-close-hit")
                .size_full()
                .flex()
                .items_center()
                .justify_center()
                .cursor_pointer()
                .primary_action_if(
                    target,
                    cx,
                    move |p| controls.frame(id).is_some_and(|r| tab_drag::inside_strip(r, p)),
                    move |this, w, cx| this.request_close(CloseScope::Tab(id), w, cx),
                )
                .child(self.tips.anchor(target, self.tr("Close Tab"), String::new()))
                .child(close_mark(ink, None)),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use fugue_protocol::{AgentId, BlockedDetail, BlockedKind};
    #[test]
    fn activity_keeps_a_static_caption_and_blue_unread_mark_even_on_error() {
        let timeline = Timeline::default();
        let id = Uuid::new_v4();
        let blocked = timeline.activity_frame(id, Some(Phase::Blocked), true, false, true);
        assert!(blocked.message.is_none());
        assert!(blocked.dot.is_some());
        assert_eq!(blocked.lift, 0.);
        let failed = timeline.activity_frame(id, Some(Phase::Error), true, false, true);
        assert_eq!(failed.dot, Some(Phase::Error));
        assert!(!failed.failed_mark(true));
        assert!(failed.failed_mark(false));
        assert!(timeline.due());
        let seen = timeline.activity_frame(id, Some(Phase::Error), true, true, false);
        assert!(seen.dot.is_none());
        assert_eq!(seen.lift, 0.);
    }
    #[test]
    fn deck_and_pinned_copy_follow_the_same_spring_even_if_a_report_clears() {
        let mut clock = Timeline::default();
        let id = Uuid::new_v4();
        let t = Instant::now();
        let draw = |clock: &Timeline, phase| {
            clock.deck_frame(id, Some(phase), true, false, None, true, true)
        };
        clock.begin_deck(t);
        draw(&clock, Phase::Working);
        clock.begin_deck(t);
        assert_eq!(draw(&clock, Phase::Done).lift, 0.);
        assert_eq!(clock.next.get(), Some(t));
        clock.begin_deck(t + Duration::from_millis(160));
        let peak = draw(&clock, Phase::Done);
        assert!(peak.lift > 3.5);
        assert_eq!(draw(&clock, Phase::Done).lift, peak.lift);
        assert_eq!(draw(&clock, Phase::Working).lift, peak.lift);
        clock.begin_deck(t + Duration::from_secs(1));
        assert_eq!(draw(&clock, Phase::Working).lift, 0.);
        assert_eq!(clock.next.get(), None);
    }

    #[test]
    fn deck_sleeps_until_the_shared_hop_and_cancels_it_on_selection() {
        let mut clock = Timeline::default();
        let id = Uuid::new_v4();
        let t = Instant::now();
        clock.begin_deck(t);
        clock.deck_frame(id, Some(Phase::Error), true, false, None, true, true);
        let next = clock.next.get().unwrap();
        assert!(next > t && next <= t + Duration::from_millis(3701));
        clock.begin_deck(t);
        clock.deck_frame(id, Some(Phase::Error), true, true, None, true, true);
        assert_eq!(clock.next.get(), None);
    }

    #[test]
    fn deck_report_spring_returns_without_moving_the_label() {
        assert_eq!(deck_spring(0.),0.);
        assert!(deck_spring(0.16)>3.5);
        assert!((deck_spring(0.16)-deck_spring(0.1601)).abs()<0.01);
        assert!(deck_spring(0.95).abs()<0.01);
    }

    #[test]
    fn deck_waiting_message_and_unread_badge_follow_foreground_selection() {
        let clock=Timeline::default();
        let id=Uuid::new_v4();
        let frame=|selected,animate,active|clock.deck_frame(id,Some(Phase::Blocked),true,
            selected,Some("Continue?"),animate,active);
        let other=frame(false,true,true);
        assert_eq!(other.message.as_deref(),Some("Continue?"));
        assert_eq!(other.dot,Some(Phase::Blocked));
        let current=frame(true,true,true);
        assert_eq!(current.message,None);
        assert_eq!(current.dot,None);
        let inactive=frame(true,true,false);
        assert_eq!(inactive.message.as_deref(),Some("Continue?"));
        assert_eq!(inactive.dot,None);
        let still=frame(false,false,true);
        assert_eq!(still.message,None);
        assert_eq!(still.lift,0.);
        assert_eq!(still.dot,Some(Phase::Blocked));
        let failed=clock.deck_frame(id,Some(Phase::Error),true,false,None,true,true);
        assert_eq!(failed.dot,Some(Phase::Error));
        assert!(failed.message.is_none());
    }

    #[test]
    fn held_close_owns_one_row_until_release_or_interruption() {
        let [source, neighbour] = [Uuid::new_v4(), Uuid::new_v4()];
        let close = Some(ChromeControl::Command(source, AppCommand::CloseTab));
        for pointer in [None, Some(source), Some(neighbour)] {
            assert_eq!(hover_owner(true, pointer, close), Some(source));
            assert_eq!(hover_owner(false, pointer, close), None);
            assert_eq!(hover_owner(true, pointer, None), pointer);
            assert_eq!(hover_owner(false, pointer, None), None);
            assert_eq!(hover_owner(true, pointer, Some(ChromeControl::NewSession)), None);
        }
    }

    #[test]
    fn close_only_masks_overlapping_ink() {
        for (inset, badge, gap, remaining) in [(12., 24., 8., 0.), (10., 20., 7., 5.25)] {
            let visible = |width, close| {
                let limit = foreground_limit(width, inset, close);
                (limit - badge - gap).max(0.)
            };
            assert_eq!(visible(66., true), remaining);
            assert!(visible(66., false).is_infinite());
            assert_eq!(visible(166., true), 166. - 23.75 - inset - badge - gap);
            assert!(foreground_limit(66., inset, true) >= badge);
        }
    }

    fn activity(phase: Phase, seen: bool) -> BlockActivity {
        let mut a = BlockActivity::idle(0);
        a.phase = phase;
        a.seen = seen;
        a
    }

    fn reports(rows: &[(&str, i32, bool, &str)]) -> crate::remote::Reports {
        rows.iter().map(|&(id, state, seen, text)| {
            (id.to_owned(), fugue_protocol::ProgramStatusRecord {
                id: id.to_owned(),
                state,
                kind: 0,
                progress: -1,
                app: String::new(),
                title: String::new(),
                message: text.to_owned(),
                updated_at_ms: 0,
                seen,
            })
        }).collect()
    }

    #[test]
    fn legacy_split_uses_only_the_focused_panes_caption_dots_and_unread_record() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut tab = TabModel::single(a.id);
        tab.layout = tab.layout.split_leaf(a.id, SplitAxis::Columns, b.id);
        let panes = HashMap::from([(a.id, a.clone()), (b.id, b.clone())]);
        let prefs = Notifications::default();
        *a.activity.lock().unwrap() = None;
        *b.activity.lock().unwrap() = None;
        *b.reports.lock().unwrap() = Some(reports(&[
            ("review", 3, true, "  Check   output?\nDetails"),
            ("error", 4, false, ""),
            ("shell", 1, false, ""),
        ]));
        let quiet = Status::resolve(&tab, &panes, &prefs);
        assert!(quiet.phase.is_none() && quiet.unread.is_none() && !quiet.working());
        tab.focus(b.id);
        let busy = Status::resolve(&tab, &panes, &prefs);
        assert_eq!(busy.phase, Some(Phase::Blocked));
        assert_eq!(busy.message.as_deref(), Some("Check output?"));
        assert_eq!(busy.unread, Some(Phase::Error));
        assert!(busy.working());
        b.mark_visible(None);
        let seen = Status::resolve(&tab, &panes, &prefs);
        assert!(seen.unread.is_none() && seen.working());
        assert_eq!(seen.message, busy.message);
    }

    #[test]
    fn server_caption_uses_matching_report_and_ranks_before_applying_tab_channel() {
        let (a, _a) = TerminalPane::fixture_focus();
        let (b, _b) = TerminalPane::fixture_focus();
        let mut tab = TabModel::single(a.id);
        tab.layout = tab.layout.split_leaf(a.id, SplitAxis::Columns, b.id);
        let panes = HashMap::from([(a.id, a.clone()), (b.id, b.clone())]);
        *a.activity.lock().unwrap() = Some(activity(Phase::Working, true));
        *b.activity.lock().unwrap() = Some(activity(Phase::Blocked, false));
        *b.reports.lock().unwrap() = Some(reports(&[
            ("", 1, false, "Previous phase"),
            ("z", 3, false, "Other"),
            ("a", 3, false, "First  question?\nMore"),
        ]));
        let mut prefs = Notifications::default();
        let waiting = Status::resolve(&tab, &panes, &prefs);
        assert_eq!(waiting.message.as_deref(), Some("First question?"));
        assert_eq!(waiting.unread, Some(Phase::Blocked));
        prefs.toggle(Some(crate::notifications::Status::Blocked), Some(Channel::Tabs));
        let hidden = Status::resolve(&tab, &panes, &prefs);
        assert!(!hidden.working() && hidden.phase.is_none() && hidden.unread.is_none());
        prefs.toggle(Some(crate::notifications::Status::Blocked), None);
        assert!(Status::resolve(&tab, &panes, &prefs).working());
    }

    #[test]
    fn tab_spring_finishes_after_a_transient_report_even_when_muted() {
        let timeline = Timeline::default();
        let id = Uuid::new_v4();
        let draw = |phase, enabled| {
            let status = Status { muted: true, phase, ..Default::default() };
            timeline.frame(id, status, false, enabled, false, String::new, false)
        };
        draw(None, true);
        let frame = draw(Some(Phase::Blocked), true);
        assert!(frame.message.is_none());
        let started = timeline.tracks.borrow()[&id].changed.unwrap();
        draw(None, true);
        assert_eq!(timeline.tracks.borrow()[&id].changed, Some(started));
        draw(None, false);
        assert!(timeline.tracks.borrow()[&id].changed.is_none());
    }

    #[test]
    fn split_priority_and_unread_are_independent() {
        let mut s = Status::default();
        let mut best = None;
        let prefs = Notifications::default();
        for phase in [Phase::Done, Phase::Working, Phase::Error, Phase::Blocked] {
            s.include(&activity(phase, phase == Phase::Blocked), None, &prefs, &mut best);
            assert_eq!(s.phase, Some(phase));
            assert_eq!(s.working(), phase == Phase::Working);
            assert_eq!(
                s.unread,
                Some(if matches!(phase, Phase::Done | Phase::Working) {
                    Phase::Done
                } else {
                    Phase::Error
                })
            );
        }
        let mut prefs = prefs;
        prefs.toggle(
            Some(crate::notifications::Status::Blocked),
            Some(Channel::Tabs),
        );
        s = Status::default();
        best = None;
        s.include(&activity(Phase::Blocked, false), None, &prefs, &mut best);
        assert!(s.phase.is_none() && s.unread.is_none());
    }
    #[test]
    fn caption_prefers_agent_then_recent_then_layout_order() {
        let mut s = Status::default();
        let mut best = None;
        for (agent, at, text) in [
            (None, 100, "shell"),
            (Some(AgentId::Codex), 1, "first"),
            (Some(AgentId::Claude), 9, "   \n Review   this? \r Rest"),
            (Some(AgentId::Codex), 9, "later pane"),
        ] {
            let mut a = activity(Phase::Blocked, false);
            a.agent = agent;
            a.since_ms = at;
            a.blocked = Some(BlockedDetail {
                kind: BlockedKind::Question,
                detail: None,
                message: text.into(),
            });
            s.include(&a, None, &Notifications::default(), &mut best);
        }
        assert_eq!(s.message.as_deref(), Some("Review this?"));
        assert_eq!(caption(" \t\u{2028}\n"), None);
        assert_eq!(
            caption("\r\u{2028}  确认   修改？\n下一行").as_deref(),
            Some("确认 修改？")
        );
    }
    #[test]
    fn active_muted_and_activity_rows_suppress_attention() {
        let mut s = Status::default();
        for (selected, active, asks) in [
            (true, true, false),
            (false, true, true),
            (true, false, true),
            (false, false, true),
        ] {
            assert_eq!(s.asks(true, false, selected, active), asks);
            assert!(!s.asks(false, false, selected, active));
            assert!(!s.asks(true, true, selected, active));
        }
        s.muted = true;
        s.phase = Some(Phase::Working);
        assert!(!s.asks(true, false, false, false) && !s.working());
    }
    #[test]
    fn message_leads_then_scrolls_once_and_restores_title() {
        let close = |a: f32, b: f32| assert!((a - b).abs() < 0.002, "{a} differs from {b}");
        close(cycle(0.075, 0.).alpha, 0.5);
        close(cycle(5.1, 0.).alpha, 1.);
        close(cycle(5.27, 0.).alpha, 0.);
        close(cycle(9.2, 0.).alpha, 0.);
        close(cycle(9.5, 0.).alpha, 1.);
        close(cycle(1.4, 170.).offset, 0.);
        close(cycle(2.4, 170.).offset, 34.);
        close(cycle(6.4, 170.).offset, 170.);
        close(cycle(7.9, 170.).alpha, 1.);
        close(cycle(8.1, 170.).alpha, 0.);
        close(cycle(12.3, 170.).offset, 0.);
        close(cycle(12.3, 170.).alpha, 1.);
    }
    #[test]
    fn leaning_keeps_the_scroll_phase_across_device_rounding_only() {
        let previous = (156., 330.);
        for scale in [1., 1.25, 1.5, 2.] {
            for shift in [-1., 1.] {
                let snapped = 156. + shift / scale;
                assert_eq!(ticker_layout(Some(previous), snapped, 300., true, scale), previous);
                assert_ne!(ticker_layout(Some(previous), snapped, 300., false, scale), previous);
                assert_eq!(ticker_layout(Some(previous), snapped, 156., true, scale).1, 0.);
            }
            assert!(layout_changed(previous, ticker_layout(Some(previous), 151., 300., true, scale)));
        }
    }

    #[test]
    fn resizing_restarts_scroll_without_flashing_or_shortening_the_title() {
        assert!(!layout_changed((150., 170.), (150.25, 170.)));
        assert!(layout_changed((150., 170.), (150.5, 170.)));
        assert!(layout_changed((150., 170.), (150., 0.)));
        let during_scroll = cycle(resized_phase(3., 170., 170.), 170.);
        assert_eq!(during_scroll.offset, 0.);
        assert_eq!(during_scroll.alpha, 1.);
        assert_eq!(resized_phase(0.05, 0., 170.), 0.05);
        let title = cycle(resized_phase(6.1, 0., 170.), 170.);
        assert_eq!(title.alpha, 0.);
        assert!((title.next - 3.2).abs() < 0.001);
        let outgoing = cycle(resized_phase(7.975, 170., 0.), 0.);
        assert!((outgoing.alpha - 0.5).abs() < 0.001);
    }

    #[test]
    fn caption_fade_is_contiguous_at_each_device_scale() {
        for scale in [1., 1.25, 1.5, 1.75, 2.] {
            let width = 160. / scale;
            let mut right = 0.;
            let mut opacity = 1.;
            let mut count = 0;
            for (x, end, alpha) in caption_mask(width, scale) {
                assert!((x - right).abs() < 0.001 && x < end);
                assert!(alpha > 0. && alpha <= opacity);
                if alpha < 1. {
                    assert!(((end - x) * scale - 1.).abs() < 0.001);
                    count += 1;
                }
                right = end;
                opacity = alpha;
            }
            assert_eq!(count, (6. * scale).round() as usize);
            assert!((right - width).abs() < 0.001);
        }
        assert_eq!(caption_mask(0., 1.).count(), 0);
        assert_eq!(caption_mask(2., 1.).collect::<Vec<_>>(), [(0., 1., 0.75), (1., 2., 0.25)]);
    }

    #[test]
    fn waiting_text_uses_the_swiftui_ease_in_out_curve_in_both_directions() {
        let quarter = FADE / 4.;
        assert!((cycle(quarter, 0.).alpha - 0.12916).abs() < 0.001);
        assert!((cycle(5.1 + quarter, 0.).alpha - 0.87084).abs() < 0.001);
    }

    #[test]
    fn newly_waiting_icons_join_the_next_foundation_boundary() {
        let reference = Duration::from_secs(978_307_200);
        let ms = Duration::from_millis;
        assert_eq!(next_hop(reference), ms(3700));
        assert_eq!(next_hop(reference + ms(150)), ms(3550));
        assert_eq!(next_hop(reference + ms(3690)), ms(50));
        assert_eq!(next_hop(reference + ms(3700)), ms(3700));
        assert_eq!(next_hop(reference + ms(7510)), ms(3590));
        let now = Instant::now();
        let mut icon = IconHop::default();
        let (height, wait) = icon.sample(now, true);
        assert_eq!(height, 0.);
        assert!((0.05..=3.7).contains(&wait.unwrap()));
        assert_eq!(icon.sample(now + ms(20), false), (0., None));
    }

    #[test]
    fn selection_during_a_hop_settles_from_the_current_height() {
        let at = Instant::now();
        let ms = Duration::from_millis;
        for elapsed in [100, 200, 310] {
            let mut icon = IconHop { start: Some(at), ..Default::default() };
            let click = at + ms(elapsed);
            let (height, _) = icon.sample(click, true);
            let (release, wake) = icon.sample(click, false);
            assert!(height > 0. && (release - height).abs() < 0.01);
            assert_eq!(wake, Some(0.));
            let midway = icon.sample(click + ms(90), false).0;
            assert!(midway > 0. && midway < height);
            assert_eq!(icon.sample(click + ms(250), false), (0., None));
        }
    }

    #[test]
    fn hop_and_report_spring_follow_mac_timing() {
        assert!(hop(0.) < 0.01 && (hop(0.2) - 6.5).abs() < 0.01);
        assert_eq!(hop(0.45), 0.);
        assert!(spring(0.) < 0.001 && spring(0.16) > 3.5 && spring(0.94).abs() < 0.01);
    }
}
