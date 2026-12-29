//! Show a typed prompt until the agent's own conversation records it.
//! Delivery is ordered, but multiple prompts may appear as one log record.
use super::*;
use fugue_protocol::{BlockActivity, WorkingSub};
use regex::Regex;
use std::sync::LazyLock;

#[derive(Default)]
pub(super) struct Outbox {
    pending: Vec<Prompt>,
    pressed: HashSet<String>,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    edit_bounds: std::rc::Rc<std::cell::Cell<Option<Bounds<Pixels>>>>,
    held: Option<Saved>,
    pub(super) inflight: Option<Saved>,
}

pub(super) struct Saved {
    message: Message,
    text: String,
    chips: Vec<chips::Chip>,
    quotes: Vec<Quote>,
}
impl Saved {
    fn take(d: &mut Draft, message: Message) -> Self {
        d.line.start_edit("");
        d.edited();
        Self {
            message,
            text: std::mem::take(&mut d.text),
            chips: std::mem::take(&mut d.chips),
            quotes: std::mem::take(&mut d.quotes),
        }
    }
    fn restore(mut self, d: &mut Draft) {
        if !self.text.is_empty() && !d.text.is_empty() {
            self.text.push('\n');
        }
        self.text.push_str(&d.text);
        d.text = self.text;
        self.chips.append(&mut d.chips);
        self.quotes.append(&mut d.quotes);
        d.chips = self.chips;
        d.quotes = self.quotes;
        d.line.start_edit(&d.text);
        d.line.focus(&d.text, false);
        d.edited();
    }
}

struct Prompt {
    message: Message,
    known: HashSet<String>,
    sent: Instant,
    log: Option<String>,
    queued: bool,
}
fn candidate(m: &Message) -> bool {
    !m.provisional()
        && matches!(m.role, Role::User | Role::Command(_))
        && !m.text.trim_start().starts_with('/')
}
fn record_id(m: &Message) -> String {
    if !m.id.is_empty() {
        return m.id.clone();
    }
    // Old, unstructured rollout records have no stable turn identifier.
    format!("legacy:{}", m.text)
}
fn prompt(text: &str, images: Vec<crate::terminal::transcript::photo::Photo>) -> Message {
    Message {
        id: format!("deck-pending-{}", Uuid::new_v4()),
        images,
        role: Role::User,
        text: text.to_owned(),
    }
}
impl Composer {
    pub(in crate::workspace_view::deck) fn launch_message(&self, text: &str) -> Option<Message> {
        Some(prompt(text, self.draft()?.prompt_photos()))
    }
    pub(in crate::workspace_view::deck) fn adopt_launch(&mut self, message: Message) {
        if let Some(d) = self.draft_mut() {
            // This first turn has already been submitted by agent.launch. Only
            // track delivery here. There must be no second write to the PTY.
            d.outbox.push(message, &[], None, false);
        }
    }
}
struct Content {
    text: String,
    images: usize,
    hashes: Vec<String>,
}
impl Content {
    fn read(m: &Message) -> Self {
        static IMAGE: LazyLock<Regex> = LazyLock::new(|| {
            Regex::new(r"(?i)\[(?:Image #?\d+|Image: source: [^\]]*|image [^\]]*|图片|图\d+)\]")
                .unwrap()
        });
        static PASTE: LazyLock<Regex> =
            LazyLock::new(|| Regex::new(r"(?i)\[Pasted (?:text|content) #?\d+[^\]]*\]").unwrap());
        let raw = icu_normalizer::ComposingNormalizer::new_nfkc().normalize(&m.text);
        let images = m.images.len().max(IMAGE.find_iter(&raw).count());
        let clean = IMAGE.replace_all(&raw, "");
        let text = PASTE
            .replace_all(&clean, "\u{1}")
            .chars()
            .filter(|c| !c.is_whitespace() && *c != '\u{200b}')
            .collect();
        Self {
            text,
            images,
            hashes: m.images.iter().map(|pic| pic.hash.clone()).collect(),
        }
    }
    fn score(&self, turn: &Self) -> u8 {
        if self.hashes.iter().any(|h| turn.hashes.contains(h)) {
            return 2;
        }
        let (p, t) = (self.text.as_str(), turn.text.as_str());
        if p.is_empty() || t.is_empty() {
            return if p == t && self.images > 0 && turn.images > 0 {
                2
            } else {
                0
            };
        }
        if p == t {
            return 2;
        }
        if t.contains('\u{1}') {
            let mut parts = t.split('\u{1}');
            let Some(mut rest) = p.strip_prefix(parts.next().unwrap()) else {
                return 0;
            };
            if !rest.ends_with(t.rsplit('\u{1}').next().unwrap()) {
                return 0;
            }
            for part in parts.filter(|s| !s.is_empty()) {
                let Some((_, tail)) = rest.split_once(part) else {
                    return 0;
                };
                rest = tail;
            }
            return 2;
        }
        // NFKC expands the ellipsis added by a host into three dots.
        if t.strip_suffix("...")
            .is_some_and(|head| head.chars().count() >= 32 && p.starts_with(head))
        {
            return 2;
        }
        let n = p.chars().count();
        u8::from((n >= 4 && t.contains(p)) || (t.chars().count() * 10 >= n * 6 && p.contains(t)))
    }
}
fn own_work(activity: Option<&BlockActivity>, working: bool) -> Option<Duration> {
    match activity {
        Some(a) if a.phase == Phase::Working => match a.working.as_ref().map(|w| w.sub) {
            Some(WorkingSub::BackgroundOnly | WorkingSub::PendingPrompt) => None,
            Some(_) => Some(Duration::from_secs(3)),
            None => Some(Duration::from_secs(12)),
        },
        _ if working => Some(Duration::from_secs(12)),
        _ => None,
    }
}
impl Outbox {
    fn push(&mut self, message: Message, turns: &[Message], log: Option<String>, busy: bool) {
        let queued = busy
            || !self.pending.is_empty()
            || turns.iter().any(|m| m.id.starts_with("deck-queued-"));
        let known = turns
            .iter()
            .filter(|m| candidate(m))
            .map(record_id)
            .collect();
        self.pending.push(Prompt {
            message,
            known,
            sent: Instant::now(),
            log,
            queued,
        });
    }
    pub(super) fn failed(&mut self, id: &str) {
        self.pending.retain(|p| p.message.id != id);
    }
    fn reconcile(&mut self, turns: &[Message], log: Option<&str>, wait: Option<Duration>) {
        self.pressed.retain(|id| {
            turns.iter().any(|m| m.id == *id) || self.pending.iter().any(|p| p.message.id == *id)
        });
        if self.pending.is_empty() {
            return;
        }
        let live: Vec<_> = turns
            .iter()
            .filter(|m| m.id.starts_with("deck-queued-"))
            .map(Content::read)
            .collect();
        self.pending.retain_mut(|p| {
            let age = p.sent.elapsed();
            if age >= Duration::from_secs(600)
                || p.log.as_deref().zip(log).is_some_and(|(a, b)| a != b)
            {
                return false;
            }
            if p.log.is_none() {
                p.log = log.map(str::to_owned);
            }
            p.queued |= wait.is_some_and(|w| age >= w);
            if p.queued && !live.is_empty() {
                let key = Content::read(&p.message);
                if age >= Duration::from_millis(1200) || live.iter().any(|t| key.score(t) > 0) {
                    return false;
                }
            }
            true
        });
        let mut fresh = Vec::new();
        for turn in turns.iter().filter(|t| candidate(t)) {
            let id = record_id(turn);
            if self.pending.iter().any(|p| !p.known.contains(&id)) {
                fresh.push((id, Content::read(turn), false));
            }
        }
        if fresh.is_empty() {
            return;
        }
        let keys: Vec<_> = self
            .pending
            .iter()
            .map(|p| Content::read(&p.message))
            .collect();
        let mut delivered = 0;
        // Prefer exact content, then containment. The latest duplicate wins.
        // Only after matching all content can a rewritten turn consume a prompt.
        for fallback in [false, true] {
            for (id, target, claimed) in &mut fresh {
                if *claimed {
                    continue;
                }
                let best = (delivered..keys.len())
                    .filter(|&i| !self.pending[i].known.contains(id))
                    .filter_map(|i| {
                        let score = if fallback {
                            u8::from((keys[i].images > 0) == (target.images > 0))
                        } else {
                            keys[i].score(target)
                        };
                        (score > 0).then_some((score, i))
                    })
                    .max();
                if let Some((_, i)) = best {
                    *claimed = true;
                    delivered = i + 1;
                }
            }
        }
        self.pending.drain(..delivered);
        // Don't count the same turn again when polling an unchanged snapshot.
        for p in &mut self.pending {
            p.known.extend(fresh.iter().map(|(id, _, _)| id.clone()));
        }
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn note_historical_turns(
        &mut self,
        start: usize,
        count: usize,
    ) {
        if let Some(draft) = self.composer.draft_mut() {
            for p in &mut draft.outbox.pending {
                p.known.extend(
                    self.thread.messages[start..start + count]
                        .iter()
                        .filter(|m| candidate(m))
                        .map(record_id),
                );
            }
        }
    }
    fn log_identity(&self) -> Option<String> {
        let s = &self.thread.snapshot;
        s.source_path.clone().or_else(|| s.conversation_id.clone())
    }
    fn busy_delay(&self) -> Option<Duration> {
        let pane = self.current().and_then(|r| r.pane.upgrade());
        let activity = pane.as_ref().and_then(|p| p.activity.lock().ok());
        own_work(
            activity.as_deref().and_then(Option::as_ref),
            self.thread.snapshot.working,
        )
    }
    pub(super) fn note_prompt(&mut self, text: &str, hold: bool) -> Option<String> {
        if text.trim_start().starts_with('/')
            || text.is_empty()
            || (!hold && self.thread.target.is_none() && !self.thread.transcript_read)
        {
            return None;
        }
        let message = prompt(text, self.composer.draft()?.prompt_photos());
        let id = message.id.clone();
        if hold {
            let d = self.composer.draft_mut()?;
            d.outbox.held = Some(Saved::take(d, message));
        } else {
            let log = self.log_identity();
            let busy = self.busy_delay().is_some();
            let first = self.thread.carried.last().map_or(0, |m| m.0);
            self.composer.draft_mut()?.outbox.push(
                message,
                &self.thread.messages[first..],
                log,
                busy,
            );
        }
        self.refresh_prompts(None);
        self.thread.follow_latest();
        Some(id)
    }
    pub(in crate::workspace_view::deck) fn refresh_prompts(&mut self, new: Option<Vec<Message>>) {
        let mut messages = if let Some(raw) = new {
            let log = self.log_identity();
            let wait = self.busy_delay();
            if let Some(d) = self.composer.draft_mut() {
                d.outbox.reconcile(&raw, log.as_deref(), wait);
            }
            // Historical turns must never count as delivery of a pending prompt.
            let raw = self.merge_tail(raw);
            let messages = self.with_carried_history(raw);
            self.thread.refresh_reading(&messages);
            messages
        } else {
            self.thread
                .messages
                .iter()
                .filter(|m| !m.id.starts_with("deck-pending-"))
                .cloned()
                .collect()
        };
        if let Some(d) = self.composer.draft() {
            messages.extend(d.outbox.pending.iter().map(|p| p.message.clone()));
            if let Some(h) = &d.outbox.held {
                messages.push(h.message.clone());
            }
        }
        if messages != self.thread.messages {
            self.thread.before_update(&messages);
            self.thread
                .timeline
                .update(&self.thread.messages, &messages);
            self.thread.messages = messages;
        }
    }
    pub(in crate::workspace_view::deck) fn restore_held_prompt(&mut self) -> bool {
        let Some(d) = self.composer.draft_mut() else {
            return false;
        };
        let Some(held) = d.outbox.held.take() else {
            return false;
        };
        held.restore(d);
        self.refresh_prompts(None);
        true
    }
    pub(in crate::workspace_view::deck) fn submit_held_prompt(&mut self, cx: &mut Context<Self>) {
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        let Some(held) = d.outbox.held.take() else {
            self.act(false, cx);
            return;
        };
        let newer = Saved::take(d, prompt("", vec![]));
        held.restore(d);
        self.act(false, cx);
        if let Some(d) = self.composer.draft_mut() {
            if d.pending {
                // Keep the submitted body until acknowledgement for failure recovery.
                let old = Saved::take(d, prompt("", vec![]));
                d.outbox.inflight = Some(old);
                newer.restore(d);
            } else {
                let old = Saved::take(d, prompt("", vec![]));
                newer.restore(d);
                old.restore(d);
            }
        }
        self.refresh_prompts(None);
    }
}
impl Draft {
    pub(in crate::workspace_view::deck) fn held_text(&self) -> Option<&str> {
        self.outbox.held.as_ref().map(|h| h.message.text.as_str())
    }
    pub(super) fn sent_result(
        &mut self,
        result: Result<(), Failure>,
        sent: Option<String>,
        id: Option<String>,
    ) {
        self.complete(result, sent);
        let old = self.outbox.inflight.take();
        if let Err(failure) = result {
            if let Some(id) = id {
                self.outbox.failed(&id)
            }
            if let Some(old) = old {
                old.restore(self);
                self.failure = Some(failure)
            }
        }
    }
}

#[derive(Clone, Copy, PartialEq)]
enum Action {
    Held,
    Claude,
    Cursor,
    Disabled,
}
impl Agents {
    fn queue_action(&self, m: &Message) -> Option<Action> {
        use crate::terminal::agent_prompt::{commands, queue};
        let dest = self.composer.active.as_ref()?;
        let agent = dest.agent.as_ref()?;
        let d = self.composer.draft()?;
        let out = &d.outbox;
        let held = out.held.as_ref().is_some_and(|h| h.message.id == m.id);
        let live = m.id.starts_with("deck-queued-");
        if !held && !live && !out.pending.iter().any(|p| p.message.id == m.id && p.queued) {
            return None;
        }
        if d.pending || d.line.composition_id().is_some() {
            return Some(Action::Disabled);
        }
        if held {
            return Some(Action::Held);
        }
        if dest.key.host.is_some()
            || self.thread.terminal_blocked()
            || self.thread.snapshot.gated
            || self.thread.side_panel
            || self.thread.snapshot.hosted.is_some()
            || out.pressed.contains(&m.id)
        {
            return Some(Action::Disabled);
        }
        let screen = &self.screen.text;
        Some(match commands::cli(&agent.program) {
            "claude"
                if !live
                    && self.busy_delay().is_some()
                    && queue::claude_hint(screen)
                    && self
                        .current()
                        .and_then(|r| r.pane.upgrade())
                        .is_some_and(|p| p.empty_agent_box(agent)) =>
            {
                Action::Claude
            }
            "cursor"
                if live
                    && self
                        .thread
                        .messages
                        .iter()
                        .find(|t| t.id.starts_with("deck-queued-"))
                        == Some(m)
                    && queue::cursor_first(screen, &m.text) =>
            {
                Action::Cursor
            }
            _ => Action::Disabled,
        })
    }
    fn act_on_queue(&mut self, id: &str, edit: bool, cx: &mut Context<Self>) {
        let Some(m) = self.thread.messages.iter().find(|m| m.id == id) else {
            return;
        };
        let Some(action) = self.queue_action(m) else {
            return;
        };
        if edit && action == Action::Held {
            self.cancel_held_prompt();
            self.composer.focused = true;
            cx.notify();
            return;
        }
        if !matches!(action, Action::Claude | Action::Cursor) || (edit && action != Action::Claude)
        {
            return;
        }
        let Some(dest) = self.composer.active.clone() else {
            return;
        };
        let Some(agent) = dest.agent.clone() else {
            return;
        };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        let epoch = pane.input_epoch();
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        let batch: Vec<_> = d
            .outbox
            .pending
            .iter()
            .filter(|p| p.queued)
            .map(|p| p.message.clone())
            .collect();
        if edit && batch.iter().any(|m| !m.images.is_empty()) {
            return;
        }
        if !pane.press_queue(&agent, epoch, &m.text, edit) {
            d.failure = Some(Failure::Gate);
            cx.notify();
            return;
        }
        d.failure = None;
        if !edit {
            d.outbox.pressed.insert(id.to_owned());
            d.outbox.pressed.extend(batch.into_iter().map(|m| m.id));
            self.thread.loaded = None;
            cx.notify();
            return;
        }
        d.pending = true;
        let joined = batch
            .iter()
            .map(|m| m.text.as_str())
            .collect::<Vec<_>>()
            .join("\n");
        let worker = crate::remote::runtime()
            .spawn_blocking(move || pane.retrieve_queue(&agent, epoch.wrapping_add(1), &joined));
        cx.spawn(async move |weak, cx| {
            let ok = worker.await.unwrap_or(false);
            let _ = weak.update(cx, |v, cx| {
                let Some(d) = v.composer.drafts.get_mut(&dest) else {
                    return;
                };
                d.pending = false;
                if ok {
                    let mut texts = Vec::new();
                    for m in batch {
                        if d.outbox.pending.iter().any(|p| p.message.id == m.id) {
                            d.outbox.failed(&m.id);
                            texts.push(m.text);
                        }
                    }
                    if !texts.is_empty() {
                        Saved {
                            message: prompt("", vec![]),
                            text: texts.join("\n"),
                            chips: vec![],
                            quotes: vec![],
                        }
                        .restore(d);
                    }
                } else {
                    d.failure = Some(Failure::Unconfirmed)
                }
                if v.composer.active.as_ref() == Some(&dest) {
                    v.composer.focused = true;
                    v.refresh_prompts(None);
                    v.thread.loaded = None;
                    cx.notify();
                }
            });
        })
        .detach();
        cx.notify();
    }
    pub(in crate::workspace_view::deck) fn queued_line(
        &self,
        row: usize,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let message = &self.thread.messages[row];
        let action = self.queue_action(message)?;
        let d = self.composer.draft()?;
        let agent = &self.composer.active.as_ref()?.agent.as_ref()?.program;
        let name = crate::program::display_name(agent).unwrap_or(agent);
        let zh = self.language.is_chinese();
        let note = if zh {
            format!("排队中，{name} 完成当前步骤后处理")
        } else {
            format!("Queued until {name} finishes this step")
        };
        let ink = p.tertiary();
        let mut line = div()
            .flex()
            .items_center()
            .gap(px(10.))
            .text_size(px(10.5))
            .line_height(px(14.))
            .text_color(ink)
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(4.))
                    .child(
                        div()
                            .size(px(10.))
                            .rounded_full()
                            .border_1()
                            .border_color(ink)
                            .child(symbol(0, ink)),
                    )
                    .child(note),
            );
        for edit in [true, false] {
            let enabled = if edit {
                action == Action::Held
                    || (action == Action::Claude
                        && !d
                            .outbox
                            .pending
                            .iter()
                            .any(|p| p.queued && !p.message.images.is_empty()))
            } else {
                matches!(action, Action::Claude | Action::Cursor)
            };
            let label = match (edit, zh) {
                (true, true) => "编辑",
                (true, false) => "Edit",
                (false, true) => "立即发送",
                _ => "Send now",
            };
            let tip = match (edit, enabled, zh) {
                (true, true, true) if action == Action::Held => "取消等待，把消息放回输入框",
                (true, true, false) if action == Action::Held => {
                    "Return this message to the composer"
                }
                (true, true, true) => "取回 Claude 排队中的消息，一起编辑",
                (true, true, false) => "Return all queued Claude messages to the composer",
                (false, true, true) => "让终端现在处理排队消息",
                (false, true, false) => "Ask the terminal to send the queue now",
                (false, false, true) if action == Action::Held => "模型切换完成后自动发送",
                (false, false, false) if action == Action::Held => "Waiting for the model change",
                (true, false, true) => "当前终端无法取回这条排队消息",
                (true, false, false) => {
                    "This message cannot be retrieved from the current terminal"
                }
                (_, _, true) => "当前终端无法立即发送这条消息",
                _ => "The terminal cannot send this message now",
            };
            let theme = self.theme;
            let id = message.id.clone();
            let button = div()
                .id(gpui::ElementId::Name(format!("queue-{edit}-{id}").into()))
                .relative()
                .flex()
                .items_center()
                .gap(px(4.))
                .text_size(px(11.))
                .text_color(p.muted)
                .font_weight(FontWeight::MEDIUM)
                .opacity(if enabled { 1. } else { 0.45 })
                .child(symbol(if edit { 1 } else { 2 }, p.muted))
                .child(label)
                .tooltip(move |_, cx| {
                    super::super::super::update_notice::detail(tip.to_owned(), theme, cx)
                })
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .when(enabled, |b| {
                    b.cursor_pointer().on_click(cx.listener(move |v, _, _, cx| {
                        cx.stop_propagation();
                        v.act_on_queue(&id, edit, cx)
                    }))
                });
            #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
            let button = button.when(edit && enabled, |b| {
                let rect = d.outbox.edit_bounds.clone();
                b.child(
                    gpui::canvas(|_, _, _| (), move |bounds, _, _, _| rect.set(Some(bounds)))
                        .absolute()
                        .inset_0(),
                )
            });
            line = line.child(button);
        }
        Some(line.into_any_element())
    }
}
fn symbol(kind: u8, ink: Hsla) -> impl IntoElement {
    let points: &[(f32, f32)] = match kind {
        0 => &[(4., 1.3), (4., 4.), (6., 5.)],
        1 => &[
            (1., 10.),
            (1.8, 7.),
            (8., 0.8),
            (10.2, 3.),
            (4., 9.2),
            (1., 10.),
        ],
        _ => &[
            (0.5, 4.5),
            (10., 1.),
            (6.5, 10.5),
            (4.7, 6.3),
            (10., 1.),
            (4.7, 6.3),
            (0.5, 4.5),
        ],
    };
    let size = if kind == 0 { 8. } else { 11. };
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let mut path = gpui::PathBuilder::stroke(px(1.1));
            for (i, &(x, y)) in points.iter().enumerate() {
                let pt = b.origin + gpui::point(px(x), px(y));
                if i == 0 {
                    path.move_to(pt);
                } else {
                    path.line_to(pt);
                }
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, ink)
            }
        },
    )
    .size(px(size))
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn queue_sample(&self) -> (usize, Option<(f32, f32)>) {
        let o = &self.composer.draft().unwrap().outbox;
        (
            o.pending.len(),
            o.edit_bounds
                .get()
                .map(|b| (f32::from(b.center().x), f32::from(b.center().y))),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    fn turn(id: &str, text: &str) -> Message {
        Message {
            id: id.into(),
            role: Role::User,
            text: text.into(),
            images: Vec::new(),
        }
    }
    #[test]
    fn launch_preview_is_reconciled_once_without_resubmission() {
        let mut composer = Composer::default();
        let draft = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        let live = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        composer.bind_pending(draft);
        let message = composer.launch_message("第一条").unwrap();
        composer.forget(draft);
        composer.bind_pending(live);
        composer.adopt_launch(message);
        let o = &mut composer.draft_mut().unwrap().outbox;
        o.reconcile(&[], Some("session-1"), None);
        assert_eq!(o.pending.len(), 1);
        assert!(!o.pending[0].queued);
        o.reconcile(&[turn("wire", "第一条")], Some("session-1"), None);
        assert!(o.pending.is_empty());
        assert_eq!(composer.draft().unwrap().text, "");
    }
    #[test]
    fn delivered_first_does_not_consume_second_on_next_poll() {
        let mut o = Outbox::default();
        let mut rows = vec![turn("0", "first")];
        for text in ["first", "second"] {
            o.push(prompt(text, vec![]), &rows, None, false);
        }
        o.reconcile(&rows, None, None);
        assert_eq!(o.pending.len(), 2);
        assert!(!o.pending[0].queued && o.pending[1].queued);
        rows.push(turn("1", "first"));
        for _ in 0..3 {
            o.reconcile(&rows, None, None);
        }
        assert_eq!(o.pending.len(), 1);
        assert_eq!(o.pending[0].message.text, "second");
        rows.push(turn("2", "/help"));
        o.reconcile(&rows, None, None);
        assert_eq!(o.pending.len(), 1);
        rows.push(turn("3", "rewritten by CLI"));
        o.reconcile(&rows, None, None);
        assert!(o.pending.is_empty());
    }
    #[test]
    fn content_precedes_fallback_and_latest_duplicate_wins() {
        let mut o = Outbox::default();
        for text in ["lost", "longer request", "request", "request", "later"] {
            o.push(prompt(text, vec![]), &[], None, true);
        }
        o.reconcile(&[turn("1", "longer request")], None, None);
        assert_eq!(o.pending.len(), 3);
        o.reconcile(&[turn("2", "request")], None, None);
        assert_eq!(o.pending.len(), 1);
        o.push(prompt("another", vec![]), &[], None, false);
        o.reconcile(&[turn("3", "later\nanother")], None, None);
        assert!(o.pending.is_empty());
    }
    #[test]
    fn handles_paste_markers_image_tokens_and_compatibility_forms() {
        let score = |p: &str, t: &str| {
            Content::read(&prompt(p, vec![])).score(&Content::read(&turn("1", t)))
        };
        assert_eq!(score("Ａ\u{200b}Ｂ\nＣ", "[Image #1] ABC"), 2);
        assert_eq!(score("[图片]", "[图2]"), 2);
        assert_eq!(
            score(
                "left text center notes end",
                "left[Pasted text #2 +39 lines]center[Pasted content #3]end"
            ),
            2
        );
        assert_eq!(score("other end", "left[Pasted text #2]end"), 0);
        assert_eq!(score(&"a".repeat(300), &format!("{}…", "a".repeat(35))), 2);
        let mut o = Outbox::default();
        o.push(prompt("photo [图片]", vec![]), &[], None, false);
        o.reconcile(&[turn("1", "unrelated")], None, None);
        assert_eq!(o.pending.len(), 1);
    }
    #[test]
    fn live_queue_log_switch_failure_and_timeout_remove_stale_rows() {
        let mut o = Outbox::default();
        o.push(prompt("one", vec![]), &[], None, true);
        o.reconcile(&[turn("deck-queued-cursor-0", "one")], None, None);
        assert!(o.pending.is_empty());
        o.push(prompt("two", vec![]), &[], Some("log".into()), false);
        o.reconcile(&[], Some("next"), None);
        assert!(o.pending.is_empty());
        let m = prompt("failed", vec![]);
        o.push(m.clone(), &[], None, false);
        o.failed(&m.id);
        assert!(o.pending.is_empty());
        o.push(prompt("expired", vec![]), &[], None, false);
        o.pending[0].sent -= Duration::from_secs(601);
        o.reconcile(&[], None, None);
        assert!(o.pending.is_empty());
    }
    #[test]
    fn only_real_work_can_promote_a_slow_prompt() {
        let mut a = BlockActivity::idle(0);
        a.phase = Phase::Working;
        for sub in [
            WorkingSub::BackgroundOnly,
            WorkingSub::PendingPrompt,
            WorkingSub::Turn,
        ] {
            a.working = Some(fugue_protocol::WorkingDetail {
                sub,
                retry: None,
                message: String::new(),
            });
            let mut o = Outbox::default();
            o.push(prompt("next", vec![]), &[], None, false);
            o.pending[0].sent -= Duration::from_secs(4);
            o.reconcile(&[], None, own_work(Some(&a), true));
            assert_eq!(o.pending[0].queued, sub == WorkingSub::Turn);
        }
        assert_eq!(own_work(None, true), Some(Duration::from_secs(12)));
    }
    #[test]
    fn held_draft_is_restored_before_newer_text_even_on_failure() {
        let mut d = Draft::default();
        d.text = "held".into();
        let held = Saved::take(&mut d, prompt("held", vec![]));
        assert!(d.text.is_empty());
        d.text = "new".into();
        d.outbox.inflight = Some(held);
        d.sent_result(Err(Failure::Changed), Some("held".into()), None);
        assert_eq!(d.text, "held\nnew");
        assert_eq!(d.failure, Some(Failure::Changed));
    }
}
