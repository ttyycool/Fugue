//! Per-thread drafts and platform text input for the Agents window.
use super::*;
use crate::terminal::agent_prompt::{Agent, Failure};
use gpui::Bounds;
mod chips;
#[cfg(windows)]
mod drop_zone;
mod mentions;
pub(super) use mentions::index;
mod outbox;
mod scroll;
mod side;
mod slash;

fn completion_key(e: &KeyDownEvent) -> bool {
    let k = &e.keystroke;
    let mods = &k.modifiers;
    match k.key.as_str() {
        "escape" => true,
        "enter" => !mods.shift && !mods.alt && !mods.platform,
        "up" | "down" | "tab" => !mods.shift && !mods.alt && !mods.control && !mods.platform,
        _ => false,
    }
}

// SwiftUI strokes the outside of the six-point inset. GPUI includes its
// border in the box, so leave five more points between the border and rows.
fn completion_panel(width: f32, p: Palette) -> gpui::Div {
    let dark = p.canvas.l < 0.5;
    div()
        .occlude()
        .w(px(width))
        .p(px(5.))
        .rounded(px(11.))
        .bg(p.raised())
        .border_1()
        .border_color(p.strong_border())
        .shadow(vec![gpui::BoxShadow {
            color: hsla(0., 0., 0., if dark { 0.45 } else { 0.12 }),
            offset: gpui::point(px(0.), px(4.)),
            blur_radius: px(14.),
            spread_radius: px(0.),
        }])
}

#[derive(Hash, PartialEq, Eq, Clone)]
struct Destination {
    key: Key,
    agent: Option<Agent>,
}

/// The launch payload includes formatted references. History and removal
/// of acknowledged attachments need the original draft instead.
pub(super) struct HandoffPrompt {
    pub(super) prompt: String,
    text: String,
    quotes: Vec<Uuid>,
    chips: Vec<Uuid>,
}

use super::quotes::{blockquote, Heading, Origin};

#[derive(Clone)]
struct Attribution {
    author: String,
    agent: String,
    earlier: bool,
}

impl From<&str> for Attribution {
    fn from(agent: &str) -> Self {
        Self {
            author: agent.to_owned(),
            agent: agent.to_owned(),
            earlier: false,
        }
    }
}

#[derive(Clone)]
struct Quote {
    id: Uuid,
    attribution: Attribution,
    excerpt: bool,
    source: Key,
    destination: Key,
    title: String,
    text: String,
}

impl Quote {
    // A staged switch only affects the next send. Cancelling it must put
    // this conversation's headings back without changing the original source.
    fn heading(&self, switching: bool) -> Heading {
        let same = self.source == self.destination;
        let origin = if self.attribution.earlier || (switching && same) {
            Origin::Previous(self.attribution.agent.clone())
        } else if same {
            Origin::Here
        } else {
            Origin::Elsewhere {
                title: self.title.clone(),
                agent: self.attribution.agent.clone(),
            }
        };
        Heading {
            author: self.attribution.author.clone(),
            excerpt: self.excerpt,
            origin,
        }
    }
    fn preview(&self) -> impl Iterator<Item = &str> {
        self.text
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .take(2)
    }
    fn height(&self) -> f32 {
        28. + self.preview().count() as f32 * 18.
    }
}

impl Draft {
    const HISTORY_LIMIT: usize = 40;

    // A switch can finish after the new tab has already accepted input.
    // Keep its history and its cursor into that history when prepending.
    fn prepend_history(&mut self, mut earlier: Vec<String>) {
        if earlier.is_empty() {
            return;
        }
        if earlier.last() == self.history.first() {
            earlier.pop();
        }
        let keep = Self::HISTORY_LIMIT.saturating_sub(self.history.len());
        earlier.drain(..earlier.len().saturating_sub(keep));
        if let Some((i, _)) = &mut self.browsing {
            *i += earlier.len();
        }
        earlier.append(&mut self.history);
        self.history = earlier;
    }

    fn push_quote(
        &mut self,
        text: &str,
        attribution: Attribution,
        excerpt: bool,
        source: Destination,
        title: String,
    ) {
        use unicode_segmentation::UnicodeSegmentation;
        let text = text.trim();
        if text.is_empty() {
            return;
        }
        let text = if let Some((end, _)) = text.grapheme_indices(true).nth(4000) {
            format!("{}\n…", &text[..end])
        } else {
            text.to_string()
        };
        if !self.quotes.iter().any(|q| q.text == text) {
            self.quotes.push(Quote {
                id: Uuid::new_v4(),
                attribution,
                excerpt,
                source: source.key,
                destination: source.key,
                title: title.replace(['\r', '\n'], " "),
                text,
            });
        }
    }
    fn outgoing(&self) -> String {
        self.compose_prompt(false)
    }
    fn compose_prompt(&self, switching: bool) -> String {
        let mut blocks = Vec::new();
        for q in &self.quotes {
            let block = format!("> {}\n{}", q.heading(switching).wire(), blockquote(&q.text));
            blocks.push(block);
        }
        let content = self.referenced_text();
        if !content.is_empty() {
            blocks.push(content);
        }
        blocks.join("\n\n")
    }
}

impl Agents {
    pub(super) fn quote_reply(
        &mut self,
        row: usize,
        child: bool,
        text: &str,
        excerpt: bool,
        cx: &mut Context<Self>,
    ) {
        let Some(dest) = &self.composer.active else {
            return;
        };
        let Some(agent) = &dest.agent else { return };
        let previous = if child {
            None
        } else {
            self.thread.earlier_agent(row)
        };
        let current = self.thread.snapshot.name.trim();
        let name = previous.unwrap_or_else(|| {
            if current.is_empty() {
                crate::program::display_name(&agent.program).unwrap_or(&agent.program)
            } else {
                current
            }
        });
        let mut author = Attribution::from(name);
        author.earlier = previous.is_some();
        if child {
            author.author = self.thread.child.title().to_owned();
        }
        let source = dest.clone();
        let title = self.current().map(|r| r.title.clone()).unwrap_or_default();
        self.inspector.blur();
        self.drawer.blur();
        if let Some(d) = self.composer.draft_mut() {
            d.push_quote(text, author, excerpt, source, title);
            d.line.restart_blink();
            self.composer.focused = !child;
            cx.notify();
        }
    }
    fn quote_tray(
        &self,
        quotes: &[Quote],
        p: Palette,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        if quotes.is_empty() {
            return (0., None);
        }
        let height = (quotes.iter().map(|q| q.height() + 6.).sum::<f32>() - 6.).min(142.);
        let mut cards = div()
            .id("agents-quote-list")
            .h(px(height))
            .flex_shrink_0()
            .overflow_y_scroll()
            .px(px(12.))
            .flex()
            .flex_col()
            .gap(px(6.));
        let accent = p.accent().opacity(0.7);
        let switching = self.handoff_tab().is_some();
        let theme = self.theme;
        let zh = self.language.is_chinese();
        for (n, q) in quotes.iter().enumerate() {
            let id = q.id;
            let full = q.text.clone();
            cards = cards.child(
                div()
                    .id(("agents-quote-card", n))
                    .deck_help(full.clone())
                    .flex()
                    .flex_shrink_0()
                    .gap(px(8.))
                    .h(px(q.height()))
                    .px(px(8.))
                    .py(px(6.))
                    .rounded(px(8.))
                    .bg(if theme.dark {
                        hsla(0., 0., 1., 0.06)
                    } else {
                        hsla(0., 0., 0., 0.05)
                    })
                    .border_1()
                    .border_color(if theme.dark {
                        hsla(0., 0., 1., 0.075)
                    } else {
                        hsla(0., 0., 0., 0.08)
                    })
                    .child(div().w(px(2.5)).rounded(px(1.)).bg(accent))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .text_color(p.muted)
                            .text_size(px(11.5))
                            .line_height(px(16.))
                            .gap(px(2.))
                            .child(
                                div()
                                    .truncate()
                                    .line_height(px(14.))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_size(px(10.5))
                                    .text_color(p.tertiary())
                                    .child(q.heading(switching).label(zh)),
                            )
                            .children(
                                q.preview()
                                    .map(|line| div().truncate().child(line.to_owned())),
                            ),
                    )
                    .child(
                        div()
                            .id(("agents-quote-remove", n))
                            .deck_help(if zh { "移除引用" } else { "Remove quote" })
                            .size(px(16.))
                            .rounded(px(4.))
                            .flex()
                            .items_center()
                            .justify_center()
                            .hover(move |s| s.bg(p.hover))
                            .child(crate::chrome::toolbar::sized_glyph(
                                "close-pane",
                                p.tertiary(),
                                false,
                                14.,
                            ))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                if let Some(d) = v.composer.draft_mut() {
                                    d.quotes.retain(|q| q.id != id);
                                    cx.notify();
                                }
                            })),
                    ),
            );
        }
        (height + 2., Some(cards.into_any_element()))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn outgoing_prompt(&self) -> Option<String> {
        self.composer.draft().map(Draft::outgoing)
    }
}

pub(super) struct Draft {
    side: side::Questions,
    outbox: outbox::Outbox,
    pub(super) dismissed_goal: Option<(Option<String>, String)>,
    quotes: Vec<Quote>,
    chips: Vec<chips::Chip>,
    chip_scroll: ScrollHandle,
    pub text: String,
    pub line: settings_line::Line,
    pub secret: bool,
    history: Vec<String>,
    browsing: Option<(usize, String)>,
    pub(super) pending: bool,
    pub(super) failure: Option<Failure>,
}
impl Default for Draft {
    fn default() -> Self {
        let mut line = settings_line::Line::default();
        line.enable_prompt();
        Self {
            text: String::new(),
            line,
            secret: false,
            side: Default::default(),
            outbox: Default::default(),
            dismissed_goal: None,
            quotes: vec![],
            chips: Vec::new(),
            chip_scroll: Default::default(),
            history: vec![],
            browsing: None,
            pending: false,
            failure: None,
        }
    }
}
impl Draft {
    pub(super) fn filter() -> Self {
        Self {
            line: Default::default(),
            ..Default::default()
        }
    }
    fn edited(&mut self) {
        self.browsing = None;
        self.failure = None;
    }
    fn history(&mut self, up: bool) -> bool {
        if self.history.is_empty() {
            return false;
        }
        let next = match self.browsing.take() {
            None if up => Some((self.history.len() - 1, self.text.clone())),
            None => return false,
            Some((0, stash)) if up => {
                self.browsing = Some((0, stash));
                return false;
            }
            Some((i, stash)) if up => Some((i - 1, stash)),
            Some((i, stash)) if i + 1 < self.history.len() => Some((i + 1, stash)),
            Some((_, stash)) => {
                self.text = stash;
                None
            }
        };
        if let Some((i, _)) = &next {
            self.text.clone_from(&self.history[*i]);
        }
        self.browsing = next;
        self.line.start_edit(&self.text);
        self.line.focus(&self.text, false);
        self.failure = None;
        true
    }
    fn complete(&mut self, result: Result<(), Failure>, sent: Option<String>) {
        self.pending = false;
        self.failure = result.err();
        if self.failure.is_none() {
            if let Some(text) = sent {
                if !text.trim().is_empty() && self.history.last() != Some(&text) {
                    self.history.push(text.clone());
                    let excess = self.history.len().saturating_sub(Self::HISTORY_LIMIT);
                    if excess > 0 {
                        self.history.drain(..excess);
                        if let Some((i, _)) = &mut self.browsing {
                            *i = i.saturating_sub(excess);
                        }
                    }
                }
                if self.text == text && self.outbox.inflight.is_none()
                    && self.line.composition_id().is_none()
                {
                    self.text.clear();
                    self.line.start_edit("");
                    self.browsing = None;
                }
            }
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PromptButton {
    Send,
    Steer,
    Handoff(&'static str),
    Stop,
}

impl PromptButton {
    // Stop has its own slot. Only an active hosted turn accepts live steering.
    fn primary(
        working: bool,
        hosted: bool,
        sendable: bool,
        handoff: Option<&'static str>,
    ) -> Option<Self> {
        if working && handoff.is_none() {
            (hosted && sendable).then_some(Self::Steer)
        } else {
            Some(handoff.map_or(Self::Send, Self::Handoff))
        }
    }

    fn tip(self, zh: bool, shortcut: SendShortcut) -> gpui::SharedString {
        let send = shortcut.key();
        let newline = shortcut.newline();
        match (self, zh) {
            (Self::Send, true) => format!("发送 ({send}) · 换行 ({newline})").into(),
            (Self::Send, false) => format!("Send ({send}) · New line ({newline})").into(),
            (Self::Steer, true) => format!("向当前执行中的轮次追加引导 ({send})").into(),
            (Self::Steer, false) => format!("Steer the current turn ({send})").into(),
            (Self::Stop, true) => "中断当前任务 (Esc)".into(),
            (Self::Stop, false) => "Interrupt the current task (Esc)".into(),
            (Self::Handoff(name), true) => format!("在当前 Tab 切换至 {name} 并发送消息 ({send})").into(),
            (Self::Handoff(name), false) => format!("Switch this tab to {name} and send ({send})").into(),
        }
    }
}

#[derive(Default)]
pub(super) struct Composer {
    active: Option<Destination>,
    #[cfg(windows)]
    drop_target: Option<(Destination, Instant)>,
    drafts: HashMap<Destination, Draft>,
    chip_scale: f32,
    pub(super) plans: plan::Modes,
    pub(super) focused: bool,
    pub(super) cancel_ime: bool,
    pressed: Option<PromptButton>,
    attachments: mentions::Attachments,
    mentions: mentions::Mentions,
    slash: slash::Slash,
    indicator: scroll::Indicator,
    blink: settings_line::CaretTimer,
}
impl Composer {
    // A prompt in flight still owns its attachments until its reply arrives.
    // Never move or drop a quote the receiving pane may already have consumed.
    fn waiting(&self) -> Vec<Destination> {
        let mut keys: Vec<_> = self
            .drafts
            .iter()
            .filter(|(key, d)| {
                Some(*key) != self.active.as_ref() && !d.pending && !d.quotes.is_empty()
            })
            .map(|(key, _)| key.clone())
            .collect();
        keys.sort_by_key(|key| (key.key.host, key.key.pane, self.drafts[key].quotes[0].id));
        keys
    }
    fn take_waiting(&mut self, bring: bool) {
        let Some(dest) = self.active.clone() else {
            return;
        };
        if self.drafts[&dest].pending {
            return;
        }
        for key in self.waiting() {
            let quotes = std::mem::take(&mut self.drafts.get_mut(&key).unwrap().quotes);
            if !bring {
                continue;
            }
            let draft = self.drafts.get_mut(&dest).unwrap();
            for mut q in quotes {
                if draft.quotes.iter().any(|v| v.text == q.text) {
                    continue;
                }
                q.destination = dest.key;
                draft.quotes.push(q);
            }
        }
    }
}

impl Agents {
    fn waiting_strip(&self, p: Palette, cx: &mut Context<Self>) -> Option<gpui::AnyElement> {
        let composer = &self.composer;
        if composer.draft()?.pending {
            return None;
        }
        let keys = composer.waiting();
        if keys.is_empty() {
            return None;
        }
        let zh = self.language.is_chinese();
        let mut titles = vec![];
        let mut count = 0;
        for key in &keys {
            for q in &composer.drafts[key].quotes {
                let title = match q.title.as_str() {
                    "" if zh => "另一个会话".to_owned(),
                    "" => "Another conversation".to_owned(),
                    t if zh => format!("「{t}」"),
                    t => format!("“{t}”"),
                };
                if !titles.contains(&title) {
                    titles.push(title);
                }
                count += 1;
            }
        }
        let first = &titles[0];
        let from = match (titles.len(), zh) {
            (1, _) => first.to_owned(),
            (n, true) => format!("{first} 等 {n} 个会话"),
            (n, false) => format!("{first} and {} more", n - 1),
        };
        let label = if zh {
            format!("{from}有 {count} 条未发送的引用")
        } else {
            format!(
                "{count} unsent {} from {from}",
                if count == 1 { "quote" } else { "quotes" }
            )
        };
        let accent = rgb(if self.theme.dark { 0x60a5fa } else { 0x2563eb });
        Some(
            div()
                .h(px(20.))
                .flex_shrink_0()
                .flex()
                .items_center()
                .gap(px(8.))
                .px(px(12.))
                .text_size(px(11.))
                .text_color(p.muted)
                .child(
                    div()
                        .text_size(px(16.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child("“"),
                )
                .child(div().flex_1().min_w_0().truncate().child(label))
                .child(
                    div()
                        .id("agents-bring-quotes")
                        .flex_shrink_0()
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(accent)
                        .child(if zh { "引用到这里" } else { "Bring here" })
                        .on_click(cx.listener(|v, _, w, cx| {
                            v.composer.take_waiting(true);
                            v.drawer.blur();
                            v.inspector.blur();
                            v.focus.focus(w);
                            v.composer.focused = true;
                            if let Some(d) = v.composer.draft() {
                                d.line.restart_blink();
                            }
                            cx.notify();
                        })),
                )
                .child(
                    div()
                        .id("agents-discard-quotes")
                        .size(px(16.))
                        .flex_shrink_0()
                        .rounded(px(4.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .hover(move |s| s.bg(p.hover))
                        .child(crate::chrome::toolbar::sized_glyph(
                            "close-pane",
                            p.muted,
                            false,
                            14.,
                        ))
                        .on_click(cx.listener(|v, _, _, cx| {
                            v.composer.take_waiting(false);
                            cx.notify();
                        })),
                )
                .into_any_element(),
        )
    }
}

impl Composer {
    pub(super) fn draft(&self) -> Option<&Draft> {
        self.drafts.get(self.active.as_ref()?)
    }
    pub(super) fn draft_mut(&mut self) -> Option<&mut Draft> {
        self.drafts.get_mut(self.active.as_ref()?)
    }
    fn editor(&mut self) -> Option<&mut Draft> {
        if self.focused {
            self.draft_mut()
        } else {
            None
        }
    }
    pub(super) fn blur(&mut self) {
        if let Some(d) = self.editor() {
            let marked = d.line.composition_id().is_some();
            d.line.blur();
            self.cancel_ime |= marked;
        }
        self.pressed = None;
        self.focused = false;
        self.indicator = Default::default();
        self.blink.stop();
    }
    pub(super) fn bind(&mut self, key: Option<Key>, pane: Option<&TerminalPane>) -> bool {
        let id = key
            .zip(pane.and_then(TerminalPane::agent))
            .map(|(key, agent)| Destination {
                key,
                agent: Some(agent),
            });
        self.set_destination(id)
    }
    pub(super) fn switch_draft(&self) -> Option<String> {
        let d = self.draft()?;
        (!d.pending && d.line.composition_id().is_none()).then(|| d.outgoing())
    }
    pub(super) fn handoff_prompt(&self) -> Option<HandoffPrompt> {
        let d = self.draft()?;
        (!d.pending && d.line.composition_id().is_none()).then(|| HandoffPrompt {
            prompt: d.compose_prompt(true),
            text: d.text.clone(),
            quotes: d.quotes.iter().map(|q| q.id).collect(),
            chips: d.chips.iter().map(|c| c.id).collect(),
        })
    }
    pub(super) fn pending_input(&self) -> Option<String> {
        let d = self.draft()?;
        let dest = self.active.as_ref()?;
        if dest.agent.is_some()
            || d.pending
            || d.line.composition_id().is_some()
            || (!d.chips.is_empty() && !d.has_content(dest.key.host.is_none()))
        {
            return None;
        }
        Some(d.outgoing())
    }
    pub(super) fn finish_handoff(
        &mut self,
        key: Key,
        agent: Agent,
        result: Result<(), Failure>,
        sent: Option<HandoffPrompt>,
    ) -> Option<Draft> {
        let dest = Destination {
            key,
            agent: Some(agent),
        };
        let d = self.drafts.get_mut(&dest)?;
        d.pending = false;
        if let Err(f) = result {
            d.failure = Some(f);
            return None;
        }
        if let Some(sent) = sent {
            d.chips.retain(|c| !sent.chips.contains(&c.id));
            d.quotes.retain(|q| !sent.quotes.contains(&q.id));
            d.complete(Ok(()), Some(sent.text));
        }
        for quote in &mut d.quotes {
            if quote.source == key {
                quote.attribution.earlier = true;
            }
        }
        d.side = Default::default();
        d.dismissed_goal = None;
        d.failure = None;
        d.line.blur();
        self.drafts.remove(&dest)
    }
    pub(super) fn adopt_handoff(&mut self, mut previous: Draft) {
        if let Some(dest) = &self.active {
            for quote in &mut previous.quotes {
                quote.destination = dest.key;
            }
        }
        let Some(d) = self.draft_mut() else { return };
        if d.text.is_empty() && d.quotes.is_empty() && d.chips.is_empty()
            && d.browsing.is_none() && !d.pending && d.line.composition_id().is_none()
            && d.held_text().is_none()
        {
            // An empty composer may already own a queue and sent prompts.
            // Transfer the editing state only, keeping those destination records.
            d.text = previous.text;
            d.line = previous.line;
            d.quotes = previous.quotes;
            d.chips = previous.chips;
            d.chip_scroll = previous.chip_scroll;
            if d.history.is_empty() {
                d.history = previous.history;
                d.browsing = previous.browsing;
                return;
            }
        }
        d.prepend_history(previous.history);
    }
    pub(super) fn set_busy(&mut self, key: Key, busy: bool) {
        if let Some(d) = self.drafts.get_mut(&Destination { key, agent: None }) {
            d.pending = busy;
        }
    }
    pub(super) fn forget(&mut self, key: Key) {
        let id = Destination { key, agent: None };
        if self.active.as_ref() == Some(&id) {
            self.blur();
            self.active = None;
        }
        self.drafts.remove(&id);
    }
    pub(super) fn move_pending(&mut self, from: Key, to: Key) {
        self.blur();
        if let Some(d) = self.drafts.remove(&Destination {
            key: from,
            agent: None,
        }) {
            self.drafts.insert(
                Destination {
                    key: to,
                    agent: None,
                },
                d,
            );
        }
    }
    pub(super) fn bind_pending(&mut self, key: Key) -> bool {
        self.set_destination(Some(Destination { key, agent: None }))
    }
    fn set_destination(&mut self, id: Option<Destination>) -> bool {
        if self.active == id
            && id
                .as_ref()
                .is_none_or(|dest| self.drafts.contains_key(dest))
        {
            return false;
        }
        self.blur();
        if let Some(d) = self.draft_mut() {
            let cancel = d.side.blur();
            self.cancel_ime |= cancel;
        }
        if let Some(dest) = &id {
            self.drafts.entry(dest.clone()).or_default();
        }
        #[cfg(windows)]
        {
            self.drop_target = None;
        }
        self.active = id;
        self.attachments = Default::default();
        self.mentions.dismiss();
        self.slash.dismiss();
        true
    }
    pub(super) fn drag(&mut self, e: &MouseMoveEvent, cx: &mut Context<Agents>) -> bool {
        self.indicator.drag(e, cx)
            || self.editor().is_some_and(|d| d.line.drag(&d.text, e))
    }
    pub(super) fn release(&mut self, cx: &mut Context<Agents>) {
        if self.indicator.release(cx) {
            cx.notify();
        }
        if let Some(d) = self.draft_mut() {
            d.line.release();
        }
    }
    pub(super) fn activate(&mut self, active: bool) {
        if !active {
            self.pressed = None;
            self.attachments = Default::default();
            self.indicator = Default::default();
        }
        if let Some(d) = self.editor() {
            if active {
                d.line.restart_blink();
            } else {
                d.line.blur();
            }
        }
    }
}

impl Agents {
    // Track a primary press across frames explicitly. The send button loses
    // its listeners while sending and must not inherit a prior active style.
    fn prompt_button(
        &self,
        button: PromptButton,
        enabled: bool,
        bg: Hsla,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let pressed = self.composer.pressed == Some(button);
        let tip = button.tip(self.language.is_chinese(), self.send_shortcut);
        div()
            .id(match button {
                PromptButton::Send => "agents-send",
                PromptButton::Steer => "agents-steer",
                PromptButton::Handoff(_) => "agents-handoff-send",
                PromptButton::Stop => "agents-stop",
            })
            .deck_help(tip.clone())
            .flex_shrink_0()
            .size(px(32.))
            .rounded_full()
            .bg(bg)
            .flex()
            .items_center()
            .justify_center()
            .when(enabled, |s| {
                s.hover(move |s| s.bg(bg.opacity(if pressed { 0.68 } else { 0.88 })))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    v.composer.pressed = enabled.then_some(button);
                    cx.notify();
                }),
            )
            .on_mouse_up(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    if v.composer.pressed.take() == Some(button) && enabled {
                        v.act(button == PromptButton::Stop, cx);
                    }
                    cx.notify();
                }),
            )
            .on_mouse_up_out(
                MouseButton::Left,
                cx.listener(move |v, _, _, cx| {
                    if v.composer.pressed == Some(button) {
                        v.composer.pressed = None;
                        cx.notify();
                    }
                }),
            )
    }
    pub(super) fn act(&mut self, stop: bool, cx: &mut Context<Self>) {
        self.dispatch(stop, false, cx)
    }
    pub(super) fn resume_goal(&mut self, cx: &mut Context<Self>) {
        if self.thread.goal.paused().is_some()
            && !self.thread.snapshot.gated
            && !self.thread.side_panel
        {
            self.dispatch(false, true, cx)
        }
    }
    fn dispatch(&mut self, stop: bool, resume: bool, cx: &mut Context<Self>) {
        self.composer.pressed = None;
        if self.thread.terminal_blocked() || (!stop && self.switching_permission()) {
            return;
        }
        let Some(dest) = self.composer.active.clone() else {
            return;
        };
        if !stop
            && !resume
            && dest.key.host.is_some()
            && self
                .composer
                .draft()
                .is_some_and(Draft::has_local_attachments)
        {
            self.local_attachment_notice(cx);
            return;
        }
        let Some(agent) = dest.agent.clone() else {
            if !stop && !resume && self.selection == Some(dest.key) {
                self.start_pending(cx);
            }
            return;
        };
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if d.pending || d.side.writing() || d.line.composition_id().is_some() {
            return;
        }
        if !stop && d.held_text().is_some() {
            return;
        }
        if !stop && !resume && !d.has_content(dest.key.host.is_none()) {
            return;
        }
        if !stop && !resume && self.pending.switches.staged.is_some() {
            self.send_handoff(false, cx);
            return;
        }
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        if stop && !self.thread.snapshot.working && pane.activity_phase() != Some(Phase::Working) {
            return;
        }
        if self.selection != Some(dest.key)
            || pane.agent().as_ref() != Some(&agent)
            || !pane.accepts_input()
        {
            d.failure = Some(Failure::Changed);
            cx.notify();
            return;
        }
        let epoch = pane.input_epoch();
        // Resuming is independent of the draft, including its quotes and files.
        let prompt = (!stop && !resume).then(|| d.text.clone());
        let input = if resume {
            Some(crate::terminal::agent_prompt::commands::resume_goal(&agent.program).to_string())
        } else {
            (!stop).then(|| d.outgoing())
        };
        let sent_chips: Vec<_> = d.chips.iter().map(|c| c.id).collect();
        let images = if stop || resume {
            Default::default()
        } else {
            d.images()
        };
        let sent_quotes: Vec<_> = d.quotes.iter().map(|q| q.id).collect();
        let remote_side = pane.side_route(&agent).is_some();
        let side = input.as_deref().and_then(|text| {
            use crate::terminal::agent_prompt::side;
            if self.hosted_target().is_some() { return None; }
            if remote_side || (side::server::recognized(&agent.program)
                && crate::terminal::agent_prompt::commands::cli(&agent.program) != "claude") {
                side::asked(text)
            } else {
                side::question(&agent.program, text)
            }
        }).map(str::to_owned);
        let waiting = if resume {
            self.thread.goal.paused()
        } else {
            input.as_deref()
        }
        .map(str::to_owned);
        if waiting
            .as_deref()
            .is_some_and(|s| self.wait_for_model(dest.key, epoch, s, side.is_some(), resume, cx))
        {
            if !resume && side.is_none() {
                if let Some(text) = input.as_deref() {
                    self.note_prompt(text, true);
                }
            }
            return;
        }
        let provisional = if !resume && side.is_none() {
            input
                .as_deref()
                .and_then(|text| self.note_prompt(text, false))
        } else {
            None
        };
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        d.pending = true;
        d.failure = None;
        cx.notify();
        let mut target = self.hosted_target();
        if !stop {
            if let Some(t) = &mut target {
                t.images = images.paths.clone();
            }
        }
        let worker = crate::remote::runtime().spawn_blocking(move || {
            if resume
                && matches!(
                    crate::terminal::agent_prompt::commands::cli(&agent.program),
                    "codex" | "traex" | "claude" | "agy"
                )
                && !pane.empty_agent_box(&agent)
            {
                return Err(Failure::Gate);
            }
            if !stop && !images.prepare(target.is_some()) {
                return Err(Failure::Attachment);
            }
            pane.agent_action(
                &agent,
                epoch,
                input.as_deref().map(str::trim),
                target.as_ref(),
            )
        });
        cx.spawn(async move |weak, cx| {
            let result = worker.await.unwrap_or(Err(Failure::Unconfirmed));
            let _ = weak.update(cx, |v, cx| {
                if let Some(d) = v.composer.drafts.get_mut(&dest) {
                    if result.is_ok() && prompt.is_some() {
                        if let Some(q) = side {
                            let local_claude = dest.key.host.is_none() && dest.agent.as_ref().is_some_and(|a|
                                crate::terminal::agent_prompt::commands::cli(&a.program) == "claude");
                            d.side.submitted(q, remote_side, local_claude)
                        }
                        d.quotes.retain(|q| !sent_quotes.contains(&q.id));
                        d.chips.retain(|c| !sent_chips.contains(&c.id));
                    }
                    d.sent_result(result, prompt, provisional);
                }
                if v.composer.active.as_ref() == Some(&dest) {
                    if result.is_err() {
                        v.refresh_prompts(None);
                    }
                    v.thread.loaded = None;
                    v.read_current(cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }
    pub(super) fn prompt_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let k = &e.keystroke;
        let key = k.key.as_str();
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let Some(d) = self.composer.draft() else {
            return false;
        };
        if self.pending_tab().is_some() && d.pending {
            return false;
        }
        if k.modifiers.control && key == "l" {
            self.drawer.blur();
            self.inspector.blur();
            d.line.restart_blink();
            self.composer.focused = true;
            cx.notify();
            cx.stop_propagation();
            return true;
        }
        if !self.composer.focused {
            return false;
        }
        if d.line.composition_id().is_some() {
            // Candidate selection is delivered via the platform input handler.
            // Never let a synthetic Return insert a newline into marked text.
            if matches!(key, "enter" | "up" | "down" | "escape") {
                cx.stop_propagation();
            }
            return true;
        }
        // Completion and history share the same arrow boundary. Inside a
        // multiline draft the editor moves vertically, even with @ results.
        let arrow = matches!(key, "up" | "down");
        let navigate = arrow
            && !k.modifiers.shift
            && !k.modifiers.control
            && !k.modifiers.alt
            && !k.modifiers.platform
            && d.line.at_prompt_edge(&d.text, key == "up");
        // A single held Escape must not cascade from a popup to cancelling
        // the switch and then interrupting the running agent.
        if key == "escape" && e.is_held {
            cx.stop_propagation();
            return true;
        }
        if completion_key(e) && (!arrow || navigate)
            && (self.slash_key(e, cx) || self.mention_key(e, cx))
            || (key == "escape" && self.cancel_handoff(None, cx))
            || (key == "v"
                && k.modifiers.control
                && !k.modifiers.shift
                && !k.modifiers.alt
                && self.paste_attachments(cx))
        {
            cx.stop_propagation();
            return true;
        }
        let Some(d) = self.composer.editor() else {
            return false;
        };
        match key {
            "enter" => match self.send_shortcut.action(k.modifiers, false) {
                ReturnAction::Newline => {
                    d.line.commit(&mut d.text, None, "\n", false);
                    d.edited();
                }
                ReturnAction::Submit if !e.is_held => self.act(false, cx),
                ReturnAction::Pass => return false,
                _ => {}
            },
            "escape" => {
                self.pending.cancel_check();
                if self
                    .current()
                    .is_some_and(|r| r.phase == Some(Phase::Working))
                {
                    self.act(true, cx);
                } else {
                    self.composer.blur();
                }
            }
            "down" | "up" if navigate && d.history(key == "up") => {}
            _ => match d.line.key(&mut d.text, k, false, cx) {
                Some(true) => d.edited(),
                Some(false) => (),
                None => return !k.modifiers.control,
            },
        }
        cx.notify();
        cx.stop_propagation();
        true
    }
}

impl Agents {
    // Popovers and inline title fields occlude the root hitbox. Only the
    // editor that accepted mouse-down may extend its selection in capture.
    pub(super) fn track_editor_selection(
        &mut self,
        point: Point<Pixels>,
        released: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some(d) = self.text_editor().filter(|d| d.line.dragging()) else {
            return false;
        };
        // WM_LBUTTONUP can arrive without a move at its final position.
        if d.line.drag_to(&d.text, point) {
            cx.notify();
        }
        if released {
            d.line.release();
        }
        true
    }

    pub(super) fn cancel_editor_selection(&mut self) {
        if let Some(d) = self.text_editor() {
            d.line.release();
        }
    }

    // Run before installing the overlay so the previous editor is still
    // reachable. Keep the draft and its selection ready for dismissal.
    pub(super) fn cover_editor(&mut self) {
        self.lights.reset();
        self.cancel_editor_selection();
        if self.text_editor().is_some_and(|d| d.line.discard_preedit()) {
            self.composer.cancel_ime = true;
        }
    }

    // Focus can move between a marked update and its result without
    // rendering a frame. Never commit the old result into the new editor.
    #[cfg(windows)]
    pub(super) fn cancel_replaced_preedit(&mut self, w: &Window, cx: &mut Context<Self>) -> bool {
        use crate::terminal::ime::{self, Owner};
        let requested = std::mem::take(&mut self.composer.cancel_ime);
        let stale = match ime::owner(w) {
            Some(Owner::Field(id)) => {
                if self.text_editor().and_then(|d| d.line.composition_id()) == Some(id) {
                    return false;
                }
                true
            }
            Some(Owner::Terminal(_)) => true,
            None => false,
        };
        if stale || requested {
            ime::cancel(w, cx);
        }
        stale
    }

    // Checking the IME on each key must not copy the whole draft to UTF-16.
    pub(super) fn composing(&mut self) -> bool {
        self.text_editor()
            .is_some_and(|d| d.line.composition_id().is_some())
    }
    fn text_editor(&mut self) -> Option<&mut Draft> {
        if self.link_menu.is_some() || self.side.menu_open() || self.thread.child.open() || self.gallery.showing() {
            return None;
        }
        if self.folder_sheet_visible() {
            return self.pending.edit.as_mut();
        }
        if self.permission_menu_open() || self.composer.attachments.menu {
            return None;
        }
        if self.side.filter_editor().is_some() {
            return self.side.filter_editor_mut();
        }
        if self.header.edit.is_some() {
            return self.header.edit.as_mut();
        }
        if self.pending.picker.as_ref().is_some_and(|m| m.close.is_none()) {
            return self.pending.picker.as_mut().map(|view| &mut view.field);
        }
        if self.search.is_some() {
            return self.search.as_mut().map(|search| &mut search.field);
        }
        if self.inspector.editing {
            return Some(self.inspector.input_mut());
        }
        if self.drawer.editing {
            return Some(&mut self.drawer.command);
        }
        if self.follow_editor().is_some() {
            self.follow_editor_mut()
        } else {
            let request = self.thread.request();
            self.selection
                .and_then(|key| self.forms.get_mut(&key))
                .and_then(|form| form.editor_for(request))
                .or_else(|| self.composer.editor())
        }
    }
}
impl EntityInputHandler for Agents {
    fn text_for_range(
        &mut self,
        r: Range<usize>,
        adjust: &mut Option<Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        let d = self.text_editor()?;
        Some(d.line.substring(&d.text, r, adjust))
    }
    fn selected_text_range(
        &mut self,
        _: bool,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<UTF16Selection> {
        let d = self.text_editor()?;
        Some(d.line.platform_selection(&d.text))
    }
    fn marked_text_range(&self, _w: &mut Window, _: &mut Context<Self>) -> Option<Range<usize>> {
        if self.link_menu.is_some() || self.side.menu_open() {
            return None;
        }
        #[cfg(windows)]
        if crate::terminal::ime::ended(_w) {
            return None;
        }
        let d = if self.thread.child.open() || self.gallery.showing() {
            return None;
        } else if self.folder_sheet_visible() {
            self.pending.edit.as_ref()?
        } else if self.permission_menu_open() || self.composer.attachments.menu {
            return None;
        } else if let Some(filter) = self.side.filter_editor() {
            filter
        } else if let Some(title) = &self.header.edit {
            title
        } else if let Some(view) = self.pending.picker.as_ref().filter(|m| m.close.is_none()) {
            &view.field
        } else if let Some(search) = &self.search {
            &search.field
        } else if self.inspector.editing {
            self.inspector.input()
        } else if self.drawer.editing {
            &self.drawer.command
        } else if let Some(d) = self.follow_editor() {
            d
        } else if let Some(d) = self.question_editor() {
            d
        } else if self.composer.focused {
            self.composer.draft()?
        } else {
            return None;
        };
        d.line.marked(&d.text)
    }
    fn unmark_text(&mut self, _w: &mut Window, cx: &mut Context<Self>) {
        #[cfg(windows)]
        crate::terminal::ime::disarm(_w);
        if let Some(d) = self.text_editor() {
            d.line.blur();
            cx.notify();
        }
    }
    fn replace_text_in_range(
        &mut self,
        range: Option<Range<usize>>,
        text: &str,
        _w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        {
            if self.cancel_replaced_preedit(_w, cx) {
                return;
            }
            crate::terminal::ime::disarm(_w);
        }
        if self.link_menu_text(text, _w, cx) || self.sidebar_menu_text(text, _w, cx) {
            return;
        }
        // Windows can send a direct commit or replacement without key-down.
        if !text.is_empty() || range.is_some() {
            self.lights.interrupt_for_input(_w);
        }
        let Some(d) = self.text_editor() else {
            return;
        };
        if text.is_empty() && range.is_none() {
            d.line.blur();
        } else {
            d.line.commit(&mut d.text, range, text, d.secret);
            d.edited();
        }
        cx.notify();
    }
    fn replace_and_mark_text_in_range(
        &mut self,
        r: Option<Range<usize>>,
        text: &str,
        sel: Option<Range<usize>>,
        _w: &mut Window,
        cx: &mut Context<Self>,
    ) {
        #[cfg(windows)]
        if self.cancel_replaced_preedit(_w, cx) {
            return;
        }
        if !text.is_empty() {
            self.lights.interrupt_for_input(_w);
        }
        let Some(d) = self.text_editor() else {
            return;
        };
        #[cfg(windows)]
        if text.is_empty() {
            crate::terminal::ime::disarm(_w);
        } else {
            crate::terminal::ime::watch_end(_w, cx);
        }
        d.line.mark(&d.text, r, text, sel);
        #[cfg(windows)]
        if let Some(id) = d.line.composition_id() {
            crate::terminal::ime::bind_owner(_w, crate::terminal::ime::Owner::Field(id));
        }
        cx.notify();
    }
    fn bounds_for_range(
        &mut self,
        r: Range<usize>,
        b: Bounds<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        let d = self.text_editor()?;
        d.line.platform_bounds(&d.text, r).or(Some(b))
    }
    fn character_index_for_point(
        &mut self,
        p: Point<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<usize> {
        let d = self.text_editor()?;
        d.line.platform_hit(&d.text, p)
    }
}

fn failure_text(f: Failure, zh: bool) -> &'static str {
    let pair = match f {
        Failure::Changed => (
            "Check the active agent in the terminal before sending.",
            "终端状态已变化，请核对当前 Agent 后再发送。",
        ),
        Failure::Gate => (
            "Answer the pending request in the terminal first.",
            "请先在终端中处理待确认的请求。",
        ),
        Failure::TooLong => (
            "Keep the message within 32,000 characters.",
            "消息长度不能超过 32,000 个字符。",
        ),
        Failure::Unconfirmed => (
            "Delivery unconfirmed. Check the terminal before retrying.",
            "未确认送达，请先检查终端，避免重复发送。",
        ),
        Failure::Handoff => (
            "Could not switch agents. Check the terminal and server.",
            "未能切换 Agent，请检查终端和服务端。",
        ),
        Failure::Attachment => (
            "Unable to prepare attachments. Check the files.",
            "无法准备附件，请检查文件。",
        ),
        Failure::UnsafePaste => (
            "This terminal cannot safely paste multiple lines.",
            "当前终端无法安全粘贴多行文本。",
        ),
    };
    if zh {
        pair.1
    } else {
        pair.0
    }
}

// Reserve the insets, Add, the spacer gaps, and each primary action with its gap.
// Shorten the model first. Usage and permissions keep their icons and help.
fn compact_controls(width: f32, hosted: bool, steering: bool) -> (bool, bool) {
    let actions = if steering { 2. } else { 1. };
    let available = width - 18. - 28. - 16. - 40. * actions;
    // Keep the model and effort readable after the other labels collapse.
    // Only the narrowest form drops the quota dot and effort together.
    let (symbols, words) = if hosted { (338., 585.) } else { (225., 422.) };
    (available < symbols, available < words)
}

fn arrow(button: PromptButton, color: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at = |x: f32, y: f32| b.center() + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.8));
            match button {
                PromptButton::Steer => {
                    path.move_to(at(-5., 6.));
                    path.line_to(at(-5., 1.));
                    path.curve_to(at(-2., -2.), at(-5., -2.));
                    path.line_to(at(5.5, -2.));
                    path.move_to(at(1.5, -6.));
                    path.line_to(at(5.5, -2.));
                    path.line_to(at(1.5, 2.));
                }
                PromptButton::Handoff(_) => {
                    for side in [-1., 1.] {
                        let pt = |x: f32, y: f32| at(x * side, y * side);
                        path.move_to(pt(-5.5, -1.));
                        path.arc_to(gpui::point(px(5.6), px(5.6)), px(0.), false, true, pt(5., -2.5));
                        path.move_to(pt(1., -2.5));
                        path.line_to(pt(5.5, -2.5));
                        path.line_to(pt(5.5, -7.));
                    }
                }
                PromptButton::Send => {
                    path.move_to(at(-5.5, -0.5));
                    path.line_to(at(0., -6.));
                    path.line_to(at(5.5, -0.5));
                    path.move_to(at(0., -6.));
                    path.line_to(at(0., 6.5));
                }
                PromptButton::Stop => return,
            }
            if let Ok(path) = path.build() {
                w.paint_path(path, color);
            }
        },
    )
    .size(px(16.))
}

impl Agents {
    fn completion_list(
        &self,
        width: f32,
        list: impl IntoElement,
        p: Palette,
        w: &mut Window,
        cx: &Context<Self>,
    ) -> gpui::AnyElement {
        let animate = self.motion != Motion::Off && !crate::config::reduce_motion();
        completion_panel(width, p)
            .relative()
            .child(list)
            .children(self.composer.indicator.render(p, animate, w, cx))
            .into_any_element()
    }

    pub(super) fn compose(
        &mut self,
        width: f32,
        right: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        #[cfg(windows)]
        self.cancel_replaced_preedit(w, cx);
        self.refresh_mentions(cx);
        self.refresh_slash(cx);
        self.sync_chip_scale(w.scale_factor(), cx);
        let editing = self.composer.focused;
        let next = if editing && w.is_window_active() {
            self.composer.draft().and_then(|d| d.line.caret_phase().1)
        } else {
            None
        };
        self.composer.blink.schedule(next, cx);
        let Some(dest) = &self.composer.active else {
            return (0., None);
        };
        let d = self.composer.draft().unwrap();
        // Keep the recoverable draft intact until the launch is acknowledged.
        // Its outgoing contents already appear in the conversation.
        let launching = (dest.agent.is_none() && d.pending).then(|| Draft {
            pending: true,
            ..Default::default()
        });
        let d = launching.as_ref().unwrap_or(d);
        let dark = self.theme.dark;
        let zh = self.language.is_chinese();
        let color = |light, night| Hsla::from(rgb(if dark { night } else { light }));
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = color(0x8b92a0, 0x6b7280);
        theme.accent_solid = color(0x2563eb, 0x60a5fa);
        let working = self.thread.snapshot.working
            || self
                .current()
                .is_some_and(|r| r.phase == Some(Phase::Working));
        let hosted = self.thread.snapshot.hosted.is_some();
        let switching = self.handoff_tab();
        let handoff = switching
            .filter(|_| !self.thread.transcript_read || !self.thread.messages.is_empty())
            .map(|tab| tab.name());
        let sendable = !d.pending
            && !d.side.writing()
            && !self.switching_permission()
            && !self.thread.terminal_blocked()
            && (d.has_content(dest.key.host.is_none())
                || (dest.key.host.is_some() && d.has_local_attachments()))
            && d.line.composition_id().is_none()
            && self.pending_tab().is_none_or(|t| t.can_send())
            && (switching.is_none() || (!self.thread.snapshot.gated
                && !self.thread.side_panel
                && !self.current().is_some_and(|r| r.phase == Some(Phase::Blocked))));
        let card_width = column::card_width(
            f32::from(w.viewport_size().width) - width - right,
            self.pending_tab().is_some(),
        );
        let height = f32::from(d.line.prompt_height(&d.text, px(card_width - 30.), w));
        let hint: gpui::SharedString = match (zh, handoff, working, hosted, self.offers_commands()) {
            (true, Some(name), true, _, _) => format!("发送后停止当前回复，在当前 Tab 切换至 {name}，之前的对话记录会保留").into(),
            (false, Some(name), true, _, _) => format!("Sending stops the current reply, switches this tab to {name}, and keeps the conversation history.").into(),
            (true, Some(name), _, _, _) => format!("发送后在当前 Tab 切换至 {name}，之前的对话记录会保留").into(),
            (false, Some(name), _, _, _) => format!("Send to switch this tab to {name} and keep the conversation history.").into(),
            (true, _, true, true, _) => "输入补充指令可实时引导，Esc 中断".into(),
            (false, _, true, true, _) => "Send a follow-up to steer. Esc to interrupt.".into(),
            (true, _, _, _, true) => "随便问点什么。@ 引用文件，/ 使用命令".into(),
            (false, _, _, _, true) => "Ask anything. @ files, / commands".into(),
            (true, _, _, _, false) => "随便问点什么。@ 引用文件".into(),
            (false, _, _, _, false) => "Ask anything. @ files".into(),
        };
        let focus = self.focus.clone();
        let target = cx.entity();
        let field = div()
            .id("agents-draft")
            .relative()
            .map(|d| {
                #[cfg(windows)]
                let d = d.child(
                    self.native_drop
                        .measure(paste_ui::drop_target::Area::Editor(dest.key.pane)),
                );
                d
            })
            .w_full()
            .h(px(height))
            .cursor_text()
            .px(px(14.))
            .py(px(3.))
            .child(d.line.multiline(&d.text, hint, editing, false, theme))
            .when(editing, |el| {
                el.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |b, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(b, target), cx);
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, w, cx| {
                    v.inspector.blur();
                    v.drawer.blur();
                    v.pending.end_edit();
                    v.focus.focus(w);
                    if v.composer
                        .active
                        .as_ref()
                        .is_some_and(|dest| dest.agent.is_none())
                        && v.composer.draft().is_some_and(|d| d.pending)
                    {
                        return;
                    }
                    v.composer.focused = true;
                    if let Some(d) = v.composer.editor() {
                        d.line.down(&d.text, e);
                    }
                    cx.notify();
                }),
            )
            .on_scroll_wheel(cx.listener(|v, e: &ScrollWheelEvent, _, cx| {
                if v.composer
                    .draft()
                    .is_some_and(|d| d.line.scroll_rows(e.delta.pixel_delta(px(42.)).y))
                {
                    cx.notify();
                    cx.stop_propagation();
                }
            }));
        let mut tools = div()
            .h(px(32.))
            .w_full()
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(8.));
        if !(dest.agent.is_none() && d.pending) {
            tools = tools.child(self.add_button(p, cx));
        }
        let name = if let Some(agent) = &dest.agent {
            crate::program::display_name(&agent.program)
                .unwrap_or(&agent.program)
                .to_owned()
        } else {
            self.pending_tab().map_or("", |t| t.name()).to_owned()
        };
        let label = if let Some(notice) = self.permission_notice(zh).or_else(|| self.model_notice(zh)) {
            notice
        } else if let Some(f) = d.failure {
            failure_text(f, zh)
        } else if d.pending {
            if zh {
                "正在发送…"
            } else {
                "Sending…"
            }
        } else {
            ""
        };
        let red = color(0xdc2626, 0xf87171);
        let show_stop = working && switching.is_none();
        let primary = PromptButton::primary(show_stop, hosted, sendable, handoff);
        let (short_model, compact) =
            compact_controls(card_width, hosted, primary == Some(PromptButton::Steer));
        let controls = div()
            .flex()
            .min_w_0()
            .items_center()
            .gap(px(2.))
            .when(switching.is_none(), |s| s.children(self.usage_meter(p, compact)))
            .when(switching.is_none() && !short_model, |s| {
                s.children(self.quota_badge(p, compact))
            })
            .child(self.model_trigger(p, short_model, cx).unwrap_or_else(|| {
                div()
                    .min_w_0()
                    .truncate()
                    .text_size(px(12.5))
                    .text_color(p.muted)
                    .child(name)
                    .into_any_element()
            }))
            .children(self.permission_control(p, compact, cx))
            .children(self.plan_control(p, compact, cx));
        tools = tools
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .text_size(px(12.))
                    .text_color(if d.failure.is_some() { red } else { p.muted })
                    .child(label),
            )
            .child(controls);
        if let Some(button) = primary {
            let bg = if sendable && matches!(button, PromptButton::Handoff(_)) {
                p.accent()
            } else if sendable {
                color(0x141518, 0xf3f4f6)
            } else {
                p.ink.opacity(0.12)
            };
            let ink = if sendable {
                color(0xffffff, 0x0a0a0c)
            } else {
                theme.secondary
            };
            tools = tools.child(
                self.prompt_button(button, sendable, bg, cx)
                    .child(arrow(button, ink)),
            );
        }
        if show_stop {
            tools = tools.child(
                self.prompt_button(
                    PromptButton::Stop,
                    !d.pending && !self.thread.terminal_blocked(),
                    red.opacity(0.9),
                    cx,
                )
                .child(div().size(px(9.)).rounded(px(2.)).bg(rgb(0xffffff))),
            );
        }
        let (quote_height, quotes) = self.quote_tray(&d.quotes, p, cx);
        let (chip_height, chips) = self.chip_row(d, p, w, cx);
        let quote_height = quote_height + chip_height;
        let waiting = self.waiting_strip(p, cx);
        let quote_height = quote_height + if waiting.is_some() { 22. } else { 0. };
        let handoff = self.handoff_divider(card_width, p, cx);
        let handoff_height = if handoff.is_some() { 34. } else { 0. };
        let (approval_height, approval) = self.approval_card(card_width, p, w, cx);
        let (plan_height, plan) = if self.thread.snapshot.steps.is_empty() {
            self.todo_card(card_width, p, w, cx)
        } else {
            self.plan_card(card_width, p, w, cx)
        };
        let (goal_height, goal) = self.goal_card(
            card_width,
            height + quote_height + plan_height + handoff_height + approval_height,
            p,
            w,
            cx,
        );
        let (dialog_height, dialog) = self.dialog_card(
            card_width,
            height + quote_height + plan_height + handoff_height + goal_height,
            p,
            w,
            cx,
        );
        let (questions_height, questions) = self.question_card(
            card_width,
            height + quote_height + plan_height + handoff_height + goal_height,
            p,
            w,
            cx,
        );
        let (side_height, side) = self.side_card(card_width, p, w, cx);
        let pending = d.pending;
        let view_height = f32::from(w.viewport_size().height);
        let card_height = height + quote_height + 54.;
        let mut bottom = 10.;
        let footer;
        if let Some(tab) = self.pending_tab() {
            bottom = self.draft_bottom(view_height, card_height);
            footer = Some(self.draft_footer(tab, card_width, p, w, cx));
        } else {
            footer = self.thread_footer(card_width, p, w, cx);
        }
        let footer_height = if footer.is_some() {
            inspector::context::HEIGHT
        } else {
            0.
        };
        let rows = scroll::capacity(view_height - bottom - footer_height - card_height);
        let list = if self.composer.attachments.menu {
            None
        } else {
            self.composer.slash.list().or_else(|| self.composer.mentions.list())
        };
        self.composer.indicator.sync(list, rows, cx);
        let popup = self
            .slash_popup(card_width, p, w, cx)
            .or_else(|| self.attachment_popup(card_width, width, p, w, cx));
        let headline = self.pending_tab()
            .filter(|_| popup.is_none() && !pending)
            .map(|tab| self.draft_headline(tab, card_width, p, cx));
        let panel = div()
            .id("agents-prompt")
            .absolute()
            .bottom(px(bottom))
            .left(px(width))
            .right(px(right))
            .flex()
            .flex_col()
            .items_center()
            .children(headline)
            .children(goal)
            .children(plan)
            .children(questions)
            .children(approval)
            .children(dialog)
            .children(side)
            .children(handoff)
            .child(
                div()
                    .id("agents-input-card")
                    .relative()
                    .map(|d| {
                        #[cfg(windows)]
                        let d = d.child(
                            self.native_drop
                                .measure(paste_ui::drop_target::Area::Card(dest.key.pane)),
                        );
                        d
                    })
                    .when(self.can_attach(), |s| {
                        s.drag_over::<gpui::ExternalPaths>(move |s, _, _, _| {
                            s.border_color(p.accent()).bg(p.accent().opacity(0.08))
                        })
                        .on_drop(cx.listener(
                            |v, paths: &gpui::ExternalPaths, _, cx| {
                                v.attach_paths(paths.paths(), cx)
                            },
                        ))
                    })
                    // A new conversation floats this card over the content,
                    // whose mouse-down would blur the editor just focused.
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(|v, _, w, cx| {
                            v.focus.focus(w);
                            cx.stop_propagation();
                        }),
                    )
                    .flex()
                    .flex_col()
                    .w(px(card_width))
                    .h(px(card_height))
                    .pt(px(10.))
                    .pb(px(8.))
                    .gap(px(2.))
                    .bg(color(0xffffff, 0x16171a))
                    .rounded(px(16.))
                    .border_1()
                    .border_color(if dark {
                        hsla(0., 0., 1., 0.075)
                    } else {
                        hsla(0., 0., 0., 0.08)
                    })
                    .when(!dark, |s| {
                        s.shadow(vec![gpui::BoxShadow {
                            color: hsla(0., 0., 0., 0.05),
                            offset: gpui::point(px(0.), px(1.)),
                            blur_radius: px(2.),
                            spread_radius: px(0.),
                        }])
                    })
                    .children(waiting)
                    .children(quotes)
                    .children(chips)
                    .child(field)
                    .child(tools)
                    .map(|d| {
                        #[cfg(windows)]
                        let d = d.children(self.attachment_target(p, w));
                        d
                    }),
            )
            .children(footer)
            // Anchor to the input card, independent of goal, approval and
            // question cards. Completion never changes the transcript viewport.
            .when_some(popup, |panel, menu| {
                panel.child(
                    div()
                        .absolute()
                        .left_0()
                        .right_0()
                        .bottom(px(footer_height + card_height + 8.))
                        .flex()
                        .justify_center()
                        .child(menu),
                )
            });
        (
            height
                + quote_height
                + 76.
                + footer_height
                + plan_height
                + goal_height
                + handoff_height
                + approval_height
                + dialog_height
                + side_height
                + questions_height,
            Some(panel.into_any_element()),
        )
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn draft_state(
        &self,
    ) -> Option<(String, bool, bool, Option<Failure>)> {
        self.composer
            .draft()
            .map(|d| (d.text.clone(), self.composer.focused, d.pending, d.failure))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compact_toolbar_reserves_the_second_action_before_hiding_labels() {
        assert_eq!(compact_controls(780., true, true), (false, false));
        assert_eq!(compact_controls(710., true, false), (false, false));
        assert_eq!(compact_controls(710., true, true), (false, true));
        assert_eq!(compact_controls(540., true, false), (false, true));
        assert_eq!(compact_controls(375., true, false), (true, true));
        assert_eq!(compact_controls(375., true, true), (true, true));
        assert_eq!(compact_controls(300., true, true), (true, true));
        assert_eq!(compact_controls(375., false, false), (false, true));
        assert_eq!(compact_controls(300., false, false), (true, true));
    }

    #[test]
    fn primary_action_tracks_the_turn_and_destination() {
        use PromptButton::*;
        let primary = PromptButton::primary;
        for sendable in [false, true] {
            assert_eq!(primary(false, false, sendable, None), Some(Send));
            assert_eq!(primary(false, true, sendable, Some("Claude")), Some(Handoff("Claude")));
            assert_eq!(primary(true, false, sendable, None), None);
            assert_eq!(primary(true, true, sendable, Some("Claude")), Some(Handoff("Claude")));
            assert_eq!(primary(true, false, sendable, Some("Claude")), Some(Handoff("Claude")));
        }
        assert_eq!(primary(true, true, false, None), None);
        assert_eq!(primary(true, true, true, None), Some(Steer));
    }

    #[test]
    fn deck_quotes_deduplicate_and_preserve_blank_lines_and_graphemes() {
        let mut d = Draft::default();
        let (pane, _wire) = TerminalPane::fixture_focus();
        let source = Destination {
            key: Key {
                host: None,
                pane: pane.id,
            },
            agent: pane.agent(),
        };
        d.text = "详述".to_string();
        for _ in 0..2 {
            d.push_quote(
                "  一\n\n二  ",
                "Codex".into(),
                true,
                source.clone(),
                String::new(),
            );
        }
        assert_eq!(
            d.outgoing(),
            "> Quoting part of Codex's reply:\n> 一\n>\n> 二\n\n详述"
        );
        d.push_quote(
            &"e\u{301}".repeat(4001),
            "Codex".into(),
            false,
            source,
            String::new(),
        );
        assert_eq!(d.quotes[1].text, format!("{}\n…", "e\u{301}".repeat(4000)));
    }
    #[test]
    fn handoff_quotes_follow_the_staged_destination_and_acknowledgement() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let origin = Destination {
            key: Key {
                host: None,
                pane: pane.id,
            },
            agent: pane.agent(),
        };
        let mut editor = Composer::default();
        editor.active = Some(origin.clone());
        let mut d = Draft::default();
        d.push_quote(
            "Found the problem",
            "Codex".into(),
            true,
            origin.clone(),
            "Build".into(),
        );
        editor.drafts.insert(origin.clone(), d);
        let here = editor.switch_draft().unwrap();
        let sent = editor.handoff_prompt().unwrap();
        assert_eq!(
            here,
            "> Quoting part of Codex's reply:\n> Found the problem"
        );
        assert!(sent.prompt.contains("from this conversation with Codex, before the agent was switched"));
        assert_eq!(editor.switch_draft().unwrap(), here);
        let agent = origin.agent.unwrap();
        let d = editor
            .finish_handoff(origin.key, agent, Ok(()), Some(sent))
            .unwrap();
        assert!(d.quotes.is_empty());
    }
    #[test]
    fn previous_agent_and_subagent_authors_survive_moves_between_drafts() {
        let dest = |id| Destination {
            key: Key {
                host: None,
                pane: Uuid::from_u128(id),
            },
            agent: None,
        };
        let (a, b) = (dest(1), dest(2));
        let mut src = Draft::default();
        src.push_quote(
            "Earlier",
            Attribution {
                author: "Claude Code".into(),
                agent: "Claude Code".into(),
                earlier: true,
            },
            false,
            a.clone(),
            "Review".into(),
        );
        src.push_quote(
            "Details",
            Attribution {
                author: "Helper".into(),
                agent: "Codex".into(),
                earlier: false,
            },
            true,
            a.clone(),
            "Review".into(),
        );
        let mut editor = Composer::default();
        editor.drafts.insert(a.clone(), src);
        editor.drafts.insert(b.clone(), Draft::default());
        editor.active = Some(b);
        editor.take_waiting(true);
        let moved = editor.handoff_prompt().unwrap().prompt;
        assert!(moved.contains("Claude Code's reply (from this conversation with Claude Code, before the agent was switched)"));
        assert!(moved.contains("Helper's reply (from another conversation “Review” with Codex)"));
        editor.active = Some(a);
        editor.take_waiting(true);
        let restored = editor.switch_draft().unwrap();
        assert!(restored.contains("before the agent was switched"));
        assert!(restored.contains("Quoting part of Helper's reply:"));
        assert!(!restored.contains("another conversation"));
    }
    #[test]
    fn moving_quotes_keeps_drafts_and_uses_original_source_after_multiple_moves() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let dest = || Destination {
            key: Key {
                host: None,
                pane: Uuid::new_v4(),
            },
            agent: pane.agent(),
        };
        let (a, b, c) = (dest(), dest(), dest());
        let mut editor = Composer::default();
        for key in [&a, &b, &c] {
            editor.drafts.insert(key.clone(), Draft::default());
        }
        editor.active = Some(a.clone());
        let d = editor.draft_mut().unwrap();
        d.text = "original".into();
        d.push_quote(
            "检查通过",
            "Codex".into(),
            true,
            a.clone(),
            "Launch review".into(),
        );
        d.pending = true;
        editor.active = Some(b.clone());
        editor.take_waiting(true);
        assert!(editor.draft().unwrap().quotes.is_empty());
        editor.drafts.get_mut(&a).unwrap().pending = false;
        editor.take_waiting(true);
        assert_eq!(editor.drafts[&a].text, "original");
        assert!(editor.drafts[&a].quotes.is_empty());
        editor.draft_mut().unwrap().text = "继续".into();
        assert_eq!(editor.draft().unwrap().outgoing(),"> Quoting part of Codex's reply (from another conversation “Launch review” with Codex):\n> 检查通过\n\n继续");
        editor.active = Some(c.clone());
        editor.take_waiting(true);
        assert!(editor.draft().unwrap().outgoing().contains("Launch review"));
        editor.active = Some(a.clone());
        editor.take_waiting(true);
        assert_eq!(
            editor.draft().unwrap().outgoing(),
            "> Quoting part of Codex's reply:\n> 检查通过\n\noriginal"
        );
        editor.active = Some(b.clone());
        editor.draft_mut().unwrap().push_quote(
            "检查通过",
            "Codex".into(),
            false,
            b.clone(),
            "B".into(),
        );
        editor.take_waiting(true);
        assert_eq!(editor.draft().unwrap().quotes.len(), 1);
        editor.active = Some(a);
        editor.take_waiting(false);
        assert!(editor.drafts[&b].quotes.is_empty());
        assert_eq!(editor.drafts[&b].text, "继续");
    }
    #[test]
    fn pending_prompts_are_never_bound_to_a_pty_or_another_draft() {
        let mut c = Composer::default();
        let a = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        let b = Key {
            host: None,
            pane: Uuid::new_v4(),
        };
        c.bind_pending(a);
        c.draft_mut().unwrap().text = "你好".into();
        c.bind_pending(b);
        assert_eq!(c.pending_input().as_deref(), Some(""));
        c.bind_pending(a);
        assert_eq!(c.pending_input().as_deref(), Some("你好"));
        c.set_busy(a, true);
        assert!(c.pending_input().is_none());
        c.set_busy(a, false);
        c.forget(a);
        assert!(c.active.is_none());
        assert_eq!(c.drafts.len(), 1);
    }
    #[test]
    fn handoff_acknowledges_only_the_text_and_quotes_that_were_sent() {
        let (pane, _wire) = TerminalPane::fixture_focus();
        let dest = Destination {
            key: Key { host: None, pane: pane.id },
            agent: pane.agent(),
        };
        let mut editor = Composer::default();
        editor.set_destination(Some(dest.clone()));
        let d = editor.draft_mut().unwrap();
        d.text = "first question".into();
        d.push_quote("first quote", "Codex".into(), true, dest.clone(), "Build".into());
        let sent = editor.handoff_prompt().unwrap();
        let d = editor.draft_mut().unwrap();
        d.pending = true;
        d.text = "next question".into();
        d.push_quote("new quote", "Codex".into(), true, dest.clone(), "Build".into());
        let d = editor.finish_handoff(dest.key, dest.agent.unwrap(), Ok(()), Some(sent)).unwrap();
        assert_eq!(d.text, "next question");
        assert_eq!(d.history, ["first question"]);
        assert_eq!(d.quotes.len(), 1);
        assert_eq!(d.quotes[0].text, "new quote");
        assert!(d.quotes[0].attribution.earlier);
    }

    #[test]
    fn late_handoff_keeps_newer_history_and_the_stashed_draft() {
        let mut editor = Composer::default();
        editor.bind_pending(Key { host: None, pane: Uuid::new_v4() });
        let d = editor.draft_mut().unwrap();
        d.history = vec!["shared".into(), "recent".into()];
        d.text = "draft".into();
        assert!(d.history(true));
        let mut earlier = Draft::default();
        earlier.history = (0..40).map(|i| format!("previous-{i}")).collect();
        earlier.history.push("shared".into());
        editor.adopt_handoff(earlier);
        let d = editor.draft_mut().unwrap();
        assert_eq!(d.history.len(), 40);
        assert_eq!(d.history[0], "previous-2");
        for (up, expected) in [
            (true, "shared"), (true, "previous-39"), (false, "shared"),
            (false, "recent"), (false, "draft"),
        ] {
            assert!(d.history(up));
            assert_eq!(d.text, expected);
        }
        d.text.clear();
        editor.adopt_handoff(Draft {
            text: "carried draft".into(),
            history: vec!["older".into()],
            ..Default::default()
        });
        let d = editor.draft_mut().unwrap();
        assert_eq!(d.text, "carried draft");
        assert!(d.history(true));
        assert_eq!(d.text, "recent");
        assert!(d.history(false));
        assert_eq!(d.text, "carried draft");
    }

    #[test]
    fn history_restores_stashed_unsent_draft() {
        let mut d = Draft::default();
        d.text = "第一条".into();
        d.complete(Ok(()), Some("第一条".into()));
        d.text = "第二条".into();
        d.complete(Ok(()), Some("第二条".into()));
        d.text = "草稿".into();
        for (up, expected) in [
            (true, "第二条"),
            (true, "第一条"),
            (false, "第二条"),
            (false, "草稿"),
        ] {
            assert!(d.history(up));
            assert_eq!(d.text, expected);
        }
    }
    #[test]
    fn acknowledgement_never_deletes_newer_text_or_loses_failed_input() {
        let mut d = Draft::default();
        d.pending = true;
        d.text = "next".into();
        d.complete(Ok(()), Some("earlier".into()));
        assert_eq!(d.text, "next");
        assert!(!d.pending);
        d.complete(Err(Failure::Unconfirmed), Some("next".into()));
        assert_eq!(d.text, "next");
        assert_eq!(d.history, ["earlier"]);
    }
    #[test]
    fn reconnects_restore_only_the_matching_agent() {
        let (pane, _) = TerminalPane::fixture_focus();
        let key = Key {
            host: None,
            pane: pane.id,
        };
        let mut c = Composer::default();
        c.bind(Some(key), Some(&pane));
        c.draft_mut().unwrap().text = "private".into();
        *pane.program_name.lock().unwrap() = "pwsh".into();
        c.bind(Some(key), Some(&pane));
        assert!(c.draft().is_none());
        *pane.program_name.lock().unwrap() = "claude".into();
        c.bind(Some(key), Some(&pane));
        assert!(c.draft().unwrap().text.is_empty());
        *pane.program_name.lock().unwrap() = "codex".into();
        c.bind(Some(key), Some(&pane));
        assert_eq!(c.draft().unwrap().text, "private");
    }
}
