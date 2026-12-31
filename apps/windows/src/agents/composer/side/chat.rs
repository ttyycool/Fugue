//! Server-backed side chats share the terminal's history. The follow-up
//! editor is independent of both the main prompt and approval forms.
use super::*;

impl Questions {
    pub(in crate::workspace_view::deck::composer) fn blur(&mut self) -> bool {
        self.focused = false;
        self.blink.stop();
        let Some(d) = self.follow.as_mut() else {
            return false;
        };
        let marked = d.line.composition_id().is_some();
        d.line.blur();
        marked
    }

    pub(super) fn exchanges<'a>(&'a self, item: &'a Item) -> Vec<(&'a str, State, &'a str)> {
        let mut out = Vec::new();
        if let Some(card) = item.server.as_ref().filter(|c| c.chat) {
            for pair in card
                .exchanges
                .iter()
                .take(card.exchanges.len().saturating_sub(1))
            {
                out.push((
                    pair.question.as_str(),
                    State::parse(&pair.state),
                    pair.answer.as_str(),
                ));
            }
        }
        out.push((&item.question, item.state, &item.answer));
        if let Some(text) = &self.remote.sending {
            if item.state != State::Asking || !remote::same(text, &item.question) {
                out.push((text, State::Asking, ""));
            }
        }
        out
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn follow_editor(&self) -> Option<&Draft> {
        let side = &self.composer.draft()?.side;
        if !side.focused || !side.list.back()?.asks() {
            return None;
        }
        side.follow.as_deref()
    }

    pub(in crate::workspace_view::deck) fn follow_editor_mut(&mut self) -> Option<&mut Draft> {
        self.follow_editor()?;
        self.composer.draft_mut()?.side.follow.as_deref_mut()
    }

    fn blur_follow(&mut self) {
        if let Some(d) = self.composer.draft_mut().filter(|d| d.side.focused) {
            let cancel = d.side.blur();
            self.composer.cancel_ime |= cancel;
        }
    }

    pub(in crate::workspace_view::deck) fn follow_blink(
        &mut self,
        w: &Window,
        cx: &mut Context<Self>,
    ) {
        if self.composer.focused
            || self.drawer.editing
            || self.inspector.editing
            || self.search.is_some()
            || self.pending.picker.is_some()
            || self.question_editor().is_some()
            || self.side.filter_editor().is_some()
            || self.header.edit.is_some()
            || self.sheet_visible()
        {
            self.blur_follow();
            return;
        }
        if let Some(d) = self.composer.draft_mut().filter(|d| d.side.focused) {
            let next = d
                .side
                .follow
                .as_ref()
                .filter(|_| w.is_window_active())
                .and_then(|v| v.line.caret_phase().1);
            d.side.blink.schedule(next, cx);
        }
    }

    pub(in crate::workspace_view::deck) fn follow_key(
        &mut self,
        e: &KeyDownEvent,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.follow_editor().is_none() {
            return false;
        }
        #[cfg(windows)]
        crate::terminal::ime::finish_if_ended(self, w, cx);
        let k = &e.keystroke;
        let shortcut = self.send_shortcut;
        let Some(d) = self.follow_editor_mut() else {
            return false;
        };
        if d.line.composition_id().is_some() {
            cx.stop_propagation();
            return true;
        }
        match k.key.as_str() {
            "enter" => match shortcut.action(k.modifiers, true) {
                ReturnAction::Submit if !e.is_held => {
                    if let Some(id) = self.thread.side_id {
                        self.ask_side(id, cx);
                    }
                }
                ReturnAction::Pass => return false,
                _ => {}
            },
            "escape" => self.blur_follow(),
            "l" if k.modifiers.control => {
                self.blur_follow();
                return false;
            }
            _ => {
                if d.line.key(&mut d.text, k, false, cx).is_none() {
                    return !k.modifiers.control;
                }
            }
        }
        cx.stop_propagation();
        cx.notify();
        true
    }

    fn follow_field(&self, id: Uuid, p: Palette, cx: &mut Context<Self>) -> gpui::Div {
        let main = self.composer.draft().unwrap();
        let side = &main.side;
        let zh = self.language.is_chinese();
        let hint = if zh {
            "继续问…"
        } else {
            "Ask a follow-up…"
        };
        let field = side.follow.as_deref();
        let ready = !main.pending
            && !side.writing()
            && field
                .is_some_and(|d| !d.text.trim().is_empty() && d.line.composition_id().is_none());
        let focus = self.focus.clone();
        let target = cx.entity();
        let mut theme = self.theme;
        theme.foreground = p.ink;
        theme.secondary = p.tertiary();
        theme.accent_solid = p.accent();
        let line = div()
            .id("btw-input")
            .relative()
            .flex_1()
            .min_w_0()
            .h(px(32.))
            .flex()
            .items_center()
            .px(px(10.))
            .rounded(px(8.))
            .bg(p.bubble)
            .border(px(if side.focused { 1.5 } else { 1. }))
            .border_color(if side.focused {
                p.accent()
            } else {
                p.ink.opacity(0.15)
            })
            .cursor_text()
            .map(|row| {
                if let Some(d) = field {
                    row.child(
                        d.line
                            .field(&d.text, hint, side.focused, false, false, 12.5, theme),
                    )
                } else {
                    row.child(
                        div()
                            .text_size(px(12.5))
                            .text_color(p.tertiary())
                            .child(hint),
                    )
                }
            })
            .when(side.focused, |row| {
                row.child(
                    gpui::canvas(
                        |_, _, _| (),
                        move |b, _, w, cx| {
                            w.handle_input(&focus, ElementInputHandler::new(b, target), cx)
                        },
                    )
                    .absolute()
                    .inset_0(),
                )
                .on_mouse_down_out(cx.listener(|v, _, _, cx| {
                    v.blur_follow();
                    cx.notify();
                }))
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(move |v, e: &MouseDownEvent, w, cx| {
                    if v.thread.side_id != Some(id) {
                        return;
                    }
                    v.focus.focus(w);
                    v.composer.blur();
                    v.drawer.blur();
                    v.inspector.blur();
                    v.thread.timeline.clear();
                    v.thread.side_text.clear();
                    if let Some(d) = v.composer.draft_mut() {
                        d.side.focused = true;
                        let f = d
                            .side
                            .follow
                            .get_or_insert_with(|| Box::new(Draft::filter()));
                        f.line.down(&f.text, e);
                    }
                    cx.stop_propagation();
                    cx.notify();
                }),
            );
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let line = line.child(
            gpui::canvas(
                |_, _, _| (),
                |b, _, _, _| {
                    FIELD.set(Some(b.center()));
                },
            )
            .absolute()
            .inset_0(),
        );
        let send = div()
            .id("btw-send")
            .size(px(26.))
            .rounded_full()
            .flex()
            .items_center()
            .justify_center()
            .bg(if ready { p.ink } else { p.ink.opacity(0.12) })
            .text_color(if ready { p.canvas } else { p.tertiary() })
            .font_weight(gpui::FontWeight::SEMIBOLD)
            .deck_help(PromptButton::Send.tip(zh, self.send_shortcut))
            .child("↑")
            .when(ready, |s| {
                s.cursor_pointer()
                    .on_click(cx.listener(move |v, _, _, cx| v.ask_side(id, cx)))
            });
        div()
            .w_full()
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(6.))
            .mt(px(2.))
            .child(line)
            .child(send)
    }

    pub(super) fn server_card(
        &self,
        item: &Item,
        width: f32,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> (f32, Option<gpui::AnyElement>) {
        let side = &self.composer.draft().unwrap().side;
        let pairs = side.exchanges(item);
        if self.thread.side_rows.len() != pairs.len() {
            return (0., None);
        }
        let zh = self.language.is_chinese();
        let dim = p.tertiary();
        let id = item.id;
        let close = div()
            .id("btw-dismiss")
            .size(px(18.))
            .rounded(px(4.))
            .flex()
            .items_center()
            .justify_center()
            .hover(move |s| s.bg(p.hover))
            .deck_help(match (item.chat() || item.open, zh) {
                (true, true) => "关闭，终端里的也一起关闭",
                (false, true) => "移除这张卡片",
                (true, false) => "Close here and in the terminal",
                (false, false) => "Remove this card",
            })
            .child(crate::chrome::toolbar::sized_glyph(
                "close-pane",
                dim,
                false,
                13.,
            ))
            .when(!side.writing(), |s| {
                s.cursor_pointer()
                    .on_click(cx.listener(move |v, _, _, cx| v.close_side(id, true, cx)))
            });
        let header = div()
            .w_full()
            .flex()
            .flex_shrink_0()
            .items_center()
            .gap(px(6.))
            .h(px(18.))
            .child(bubbles(dim, p.card()))
            .child(
                div()
                    .flex_1()
                    .text_size(px(11.))
                    .font_weight(gpui::FontWeight::SEMIBOLD)
                    .text_color(p.muted)
                    .child(if zh { "顺便问" } else { "Side question" }),
            )
            .child(close);
        let mut rows = div()
            .id("btw-chat")
            .w_full()
            .flex_shrink_0()
            .flex()
            .flex_col()
            .overflow_y_scroll()
            .track_scroll(&item.scroll)
            .gap(px(12.));
        let note = |label: &'static str| {
            div()
                .text_size(px(11.5))
                .line_height(px(17.))
                .text_color(dim)
                .child(label)
        };
        let mut height = 0.;
        for (i, &(question, state, answer)) in pairs.iter().enumerate() {
            let (n, blocks) = &self.thread.side_rows[i];
            let qh =
                text_height(question, width - 82., 12.8, gpui::FontWeight::NORMAL, w).min(108.);
            let q = div().w_full().flex().justify_end().pl(px(56.)).child(
                div()
                    .id(("btw-question", i))
                    .min_w_0()
                    .max_w_full()
                    .overflow_hidden()
                    .px(px(12.))
                    .py(px(7.))
                    .h(px(qh + 16.))
                    .rounded(px(13.))
                    .bg(p.bubble)
                    .border_1()
                    .border_color(p.ink.opacity(0.12))
                    .text_size(px(12.8))
                    .line_height(px(18.))
                    .text_color(p.ink)
                    .when(
                        question.chars().count() > 120 || question.contains('\n'),
                        |s| s.deck_help(question.to_owned()),
                    )
                    .child(self.side_detail(*n, p, cx)),
            );
            let mut row = div()
                .flex()
                .flex_col()
                .w_full()
                .flex_shrink_0()
                .gap(px(8.))
                .child(q);
            height += qh + 24. + if i == 0 { 0. } else { 12. };
            let waits = if i + 1 == pairs.len() && side.remote.sending.is_none() {
                item.server.as_ref().and_then(|card| card.waits.as_deref())
            } else {
                None
            };
            match (state, waits) {
                (State::Answered, _) => {
                    let natural = text_height(answer, width, 12.8, gpui::FontWeight::NORMAL, w)
                        + 6. * blocks.len().saturating_sub(1) as f32;
                    let content = div()
                        .text_size(px(12.8))
                        .line_height(px(18.))
                        .text_color(p.ink)
                        .child(self.side_markdown(blocks.clone(), p, w, cx));
                    // A standalone panel scrolls only its answer. In a chat
                    // all exchanges share the same scroll viewport.
                    if item.chat() {
                        height += natural;
                        row = row.child(content);
                    } else {
                        let h = natural.min(220.);
                        height += h;
                        row = row.child(
                            content
                                .id("btw-panel-answer")
                                .h(px(h))
                                .flex_shrink_0()
                                .overflow_y_scroll(),
                        );
                    }
                }
                (State::Asking, None) => {
                    let running = self.motion != Motion::Off
                        && !crate::config::reduce_motion()
                        && w.is_window_active();
                    if running {
                        w.request_animation_frame();
                    }
                    let phase = if running {
                        (item.asked.elapsed().as_secs_f32() * 1.1).fract()
                    } else {
                        0.
                    };
                    row = row.child(
                        div()
                            .flex()
                            .h(px(18.))
                            .items_center()
                            .gap(px(6.))
                            .child(plan::arc(11., 1.4, dim, phase, 0.72))
                            .child(note(if zh { "回答中…" } else { "Answering…" })),
                    );
                    height += 18.;
                }
                _ => {
                    let label = match (state,waits,zh) {
                        (State::TerminalOnly,_,true) => "回答只显示在这个标签页的终端里",
                        (State::TerminalOnly,_,false) => "The answer is only available in this tab’s terminal.",
                        (State::Asking,Some("turn"),true) => "本轮结束后显示回答，可先在终端里查看",
                        (State::Asking,Some("turn"),false) => "The answer will appear after this turn. You can check the terminal now.",
                        (State::Asking,_,true) => "主对话发出第一条消息后显示回答，可先在终端里查看",
                        (State::Asking,_,false) => "The answer will appear after the first message in the main conversation.",
                        (_,Some("first_message"),true) => "主对话发出第一条消息后才能顺便问，之后再问一次",
                        (_,Some("first_message"),false) => "Send a message in the main conversation first, then ask again.",
                        (_,_,true) => "没有收到回答，可以再问一次",
                        (_,_,false) => "No answer received. Try asking again.",
                    };
                    height += text_height(label, width, 11.5, gpui::FontWeight::NORMAL, w);
                    row = row.child(note(label));
                }
            }
            rows = rows.child(row);
        }
        if item.chat() {
            height = height.min(300.);
        }
        let mut body = div()
            .relative()
            .w(px(width))
            .flex()
            .flex_col()
            .flex_shrink_0()
            .gap(px(8.))
            .pl(px(18.))
            .pr(px(10.))
            .py(px(10.))
            .mb(px(8.))
            .rounded(px(12.))
            .bg(p.card().opacity(if self.theme.dark { 0.55 } else { 0.7 }))
            .border_1()
            .border_dashed()
            .border_color(p.ink.opacity(if self.theme.dark { 0.16 } else { 0.12 }))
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
            .child(rows.h(px(height)))
            .child(Self::rail(&item.scroll, RailAxis::Vertical, p, cx));
        height += 48.;
        if item.asks() {
            body = body.child(self.follow_field(id, p, cx));
            height += 42.;
        } else if item.partial {
            body = body.child(note(if zh {
                "回答比终端面板长，这里是已读到的部分"
            } else {
                "Showing the part read from the terminal so far"
            }));
            height += 25.;
        }
        (height + 8., Some(body.h(px(height)).into_any_element()))
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
thread_local! {
    static FIELD: std::cell::Cell<Option<gpui::Point<gpui::Pixels>>> = const { std::cell::Cell::new(None) };
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn follow_center(&self) -> gpui::Point<gpui::Pixels> {
        FIELD.get().unwrap()
    }
    pub(in crate::workspace_view) fn check_follow(&self, gone: bool) -> bool {
        let main = self.composer.draft().unwrap();
        assert_eq!(main.text, "first\n");
        main.side.list.is_empty() == gone
            && !main.side.writing()
            && main
                .side
                .follow
                .as_deref()
                .is_some_and(|f| f.text == "Check the sidebar too")
    }
}
