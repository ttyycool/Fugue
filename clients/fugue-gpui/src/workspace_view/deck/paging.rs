//! Keep a log cursor separate from the server's moving tail. Only a deliberate
//! scroll towards the end resumes following while a reader is in history.
use super::*;
use crate::terminal::transcript::{
    composer::Snapshot,
    earlier::{Page, Tail},
};
use std::{cell::Cell, collections::HashMap, rc::Rc};

mod placement;
const KEEP: usize = 400;

#[derive(Clone, PartialEq, Eq)]
struct Log {
    source: String,
    path: Option<String>,
    id: Option<String>,
}
impl From<&Snapshot> for Log {
    fn from(s: &Snapshot) -> Self {
        Self {
            source: s.tail.source.clone(),
            path: s.source_path.clone(),
            id: s.conversation_id.clone(),
        }
    }
}

#[derive(Default)]
struct History {
    log: Option<Log>,
    before: Option<u64>,
    requested: bool,
    offsets: HashMap<String, u64>,
}
impl History {
    fn merge(&mut self, shown: &[Message], mut fresh: Vec<Message>, tail: &Tail) -> Vec<Message> {
        let skip = usize::from(
            fresh.len() > 1
                && (fresh[0].id.ends_with("-a-head") || fresh[0].id.contains("-a-head-")),
        );
        let overlap = fresh
            .get(skip)
            .filter(|m| !m.id.is_empty() && !m.provisional())
            .and_then(|first| shown.iter().position(|m| m.id == first.id));
        if let Some(count) = overlap.filter(|&i| i > 0) {
            let keep = if self.requested {
                count
            } else {
                count.min(KEEP.saturating_sub(fresh.len() - skip))
            };
            let prefix = &shown[count - keep..count];
            if keep < count {
                self.before = prefix
                    .first()
                    .and_then(|m| self.offsets.get(&m.id).copied())
                    .or(tail.before);
            }
            let mut combined = Vec::with_capacity(keep + fresh.len() - skip);
            combined.extend(prefix.iter().filter(|m| !m.provisional()).cloned());
            combined.extend(fresh.into_iter().skip(skip));
            fresh = combined;
        } else if overlap.is_none() || !self.requested {
            self.before = tail.before;
            self.requested = false;
        }
        if self.requested {
            self.offsets.clear();
        } else {
            let ids: HashSet<_> = fresh.iter().map(|m| m.id.as_str()).collect();
            self.offsets.retain(|k, _| ids.contains(k.as_str()));
            self.offsets.extend(tail.offsets.iter().cloned());
        }
        fresh
    }
    fn earlier(&mut self, shown: &[Message], page: Page) -> Vec<Message> {
        self.requested = true;
        self.before = page.before;
        self.offsets.clear();
        let mut ids: HashSet<_> = shown.iter().map(|m| m.id.clone()).collect();
        page.messages
            .into_iter()
            .filter(|m| !m.provisional() && !m.id.is_empty() && ids.insert(m.id.clone()))
            .collect()
    }
}

#[derive(Default, Clone, Copy)]
struct Position {
    offset: f32,
    row: Option<(usize, f32)>,
    earlier: Option<(f32, f32)>,
}

const ENTRY_REFRESH: Duration = Duration::from_secs(5);

#[derive(PartialEq, Eq, Default)]
struct Signature {
    count: usize,
    id: String,
    text: usize,
    thoughts: usize,
    steps: usize,
    tools: usize,
    tail: usize,
}
impl Signature {
    // Match DeckTranscriptContentSignature even when only tool output is streaming.
    fn of(messages: &[Message]) -> Self {
        use crate::terminal::transcript::steps::Kind;
        let mut turns = messages.iter().filter(|m| !m.provisional());
        let Some(last) = turns.next_back() else {
            return Self::default();
        };
        let mut sig = Self {
            count: turns.count() + 1,
            id: last.id.clone(),
            text: last.text.len(),
            ..Default::default()
        };
        if let Some(sequence) = last.sequence() {
            sig.steps = sequence.steps.len();
            for step in &sequence.steps {
                sig.tail = match &step.kind {
                    Kind::Text(t) | Kind::Commentary(t) => t.len(),
                    Kind::Thought(t) => {
                        sig.thoughts += t.len();
                        t.len()
                    }
                    Kind::Tool(t) => {
                        sig.tools += 1;
                        t.name.len() + t.detail.len() + t.output.as_ref().map_or(0, String::len)
                    }
                };
            }
        }
        sig
    }
}

struct Place {
    anchor: Option<(String, f32)>,
    offset: f32,
}
#[derive(Clone, Copy)]
struct Restore {
    row: Option<(usize, f32)>,
    offset: f32,
}
impl Place {
    fn resolve(self, messages: &[Message]) -> Restore {
        let row = self
            .anchor
            .and_then(|(id, y)| messages.iter().position(|m| m.id == id).map(|i| (i, y)));
        Restore {
            row,
            offset: self.offset,
        }
    }
}

pub(super) struct Bookmark {
    key: Key,
    pane: Weak<TerminalPane>,
    history: History,
    turns: Vec<Message>,
    target: Target,
    place: Option<Place>,
}
impl Bookmark {
    pub(super) fn matches(&self, row: &Row) -> bool {
        self.key == row.key && self.pane.ptr_eq(&row.pane)
    }
}

#[derive(Default)]
pub(super) struct Reading {
    history: History,
    loading: Option<gpui::Task<()>>,
    position: Rc<Cell<Position>>,
    restore: Cell<Option<Restore>>,
    rows: Rc<std::cell::RefCell<Vec<placement::Geometry>>>,
    hold: Option<placement::Hold>,
    entry: Option<(Instant, Signature)>,
    detached: bool,
    transition: Option<(Instant, f32)>,
}

fn following(previous: bool, delta: f32, remaining: f32) -> bool {
    if remaining <= 2. {
        true
    } else if delta < -0.5 {
        false
    } else if delta > 0.5 {
        remaining <= 72.
    } else {
        previous
    }
}

impl Reading {
    fn refresh_entry(&mut self, messages: &[Message]) -> bool {
        let Some((start, previous)) = &self.entry else {
            return false;
        };
        if start.elapsed() >= ENTRY_REFRESH {
            self.entry = None;
            return false;
        }
        if *previous == Signature::of(messages) {
            return false;
        }
        self.entry = None;
        true
    }
    fn opacity(&self) -> f32 {
        let end = if self.detached { 1. } else { 0. };
        let Some((start, from)) = self.transition else {
            return end;
        };
        let t = (start.elapsed().as_secs_f32() / 0.16).min(1.);
        from + (end - from) * Motion::ease_in_out(t)
    }
    fn detach(&mut self, value: bool) {
        if value != self.detached {
            self.transition = Some((Instant::now(), self.opacity()));
            self.detached = value;
        }
    }
}
impl Conversation {
    pub(super) fn refresh_reading(&mut self, messages: &[Message]) {
        if self.reading.entry.is_some() {
            self.observe_reading();
            if self.reading.refresh_entry(messages) {
                self.follow_latest();
            }
        }
    }
    pub(super) fn reader_input(&mut self) {
        self.reading.hold = None;
        self.reading.entry = None;
    }
    pub(super) fn follow_latest(&mut self) {
        self.reader_input();
        self.reading.restore.set(None);
        self.reading.detach(false);
        self.scroll.scroll_to_bottom();
    }
    pub(super) fn observe_reading(&mut self) {
        let r = &mut self.reading;
        if r.restore.get().is_some() {
            return;
        }
        let offset = -f32::from(self.scroll.offset().y);
        let delta = offset - r.position.get().offset;
        if delta.abs() > 0.5 {
            r.entry = None;
            r.hold = None;
        } else if r.hold.as_ref().is_some_and(placement::Hold::active) {
            return;
        } else {
            r.hold = None;
        }
        let remaining = f32::from(self.scroll.max_offset().height) - offset;
        r.detach(!following(!r.detached, delta, remaining));
        if !r.detached && remaining <= 2. && delta.abs() <= 0.5 {
            // Also follow changes in composer, drawer and wrapped row heights.
            self.scroll.scroll_to_bottom();
        }
    }
    fn place(&self) -> Option<Place> {
        let r = &self.reading;
        if !r.detached {
            return None;
        }
        // A second switch can happen before the first prepaint.
        let position = r.position.get();
        let restore = r.restore.get().unwrap_or(Restore {
            row: position.row,
            offset: position.offset,
        });
        let anchor = restore.row.and_then(|(row, y)| {
            let m = self.messages.get(row)?;
            (!m.id.is_empty() && !m.provisional()).then(|| (m.id.clone(), y))
        });
        Some(Place {
            anchor,
            offset: restore.offset,
        })
    }
    fn restore_anchor(&mut self, place: Option<Place>, messages: &[Message]) {
        if let Some(place) = place {
            self.reading.detach(true);
            self.reading.restore.set(Some(place.resolve(messages)));
        }
    }
    pub(super) fn before_update(&mut self, messages: &[Message]) {
        self.observe_reading();
        if !self.reading.detached {
            self.follow_latest();
        } else {
            self.restore_anchor(self.place(), messages);
        }
    }
}

impl Agents {
    pub(super) fn remember_reading(&mut self) {
        let Some(row) = self.current() else { return };
        let (key, pane) = (row.key, row.pane.clone());
        let Some(target) = self.thread.target.clone() else {
            return;
        };
        if self.thread.reading.history.log.is_none() {
            return;
        }
        self.thread.observe_reading();
        let turns = self
            .current_turns()
            .iter()
            .filter(|m| !m.provisional())
            .cloned()
            .collect();
        let place = self.thread.place();
        let history = std::mem::take(&mut self.thread.reading.history);
        self.bookmarks.retain(|b| b.key != key);
        self.bookmarks.push_front(Bookmark {
            key,
            pane,
            history,
            turns,
            target,
            place,
        });
        self.bookmarks.truncate(12);
    }
    pub(super) fn recall_reading(&mut self) {
        let Some(index) = self
            .current()
            .and_then(|r| self.bookmarks.iter().position(|b| b.matches(r)))
        else {
            return;
        };
        let b = self.bookmarks.remove(index).unwrap();
        if self.thread.target.as_ref() != Some(&b.target) {
            return;
        }
        let Some(log) = &b.history.log else { return };
        // Reuse transcript identity only. Approval cards, requests and working
        // state must always come from the current snapshot.
        self.thread.snapshot.source_path = log.path.clone();
        self.thread.snapshot.conversation_id = log.id.clone();
        self.thread.snapshot.tail.source = log.source.clone();
        self.thread.reading.history = b.history;
        let messages = self.with_carried_history(b.turns);
        let t = &mut self.thread;
        t.timeline.update(&[], &messages);
        if b.place.is_some() {
            t.restore_anchor(b.place, &messages);
            t.reading.entry = Some((Instant::now(), Signature::of(&messages)));
        } else {
            t.follow_latest();
        }
        t.messages = messages;
    }
    pub(super) fn merge_tail(&mut self, raw: Vec<Message>) -> Vec<Message> {
        let log = Log::from(&self.thread.snapshot);
        if log.path.is_none() && log.id.is_none() {
            if self.thread.reading.history.log.is_some() {
                self.thread.reading = Reading::default();
                self.thread.follow_latest();
            }
            return raw;
        }
        let first = self.thread.carried.last().map_or(0, |m| m.0);
        let changed = self.thread.reading.history.log.as_ref() != Some(&log);
        if changed {
            self.thread.reading = Reading::default();
            self.thread.scroll = ScrollHandle::default();
            self.thread.reading.history.log = Some(log);
            self.thread.follow_latest();
        }
        let shown = if changed {
            &[][..]
        } else {
            &self.thread.messages[first..]
        };
        self.thread
            .reading
            .history
            .merge(shown, raw, &self.thread.snapshot.tail)
    }
    pub(super) fn has_earlier(&self) -> bool {
        let s = &self.thread.snapshot;
        self.selection.is_some_and(|k| k.host.is_none())
            && self.pending_tab().is_none()
            && self.thread.reading.history.before.is_some()
            && s.tail.source.starts_with("track_a_")
            && s.source_path.is_some()
    }
    fn load_earlier(&mut self, cx: &mut Context<Self>) {
        if !self.has_earlier() || self.thread.reading.loading.is_some() {
            return;
        }
        let Some(target) = self.thread.target.clone() else {
            return;
        };
        let key = self.selection;
        let log = Log::from(&self.thread.snapshot);
        let source = target.clone();
        self.thread.reading.entry = None;
        let identity = log.clone();
        let before = self.thread.reading.history.before.unwrap();
        let task = crate::remote::runtime().spawn_blocking(move || {
            source.earlier(&identity.source, identity.path.as_deref()?, before)
        });
        self.thread.reading.loading = Some(cx.spawn(async move |weak, cx| {
            let page = task.await.unwrap_or_default();
            let _ = weak.update(cx, |v, cx| {
                if v.selection != key || v.thread.target.as_ref() != Some(&target) {
                    return;
                }
                let t = &mut v.thread;
                t.reading.loading = None;
                cx.notify();
                if Log::from(&t.snapshot) != log || t.reading.history.before != Some(before) {
                    return;
                }
                let Some(page) = page else { return };
                let first = t.carried.last().map_or(0, |m| m.0);
                let extra = t.reading.history.earlier(&t.messages[first..], page);
                let anchor = t.place();
                let mut rows = std::mem::take(&mut t.messages);
                t.timeline.insert(first, &extra);
                let count = extra.len();
                rows.splice(first..first, extra);
                t.restore_anchor(anchor, &rows);
                t.messages = rows;
                v.note_historical_turns(first, count);
            });
        }));
        cx.notify();
    }

    pub(super) fn track_rows(
        &self,
        body: gpui::Div,
        items: Vec<usize>,
        button: Option<usize>,
    ) -> gpui::Div {
        let scroll = self.thread.scroll.clone();
        let position = self.thread.reading.position.clone();
        let rows = self.thread.reading.rows.clone();
        body.on_children_prepainted(move |bounds, _, _| {
            let top = scroll.bounds().top();
            let mut measured = rows.borrow_mut();
            measured.clear();
            measured.extend(items.iter().map(|&i| {
                let b = bounds[i];
                placement::Geometry {
                    top: (b.top() - top).into(),
                    height: b.size.height.into(),
                }
            }));
            let row = measured
                .iter()
                .enumerate()
                .find_map(|(row, b)| (b.top + b.height > 0.).then_some((row, b.top)));
            let earlier = button
                .and_then(|i| bounds.get(i))
                .map(|b| (b.center().x.into(), b.center().y.into()));
            position.set(Position {
                offset: -f32::from(scroll.offset().y),
                row,
                earlier,
            });
        })
    }
    pub(super) fn earlier_button(&self, p: Palette, cx: &mut Context<Self>) -> impl IntoElement {
        let loading = self.thread.reading.loading.is_some();
        let label = match (self.language.is_chinese(), loading) {
            (true, true) => "正在加载更早的记录…",
            (true, false) => "加载更早的记录",
            (false, true) => "Loading earlier messages…",
            (false, false) => "Load earlier messages",
        };
        div()
            .w_full()
            .h(px(26.))
            .flex_shrink_0()
            .flex()
            .justify_center()
            .child(
                div()
                    .id("deck-load-earlier")
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .h_full()
                    .px(px(12.))
                    .rounded_full()
                    .border_1()
                    .border_color(p.ink.opacity(0.12))
                    .text_color(if loading { p.tertiary() } else { p.muted })
                    .text_size(px(12.))
                    .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                    .when(!loading, |b| {
                        b.cursor_pointer()
                            .hover(move |s| s.bg(p.hover).text_color(p.ink))
                            .on_click(cx.listener(|v, _, _, cx| {
                                cx.stop_propagation();
                                v.load_earlier(cx)
                            }))
                    })
                    .child(if loading {
                        div().child("…").into_any_element()
                    } else {
                        arrow(false, p.muted, 1.).into_any_element()
                    })
                    .child(label),
            )
    }
    pub(super) fn jump_button(
        &self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let r = &self.thread.reading;
        let alpha = if self.motion == Motion::Off || crate::config::reduce_motion() {
            if r.detached {
                1.
            } else {
                0.
            }
        } else {
            if r.transition
                .is_some_and(|(start, _)| start.elapsed().as_secs_f32() < 0.16)
            {
                w.request_animation_frame()
            }
            r.opacity()
        };
        if alpha <= 0.001 {
            return None;
        }
        let scale = 0.9 + 0.1 * alpha;
        let inset = 16. * (1. - scale);
        let theme = self.theme;
        let tip = if self.language.is_chinese() {
            "滚动到底部"
        } else {
            "Scroll to bottom"
        };
        Some(
            div()
                .id("deck-jump-latest")
                .absolute()
                .bottom(px(12. + inset))
                .right(px(22. + inset))
                .size(px(32. * scale))
                .rounded_full()
                .border_1()
                .border_color(p.ink.opacity(0.18))
                .bg(p.raised())
                .opacity(alpha)
                .flex()
                .items_center()
                .justify_center()
                .shadow(vec![gpui::BoxShadow {
                    color: hsla(0., 0., 0., if theme.dark { 0.42 } else { 0.12 }),
                    offset: gpui::point(px(0.), px(3.)),
                    blur_radius: px(10.),
                    spread_radius: px(0.),
                }])
                .child(arrow(true, p.ink, scale))
                .when(r.detached, |b| {
                    b.cursor_pointer()
                        .tooltip(move |_, cx| {
                            super::super::update_notice::detail(tip.to_owned(), theme, cx)
                        })
                        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                        .on_click(cx.listener(|v, _, _, cx| {
                            cx.stop_propagation();
                            v.thread.follow_latest();
                            cx.notify()
                        }))
                })
                .into_any_element(),
        )
    }
}
pub(super) fn arrow(down: bool, color: Hsla, scale: f32) -> impl IntoElement {
    let size = if down { 12. } else { 10. };
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let s = scale * size / 12.;
            let dy = if down { s } else { -s };
            let at = |x: f32, y: f32| b.center() + gpui::point(px(x * s), px(y * dy));
            let mut path = gpui::PathBuilder::stroke(px(1.6 * s));
            path.move_to(at(-4.6, 0.5));
            path.line_to(at(0., 5.));
            path.line_to(at(4.6, 0.5));
            path.move_to(at(0., 5.));
            path.line_to(at(0., -5.5));
            if let Ok(path) = path.build() {
                w.paint_path(path, color)
            }
        },
    )
    .size(px(size * scale))
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn reader_fixture(
        &mut self,
        count: usize,
        suffix: &str,
        cx: &mut Context<Self>,
    ) {
        let turns = (1..=count).map(|i| {
            let (role,text) = if i%2==1 {
                (Role::User,format!("Check the changes in revision {}.",(i+1)/2))
            } else {
                (Role::Assistant(None),format!("Revision {} adds keyboard navigation to the session list. The active row stays visible when switching between projects.",i/2))
            };
            Message {id: format!("revision-{i}"), role, images: vec![], text: if i==count {text+suffix} else {text} }
        }).collect();
        assert!(self.thread.target.is_some());
        self.thread.snapshot.tail.source = "track_a_codex".into();
        self.thread.snapshot.conversation_id = Some("offline-review".into());
        self.thread.opening.started = None;
        self.thread.transcript_read = true;
        self.refresh_prompts(Some(turns));
        cx.notify();
    }
    pub(in crate::workspace_view) fn reader_move(
        &mut self,
        offset: Option<f32>,
        cx: &mut Context<Self>,
    ) {
        if let Some(y) = offset {
            self.thread.scroll.set_offset(gpui::point(px(0.), -px(y)));
        } else {
            self.thread.reading.entry.as_mut().unwrap().0 = Instant::now() - Duration::from_secs(6);
        }
        cx.notify();
    }
    pub(in crate::workspace_view) fn reader_position(
        &self,
    ) -> (usize, Option<(String, f32)>, bool, bool) {
        (
            self.thread.messages.len(),
            self.thread.place().and_then(|p| p.anchor),
            self.thread.transcript_read,
            self.thread.reading.entry.is_some(),
        )
    }
    pub(in crate::workspace_view) fn reader_sample(
        &self,
    ) -> (bool, f32, Option<(f32, f32)>, (f32, f32)) {
        let sc = &self.thread.scroll;
        let b = sc.bounds();
        let r = &self.thread.reading;
        (
            r.detached,
            f32::from(sc.max_offset().height + sc.offset().y),
            r.position.get().earlier,
            (f32::from(b.right()) - 38., f32::from(b.bottom()) - 28.),
        )
    }
    pub(in crate::workspace_view) fn reader_top(&self, cx: &mut Context<Self>) {
        let sc = &self.thread.scroll;
        let y = self
            .thread
            .reading
            .position
            .get()
            .earlier
            .map_or(px(0.), |(_, y)| {
                sc.offset().y + sc.bounds().top() + px(30. - y)
            });
        sc.set_offset(gpui::point(px(0.), y.min(px(0.))));
        cx.notify();
    }
    pub(in crate::workspace_view) fn reader_switch(&mut self, pane: Uuid, cx: &mut Context<Self>) {
        let key = self.rows.iter().find(|r| r.key.pane == pane).unwrap().key;
        self.select(Some(key), cx);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn turn(id: &str) -> Message {
        Message {
            id: id.into(),
            images: vec![],
            role: Role::User,
            text: id.into(),
        }
    }
    #[test]
    fn returning_to_history_only_follows_new_confirmed_content_during_entry() {
        let rows = vec![turn("a"), turn("b")];
        let mut reading = Reading::default();
        reading.entry = Some((Instant::now(), Signature::of(&rows)));
        let mut draft = rows.clone();
        draft.push(turn("deck-pending-preview"));
        assert!(!reading.refresh_entry(&draft));
        assert!(!reading.refresh_entry(&rows));
        let mut changed = rows.clone();
        changed[1].text.push_str("新");
        assert!(reading.refresh_entry(&changed));
        assert!(!reading.refresh_entry(&rows));
        reading.entry = Some((Instant::now() - ENTRY_REFRESH, Signature::of(&rows)));
        assert!(!reading.refresh_entry(&changed));
        assert!(reading.entry.is_none());
    }
    #[test]
    fn streamed_tools_and_same_length_replacements_use_the_mac_tail_signature() {
        use crate::terminal::transcript::steps::{Kind, Sequence, Step, Tool};
        let signature = |text: &str, output: &str| {
            let mut m = turn("a");
            m.text = text.to_owned();
            m.role = Role::Assistant(Some(Arc::new(Sequence {
                id: "s".into(),
                agent: "codex".into(),
                steps: vec![Step {
                    id: "t".into(),
                    kind: Kind::Tool(Box::new(Tool {
                        name: "Read".into(),
                        output: Some(output.into()),
                        ..Default::default()
                    })),
                }],
            })));
            Signature::of(&[m])
        };
        assert!(signature("abc", "x") == signature("好", "y"));
        assert!(signature("abc", "x") != signature("abc", "xy"));
        assert!(Signature::of(&[turn("a")]) != Signature::of(&[turn("b")]));
    }
    #[test]
    fn bookmark_resolves_after_prepend_and_keeps_offset_if_row_disappears() {
        let place = || Place {
            anchor: Some(("a".into(), -5.5)),
            offset: 421.,
        };
        assert_eq!(
            place().resolve(&[turn("b"), turn("a")]).row,
            Some((1, -5.5))
        );
        let gone = place().resolve(&[turn("b")]);
        assert_eq!(gone.row, None);
        assert_eq!(gone.offset, 421.);
    }
    #[test]
    fn scrolling_up_detaches_immediately_and_only_down_rejoins_near_end() {
        assert!(!following(true, -4., 4.));
        assert!(!following(false, 0., 38.));
        assert!(following(false, 3., 72.));
        assert!(!following(false, 3., 73.));
        assert!(following(false, 0., 2.));
        assert!(following(true, 0., 88.));
    }
    #[test]
    fn prepended_pages_survive_a_moving_tail_and_drop_duplicate_or_provisional_rows() {
        let mut h = History::default();
        let mut shown = vec![turn("b"), turn("c"), turn("deck-queued-temp")];
        let mut old = h.earlier(
            &shown,
            Page {
                messages: vec![turn("a"), turn("a"), turn("b")],
                before: None,
            },
        );
        old.append(&mut shown);
        let tail = Tail {
            before: Some(99),
            ..Default::default()
        };
        let rows = h.merge(&old, vec![turn("c"), turn("d")], &tail);
        assert_eq!(rows, vec![turn("a"), turn("b"), turn("c"), turn("d")]);
        assert_eq!(h.before, None);
        assert!(h.requested);
        let reset = h.merge(&rows, vec![turn("z")], &tail);
        assert_eq!(reset, vec![turn("z")]);
        assert!(!h.requested);
        assert_eq!(h.before, Some(99));
    }
    #[test]
    fn automatic_history_is_bounded_and_uses_the_first_retained_offset() {
        let mut h = History::default();
        let shown: Vec<_> = (0..400).map(|n| turn(&n.to_string())).collect();
        h.offsets.insert("1".into(), 25);
        let fresh = vec![turn("399"), turn("400")];
        let merged = h.merge(&shown, fresh.clone(), &Tail::default());
        assert_eq!(merged.len(), 400);
        assert_eq!(h.before, Some(25));
        h.requested = true;
        assert_eq!(h.merge(&shown, fresh, &Tail::default()).len(), 401);
    }
    #[test]
    fn truncated_head_preserves_full_row_and_replaces_streaming_answer() {
        let mut h = History::default();
        let shown = vec![turn("a"), turn("deck-queued-old"), turn("b")];
        let mut answer = turn("b");
        answer.text = "new".into();
        let rows = h.merge(
            &shown,
            vec![turn("claude-a-head"), answer.clone()],
            &Tail::default(),
        );
        assert_eq!(rows, vec![turn("a"), answer]);
    }
}
