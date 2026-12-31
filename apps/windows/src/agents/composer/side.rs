//! The three most recent side questions belong to the same destination as
//! the draft. A terminal redraw can update the answer but never the draft.
use super::*;
use crate::terminal::agent_prompt::side::{unwrap, Panel};
use std::collections::VecDeque;
use crate::terminal::agent_prompt::side::server::{Card, Reply, Request, Route};
mod remote;
mod chat;

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
enum State {
    Asking,
    Answered,
    Unanswered,
    TerminalOnly,
}

struct Item {
    server: Option<Card>,
    awaiting_server: bool,
    id: Uuid,
    question: String,
    asked: Instant,
    state: State,
    open: bool,
    seen: bool,
    partial: bool,
    rows: Vec<String>,
    width: usize,
    answer: String,
    presses: usize,
    last_scroll: Option<Vec<String>>,
    scroll: ScrollHandle,
}
impl Item {
    fn new(question: String, readable: bool) -> Self {
        Self {
            server: None,
            awaiting_server: false,
            id: Uuid::new_v4(),
            question,
            asked: Instant::now(),
            state: if readable {
                State::Asking
            } else {
                State::TerminalOnly
            },
            open: readable,
            seen: false,
            partial: false,
            rows: Vec::new(),
            width: 0,
            answer: String::new(),
            presses: 0,
            last_scroll: None,
            scroll: Default::default(),
        }
    }
    fn close(&mut self) {
        self.open = false;
        if self.state == State::Asking {
            self.state = State::Unanswered
        }
    }
    fn observe(&mut self, panel: &Panel) {
        self.open = true;
        self.seen = true;
        if panel.rows.is_empty() {
            return;
        }
        if self.width != panel.width || self.rows.is_empty() {
            self.rows.clone_from(&panel.rows);
        } else if !panel.above {
            if !self.rows.starts_with(&panel.rows) {
                self.rows.clone_from(&panel.rows)
            }
        } else if !self
            .rows
            .windows(panel.rows.len())
            .any(|slice| slice == panel.rows)
        {
            let overlap = (1..=self.rows.len().min(panel.rows.len()))
                .rev()
                .find(|&n| self.rows.ends_with(&panel.rows[..n]))
                .unwrap_or(0);
            self.rows.extend_from_slice(&panel.rows[overlap..]);
        }
        self.width = panel.width;
        self.answer = unwrap(&self.rows, self.width);
        self.partial = panel.below;
        self.state = State::Answered;
    }
}

#[derive(Default)]
pub(super) struct Questions {
    remote: remote::Remote,
    follow: Option<Box<Draft>>,
    focused: bool,
    blink: settings_line::CaretTimer,
    list: VecDeque<Item>,
    ignored: Option<String>,
    closing: Option<Instant>,
    last_panel: Option<Panel>,
}
impl Questions {
    pub(super) fn asked(&mut self, q: String, readable: bool) {
        self.remote = Default::default();
        self.blur();
        self.ignored = None;
        self.last_panel = None;
        self.closing = None;
        if let Some(last) = self.list.back_mut() {
            last.close()
        }
        if self.list.len() == 3 {
            self.list.pop_front();
        }
        self.list.push_back(Item::new(q, readable))
    }
    pub(super) fn submitted(&mut self, q: String, remote: bool, local: bool) {
        self.asked(q, remote || local);
        if remote {
            let sent = self.list.back_mut().unwrap();
            sent.awaiting_server = true;
            sent.open = false;
        }
    }
    fn tick(&mut self, panel: Option<Panel>, pending: bool) -> bool {
        let Some(panel) = panel else {
            let closed = self.closing.take().is_some();
            self.last_panel = None;
            self.ignored = None;
            if let Some(last) = self.list.back_mut() {
                if last.open
                    && (closed || last.seen || last.asked.elapsed() > Duration::from_secs(5))
                {
                    last.close();
                    return true;
                }
            }
            return false;
        };
        if self.ignored.as_ref() == Some(&panel.selected)
            || self.last_panel.as_ref() == Some(&panel)
        {
            return false;
        }
        let existing = self
            .list
            .iter()
            .rposition(|item| panel.matches(&item.question));
        if existing.is_none() {
            // Do not duplicate a newly submitted question while its delivery
            // receipt is still on the way.
            if pending || panel.selected.is_empty() {
                return false;
            }
            self.asked(panel.selected.clone(), true)
        }
        let item = self.list.back_mut().unwrap();
        if panel.matches(&item.question) {
            item.observe(&panel)
        }
        self.last_panel = Some(panel);
        true
    }
    fn scroll(&mut self) -> Option<Panel> {
        let panel = self.last_panel.as_ref()?;
        let item = self.list.back_mut()?;
        if !item.open
            || !panel.below
            || panel.rows.is_empty()
            || item.presses >= 60
            || self.closing.is_some()
            || item.last_scroll.as_ref() == Some(&panel.rows)
            || !panel.matches(&item.question)
        {
            return None;
        }
        item.presses += 1;
        item.last_scroll = Some(panel.rows.clone());
        Some(panel.clone())
    }
}

impl Agents {
    fn refresh_side_text(&mut self) {
        self.thread.side_rows.clear();
        let Some((side, item)) = self.composer.draft().and_then(|d| Some((&d.side, d.side.list.back()?))) else {
            self.thread.side_text = Default::default();
            return;
        };
        let mut doc = markdown::Document::default();
        for (question, _, answer) in side.exchanges(item) {
            let index = doc.pieces.len();
            doc.pieces.push(markdown::Piece::plain(question));
            let range = if item.server.as_ref().is_some_and(|c| c.markdown || c.chat) {
                doc.append(answer)
            } else {
                doc.pieces.push(markdown::Piece::plain(answer));
                let n = doc.blocks.len();
                doc.blocks.push(markdown::Block::Text(index + 1));
                n..n+1
            };
            self.thread.side_rows.push((index, range));
        }
        if item.chat() {
            item.scroll.scroll_to_top_of_item(self.thread.side_rows.len().saturating_sub(1));
        }
        self.thread.side_text = conversation::Timeline::document(doc);
    }

    pub(in crate::workspace_view::deck) fn sync_side(
        &mut self,
        pane: &TerminalPane,
        changed: bool,
        cx: &mut Context<Self>,
    ) {
        if changed {
            self.thread.side_text = Default::default();
            self.thread.side_panel = false;
            self.thread.side_id = None;
        }
        let Some(dest) = self.composer.active.clone() else {
            return;
        };
        if self.thread.snapshot.hosted.is_none() {
            if let Some(route) = dest.agent.as_ref().and_then(|a| pane.side_route(a)) {
                self.poll_side(dest, route, changed, cx);
                return;
            }
        }
        let Some(agent) = dest
            .agent
            .as_ref()
            .filter(|a| crate::terminal::agent_prompt::commands::cli(&a.program) == "claude")
            .cloned()
        else {
            if self.thread.side_id != self.composer.draft().and_then(|d| d.side.list.back()).map(|i| i.id) {
                self.refresh_remote_side(cx);
            }
            return;
        };
        let local = dest.key.host.is_none();
        let panel = Panel::parse(&self.screen);
        self.thread.side_panel = panel.is_some();
        let epoch = pane.input_epoch();
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        let updated = d.side.tick(if local { panel } else { None }, d.pending);
        if local && !d.pending {
            if let Some(expected) = d.side.scroll() {
                pane.side_key(&agent, epoch, &expected, false);
            }
        }
        if changed || updated || self.thread.side_id != d.side.list.back().map(|i| i.id) {
            self.thread.side_id = d.side.list.back().map(|i| i.id);
            self.refresh_side_text();
            cx.notify();
        }
    }

    fn close_side(&mut self, id: Uuid, dismiss: bool, cx: &mut Context<Self>) {
        let Some(pane) = self.current().and_then(|r| r.pane.upgrade()) else {
            return;
        };
        let Some(agent) = self.composer.active.as_ref().and_then(|d| d.agent.clone()) else {
            return;
        };
        if let Some(route) = pane.side_route(&agent) {
            self.dismiss_remote_side(id, route, cx);
            return;
        }
        let Some(d) = self.composer.draft_mut() else {
            return;
        };
        let Some(item) = d.side.list.back_mut().filter(|i| i.id == id) else {
            return;
        };
        if item.open
            && !d.pending
            && d.side
                .closing
                .is_none_or(|t| t.elapsed() > Duration::from_millis(400))
        {
            let epoch = pane.input_epoch();
            let panel = Panel::parse(&pane.agents_frame(false));
            if let Some(panel) = panel {
                if panel.matches(&item.question) && pane.side_key(&agent, epoch, &panel, true) {
                    d.side.closing = Some(Instant::now());
                    if dismiss {
                        d.side.ignored = Some(panel.selected)
                    }
                }
            } else {
                item.close()
            }
        }
        if dismiss {
            d.side.list.pop_back();
            self.refresh_side_text();
        }
        cx.notify();
    }
}

fn text_height(text: &str, width: f32, size: f32, weight: gpui::FontWeight, w: &Window) -> f32 {
    let mut run = w.text_style().to_run(text.len());
    run.font.weight = weight;
    let count = w
        .text_system()
        .shape_text(
            text.to_string().into(),
            px(size),
            &[run],
            Some(px((width - 31.).max(1.))),
            None,
        )
        .map(|lines| {
            lines
                .iter()
                .map(|l| 1 + l.wrap_boundaries.len())
                .sum::<usize>()
        })
        .unwrap_or(1);
    18. * count.max(1) as f32
}
fn bubbles(color: Hsla, background: Hsla) -> impl IntoElement {
    div()
        .relative()
        .w(px(14.))
        .h(px(13.))
        .child(
            div()
                .absolute()
                .top(px(1.))
                .left_0()
                .w(px(10.))
                .h(px(8.))
                .rounded(px(3.))
                .border_1()
                .border_color(color),
        )
        .child(
            div()
                .absolute()
                .bottom(px(1.))
                .right_0()
                .w(px(10.))
                .h(px(8.))
                .rounded(px(3.))
                .border_1()
                .border_color(color)
                .bg(background),
        )
        .child(
            div()
                .absolute()
                .bottom_0()
                .right(px(2.))
                .size(px(2.))
                .bg(color),
        )
}

impl Agents {
    pub(super) fn side_card(
        &self,
        width: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let Some(item) = self
            .composer
            .draft()
            .and_then(|d| d.side.list.back())
            .filter(|i| self.thread.side_id == Some(i.id))
        else {
            return (0., None);
        };
        if item.server.is_some() || item.awaiting_server || item.state == State::TerminalOnly {
            return self.server_card(item, width, p, w, cx);
        }
        let zh = self.language.is_chinese();
        let dark = self.theme.dark;
        let id = item.id;
        let dim = p.tertiary();
        let mut header = div()
            .w_full()
            .flex()
            .flex_shrink_0()
            .items_center()
            .h(px(20.))
            .gap(px(6.))
            .child(bubbles(dim, p.card()))
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(11.))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(p.muted)
                    .child(if zh { "顺便问" } else { "Side question" }),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .truncate()
                    .text_size(px(10.5))
                    .text_color(dim)
                    .child(if zh {
                        "不打断 Claude，也不进入对话记录"
                    } else {
                        "Keeps Claude working and stays out of chat history"
                    }),
            );
        if item.open {
            header = header.child(
                div()
                    .id("btw-close")
                    .flex_shrink_0()
                    .cursor_pointer()
                    .rounded_full()
                    .bg(p.bubble)
                    .px(px(8.))
                    .py(px(3.))
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .font_weight(gpui::FontWeight::MEDIUM)
                    .text_color(p.muted)
                    .child(if zh {
                        "关闭终端面板"
                    } else {
                        "Close terminal panel"
                    })
                    .on_click(cx.listener(move |v, _, _, cx| v.close_side(id, false, cx))),
            );
        }
        header = header.child(
            div()
                .id("btw-dismiss")
                .deck_help(match (item.open, zh) {
                    (true, true) => "关闭，终端里的也一起关闭",
                    (false, true) => "移除这张卡片",
                    (true, false) => "Close here and in the terminal",
                    (false, false) => "Remove this card",
                })
                .size(px(18.))
                .flex_shrink_0()
                .cursor_pointer()
                .flex()
                .items_center()
                .justify_center()
                .rounded(px(4.))
                .hover(move |s| s.bg(p.hover))
                .child(crate::chrome::toolbar::sized_glyph(
                    "close-pane",
                    dim,
                    false,
                    13.,
                ))
                .on_click(cx.listener(move |v, _, _, cx| v.close_side(id, true, cx))),
        );
        let qh = text_height(&item.question, width, 12.5, gpui::FontWeight::MEDIUM, w).min(108.);
        let mut height = 20. + 20. + 16. + qh + 2.;
        let mut card = div()
            .relative()
            .w(px(width))
            .flex()
            .flex_col()
            .gap(px(8.))
            .pl(px(18.))
            .pr(px(10.))
            .py(px(10.))
            .mb(px(8.))
            .rounded(px(12.))
            .bg(p.card().opacity(if dark { 0.55 } else { 0.7 }))
            .border_1()
            .border_dashed()
            .border_color(p.ink.opacity(if dark { 0.16 } else { 0.12 }))
            .child(
                div()
                    .absolute()
                    .left(px(8.))
                    .top(px(10.))
                    .bottom(px(10.))
                    .w(px(3.))
                    .rounded(px(1.5))
                    .bg(dim.opacity(0.55)),
            )
            .child(header)
            .child(
                div()
                    .id("btw-question")
                    .overflow_y_scroll()
                    .flex_shrink_0()
                    .h(px(qh))
                    .w_full()
                    .text_size(px(12.5))
                    .line_height(px(18.))
                    .font_weight(gpui::FontWeight::MEDIUM)
                    .text_color(p.muted)
                    .child(self.side_detail(0, p, cx)),
            );
        let note = |text: &'static str| {
            div()
                .h(px(17.))
                .text_size(px(11.5))
                .line_height(px(17.))
                .text_color(dim)
                .child(text)
        };
        match item.state {
            State::Answered => {
                let h =
                    text_height(&item.answer, width, 12.8, gpui::FontWeight::NORMAL, w).min(220.);
                height += h;
                card = card.child(
                    div()
                        .id("btw-answer")
                        .overflow_y_scroll()
                        .track_scroll(&item.scroll)
                        .flex_shrink_0()
                        .w_full()
                        .h(px(h))
                        .text_size(px(12.8))
                        .line_height(px(18.))
                        .text_color(p.ink)
                        .child(self.side_detail(1, p, cx)),
                ).child(Self::rail(&item.scroll, RailAxis::Vertical, p, cx));
                if item.partial {
                    card = card.child(
                        note(if zh {
                            "回答比终端面板长，这里是已读到的部分"
                        } else {
                            "Showing the part read from the terminal so far"
                        })
                        .mt(px(-4.)),
                    );
                    height += 21.;
                }
            }
            State::Asking => {
                let rotating = self.motion != Motion::Off
                    && !crate::config::reduce_motion()
                    && w.is_window_active();
                if rotating {
                    w.request_animation_frame()
                }
                let phase = if rotating {
                    (item.asked.elapsed().as_secs_f32() * 1.1).fract()
                } else {
                    0.
                };
                card = card.child(
                    div()
                        .flex()
                        .items_center()
                        .h(px(18.))
                        .gap(px(6.))
                        .child(plan::arc(11., 1.4, dim, phase, 0.72))
                        .child(div().text_size(px(12.)).text_color(dim).child(if zh {
                            "回答中…"
                        } else {
                            "Answering…"
                        })),
                );
                height += 18.;
            }
            State::TerminalOnly | State::Unanswered => {
                height += 17.;
                card = card.child(note(match (item.state, zh) {
                    (State::TerminalOnly, true) => "回答只显示在这个标签页的终端里",
                    (State::TerminalOnly, false) => {
                        "The answer is only available in this tab’s terminal"
                    }
                    (_, true) => "回答面板在 Fugue Agents 读到回答前关闭了",
                    (_, false) => "The panel closed before Fugue Agents could read the answer",
                }));
            }
        }
        (height + 8., Some(card.h(px(height)).into_any_element()))
    }
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    pub(in crate::workspace_view) fn side_state(&self) -> Option<(String, String, bool, bool)> {
        let item = self.composer.draft()?.side.list.back()?;
        Some((
            item.question.clone(),
            item.answer.clone(),
            item.open,
            item.partial,
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn panel(rows: &[&str], above: bool, below: bool) -> Panel {
        Panel {
            selected: "Q".into(),
            width: 50,
            above,
            below,
            rows: rows.iter().map(|s| s.to_string()).collect(),
        }
    }
    #[test]
    fn only_three_cards_are_kept_and_timeout_preserves_the_question() {
        let mut sides = Questions::default();
        for n in 1..=4 {
            sides.asked(n.to_string(), true)
        }
        assert_eq!(sides.list.len(), 3);
        assert_eq!(sides.list.front().unwrap().question, "2");
        assert!(!sides.tick(None, false));
        sides.list.back_mut().unwrap().asked -= Duration::from_secs(6);
        assert!(sides.tick(None, false));
        assert_eq!(sides.list.back().unwrap().state, State::Unanswered);
        sides.asked("remote".into(), false);
        assert_eq!(sides.list.back().unwrap().state, State::TerminalOnly);
        assert!(!sides.list.back().unwrap().open)
    }
    #[test]
    fn adopts_external_panel_joins_scroll_overlap_and_preserves_answer() {
        let mut sides = Questions::default();
        let top = panel(&["A", "B", "C"], false, true);
        assert!(!sides.tick(Some(top.clone()), true));
        assert!(sides.tick(Some(top.clone()), false));
        assert!(sides.scroll().is_some());
        assert!(sides.scroll().is_none());
        assert!(!sides.tick(Some(top.clone()), false));
        sides.tick(Some(panel(&["B", "C", "D"], true, false)), false);
        assert_eq!(sides.list.back().unwrap().answer, "A\nB\nC\nD");
        sides.tick(Some(top), false);
        sides.tick(None, false);
        let last = sides.list.back().unwrap();
        assert_eq!(last.state, State::Answered);
        assert_eq!(last.answer, "A\nB\nC\nD");
        assert!(!last.open);
        sides.tick(Some(panel(&["A", "B"], false, false)), false);
        assert!(sides.list.back().unwrap().open);
        assert_eq!(sides.list.len(), 1);
    }
    #[test]
    fn panel_resize_replaces_wrapped_rows_and_close_stops_scrolling() {
        let mut sides = Questions::default();
        sides.asked("Q".into(), true);
        sides.tick(Some(panel(&["start", "end"], false, true)), false);
        let mut resized = panel(&["start end"], false, true);
        resized.width = 100;
        sides.tick(Some(resized), false);
        assert_eq!(sides.list.back().unwrap().answer, "start end");
        sides.closing = Some(Instant::now());
        assert!(sides.scroll().is_none());
    }
}
