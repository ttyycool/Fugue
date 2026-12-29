//! A read-only subagent sheet with its own timeline, folds and scroll position.
use super::*;
use crate::terminal::transcript::background::{wire_log, TranscriptView};

#[derive(Default)]
pub(in crate::workspace_view::deck) struct Sheet {
    log: Option<String>,
    fallback: String,
    session: Option<String>,
    opened: Option<Instant>,
    last: Option<Instant>,
    pending: Option<gpui::Task<()>>,
    failed: bool,
    expanded: bool,
    #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
    toggle: std::rc::Rc<std::cell::Cell<Option<gpui::Bounds<Pixels>>>>,
    scroll: ScrollHandle,
    pub(super) view: TranscriptView,
    pub(in crate::workspace_view::deck) timeline: Timeline,
}
impl Sheet {
    pub(in crate::workspace_view::deck) fn open(&self) -> bool {
        self.log.is_some()
    }
    pub(in crate::workspace_view::deck) fn title(&self) -> &str {
        if !self.view.title.is_empty() {
            &self.view.title
        } else if !self.fallback.is_empty() {
            &self.fallback
        } else {
            "Subagent"
        }
    }
    fn apply(&mut self, view: TranscriptView) {
        let first = self.last.is_none() || self.failed;
        self.failed = false;
        if first {
            self.scroll.scroll_to_bottom()
        }
        if self.view.messages != view.messages {
            self.timeline.work.child = true;
            self.timeline.update(&self.view.messages, &view.messages);
            // User messages in this sheet are literal, including the initial task.
            for (i, m) in view
                .messages
                .iter()
                .enumerate()
                .filter(|(_, m)| m.is_user())
            {
                self.timeline.docs[i] = Document {
                    pieces: vec![Piece::plain(&m.text)],
                    ..Default::default()
                };
            }
        }
        self.view = view;
    }
}

impl Agents {
    pub(in crate::workspace_view::deck) fn subagent_path(&self, path: &str) -> Option<String> {
        let snapshot = &self.thread.snapshot;
        if self.selection?.host.is_some() || snapshot.tail.source != "track_a_claude" {
            return None;
        }
        wire_log(snapshot.source_path.as_deref()?, path)
    }
    pub(in crate::workspace_view::deck) fn open_subagent(
        &mut self,
        log: String,
        title: String,
        cx: &mut Context<Self>,
    ) {
        if self.subagent_path(&log).as_deref() != Some(&log) {
            return;
        }
        self.cover_editor();
        self.composer.blur();
        self.drawer.blur();
        self.inspector.blur();
        self.link_menu = None;
        self.thread.timeline.release();
        self.thread.child = Sheet {
            log: Some(log),
            session: self.thread.snapshot.source_path.clone(),
            fallback: title,
            opened: Some(Instant::now()),
            ..Default::default()
        };
        self.read_subagent(cx);
        cx.notify()
    }
    pub(in crate::workspace_view::deck) fn read_subagent(&mut self, cx: &mut Context<Self>) {
        let s = &mut self.thread.child;
        let Some(log) = s.log.clone() else { return };
        if s.session != self.thread.snapshot.source_path {
            *s = Sheet::default();
            cx.notify();
            return;
        }
        if s.pending.is_some()
            || s.last.is_some_and(|t| {
                (!s.view.running && !s.failed) || t.elapsed() < Duration::from_secs(2)
            })
        {
            return;
        }
        let Some(target) = self.thread.target.clone() else {
            return;
        };
        let source = target.clone();
        let name = log.clone();
        let worker = crate::remote::runtime().spawn_blocking(move || source.subagent(&name));
        s.pending = Some(cx.spawn(async move |weak, cx| {
            let result = worker.await.unwrap_or_default();
            let _ = weak.update(cx, |v, cx| {
                let s = &mut v.thread.child;
                if v.thread.target.as_ref() != Some(&target)
                    || s.log.as_ref() != Some(&log)
                    || s.session != v.thread.snapshot.source_path
                {
                    return;
                }
                s.pending = None;
                if let Some(view) = result {
                    s.apply(view)
                } else {
                    s.failed = true
                }
                s.last = Some(Instant::now());
                cx.notify()
            });
        }));
    }
    pub(in crate::workspace_view::deck) fn subagent_key(
        &mut self,
        e: &KeyDownEvent,
        cx: &mut Context<Self>,
    ) -> bool {
        if !self.thread.child.open() {
            return false;
        }
        let key = &e.keystroke;
        if self.link_menu.is_some() && self.menu_key(e, cx) {
            return true;
        }
        let s = &mut self.thread.child;
        match key.key.as_str() {
            "escape" => {
                *s = Sheet::default();
                self.link_menu = None
            }
            "c" if key.modifiers.control => {
                s.timeline.copy_selection(cx);
            }
            "a" if key.modifiers.control => {
                s.timeline.select_message();
            }
            "end" => s.scroll.scroll_to_bottom(),
            "home" => s.scroll.set_offset(Default::default()),
            "pageup" | "pagedown" => {
                let dy =
                    s.scroll.bounds().size.height * if key.key == "pageup" { 0.9 } else { -0.9 };
                let mut pos = s.scroll.offset();
                pos.y += dy;
                s.scroll.set_offset(pos);
            }
            _ => {}
        }
        cx.stop_propagation();
        cx.notify();
        true
    }
    fn subagent_message(
        &self,
        row: usize,
        c: Paint,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let s = &self.thread.child;
        let msg = &s.view.messages[row];
        let origin = Origin::Subagent(row);
        let mut base = div()
            .id(("subagent-row", row))
            .w_full()
            .flex_shrink_0()
            .flex()
            .flex_col()
            .gap(px(10.))
            .text_size(px(13.8))
            .line_height(px(21.))
            .whitespace_normal();
        if msg.is_user() {
            if row == 0 {
                let long = msg.text.chars().count() > 320 || msg.text.matches('\n').count() > 5;
                let mut top = div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(c.p.tertiary())
                    .child(if c.zh { "任务" } else { "Task" });
                if long {
                    top = top.child(
                        div()
                            .id("subagent-toggle")
                            .text_color(c.accent)
                            .cursor_pointer()
                            .child(match (c.zh, s.expanded) {
                                (true, true) => "收起",
                                (true, false) => "展开",
                                (false, true) => "Collapse",
                                _ => "Expand",
                            })
                            .on_click(cx.listener(|v, _, _, cx| {
                                v.thread.child.expanded = !v.thread.child.expanded;
                                cx.notify()
                            })),
                    );
                }
                #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
                let top = top.on_children_prepainted({
                    let toggle = s.toggle.clone();
                    move |rows, _, _| toggle.set(rows.get(1).copied())
                });
                return base
                    .rounded(px(10.))
                    .border_1()
                    .border_color(c.border)
                    .bg(c.p.bubble)
                    .px(px(12.))
                    .py(px(10.))
                    .gap(px(6.))
                    .child(top)
                    .child(
                        div()
                            .text_size(px(12.5))
                            .line_height(px(18.))
                            .text_color(c.p.muted)
                            .when(!s.expanded, |s| {
                                s.line_clamp(6).max_h(px(108.)).overflow_hidden()
                            })
                            .child(self.rich_text(origin, 0, c, cx)),
                    )
                    .into_any_element();
            }
            return base
                .pl(px(72.))
                .items_end()
                .child(
                    div()
                        .rounded(px(13.))
                        .px(px(12.))
                        .py(px(8.))
                        .bg(c.p.bubble)
                        .text_size(px(13.))
                        .child(self.rich_text(origin, 0, c, cx)),
                )
                .into_any_element();
        }
        if !msg.dialogue() {
            return base
                .text_color(c.p.tertiary())
                .text_size(px(12.))
                .child(msg.text.clone())
                .into_any_element();
        }
        let alpha = s.timeline.opacity(row, self.motion, w);
        base = base
            .on_hover(cx.listener(move |v, inside: &bool, w, cx| {
                let t = &mut v.thread.child.timeline;
                let start = t.opacity(row, v.motion, w);
                t.hover.insert(row, (Instant::now(), start, *inside));
                cx.notify()
            }))
            .children(self.assistant_segments(origin, c, w, cx));
        if !msg.text.is_empty() {
            base = base.child(
                div()
                    .opacity(alpha)
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .text_size(px(11.))
                    .line_height(px(15.))
                    .text_color(c.p.muted)
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .truncate()
                            .child(s.title().to_owned()),
                    )
                    .child(
                        div()
                            .id(("subagent-quote", row))
                            .cursor_pointer()
                            .child(if c.zh { "“  引用" } else { "“  Quote" })
                            .on_click(cx.listener(move |v, _, _, cx| {
                                v.quote_action(origin, cx);
                                v.composer.blur();
                            })),
                    )
                    .child(self.copy_control(origin, None, c, cx)),
            );
        }
        base.into_any_element()
    }

    pub(in crate::workspace_view::deck) fn subagent_sheet(
        &self,
        p: Palette,
        w: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let s = &self.thread.child;
        let start = s.opened?;
        let c = Paint::new(p, self.theme.dark, self.language.is_chinese());
        let alpha = if self.motion == Motion::Off || crate::config::reduce_motion() {
            1.
        } else {
            Motion::ease_in_out((start.elapsed().as_secs_f32() / 0.18).min(1.))
        };
        if alpha < 1. {
            w.request_animation_frame()
        }
        let mut header = div()
            .flex()
            .items_center()
            .w_full()
            .gap(px(10.))
            .px(px(18.))
            .py(px(12.))
            .border_b_1()
            .border_color(c.border)
            .flex_shrink_0()
            .child(
                div()
                    .size(px(26.))
                    .rounded(px(7.))
                    .bg(c.accent.opacity(0.12))
                    .flex()
                    .justify_center()
                    .items_center()
                    .child(work::icon("Agent", c.accent)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .child(
                        div()
                            .truncate()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(13.5))
                            .child(s.title().to_owned()),
                    )
                    .child(
                        div()
                            .text_color(p.tertiary())
                            .text_size(px(11.))
                            .line_height(px(14.))
                            .truncate()
                            .child(if s.view.subtitle.is_empty() {
                                "Subagent".to_owned()
                            } else {
                                s.view.subtitle.clone()
                            }),
                    ),
            );
        if s.view.found {
            let running = s.view.running;
            let ink = if running { c.accent } else { c.green };
            header = header.child(
                div()
                    .rounded_full()
                    .flex()
                    .gap(px(5.))
                    .items_center()
                    .px(px(8.))
                    .py(px(3.))
                    .text_color(ink)
                    .bg(ink.opacity(0.13))
                    .text_size(px(10.5))
                    .line_height(px(13.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(div().rounded_full().size(px(6.)).bg(ink))
                    .child(match (c.zh, running) {
                        (true, true) => "运行中",
                        (true, false) => "已结束",
                        (false, true) => "Running",
                        _ => "Finished",
                    }),
            );
        }
        let theme = self.theme;
        header = header.child(
            div()
                .id("subagent-close")
                .size(px(24.))
                .rounded_full()
                .bg(p.hover)
                .hover(move |s| s.bg(p.selected))
                .flex()
                .items_center()
                .justify_center()
                .text_color(p.muted)
                .text_size(px(16.))
                .child("×")
                .tooltip(move |_, cx| {
                    super::super::super::update_notice::detail(
                        if c.zh { "关闭 (Esc)" } else { "Close (Esc)" }.to_owned(),
                        theme,
                        cx,
                    )
                })
                .on_click(cx.listener(|v, _, _, cx| {
                    v.thread.child = Sheet::default();
                    v.link_menu = None;
                    cx.notify()
                })),
        );
        let rows = &s.view.messages;
        let mut body = div()
            .w_full()
            .px(px(24.))
            .py(px(18.))
            .flex()
            .flex_col()
            .gap(px(18.))
            .flex_shrink_0();
        for i in 0..rows.len() {
            body = body.child(self.subagent_message(i, c, w, cx))
        }
        if rows.is_empty() || rows.len() == 1 && rows[0].is_user() || s.failed {
            let text = match (s.last, s.failed, s.view.running, c.zh) {
                (None, _, _, true) => "读取中…",
                (None, _, _, false) => "Loading…",
                (_, true, _, true) => "无法读取记录，正在重试…",
                (_, true, _, false) => "Couldn’t load the log. Retrying…",
                (_, _, true, true) => "还没有记录任何步骤",
                (_, _, false, true) => "没有记录到步骤",
                (_, _, true, false) => "No steps recorded yet",
                _ => "No steps recorded",
            };
            body = body.child(
                div()
                    .text_size(px(12.))
                    .text_color(p.tertiary())
                    .child(text),
            );
        }
        let size = w.viewport_size();
        let list = div()
            .id("subagent-log")
            .size_full()
            .map(column::vertical)
            .track_scroll(&s.scroll)
            .child(body.child(div().h(px(12.))));
        let scroll = s.scroll.clone();
        let jump = div()
            .id("subagent-jump")
            .absolute()
            .bottom(px(14.))
            .right(px(14.))
            .size(px(26.))
            .rounded_full()
            .flex()
            .items_center()
            .justify_center()
            .border_1()
            .border_color(c.border)
            .bg(p.raised())
            .child(paging::arrow(true, p.muted, 0.92))
            .on_click(cx.listener(move |_, _, _, cx| {
                scroll.scroll_to_bottom();
                cx.notify()
            }));
        let panel = div()
            .id("subagent-sheet")
            .occlude()
            .flex()
            .flex_col()
            .w((size.width - px(48.)).min(px(820.)))
            .h((size.height - px(64.)).min(px(700.)))
            .rounded(px(14.))
            .overflow_hidden()
            .shadow_lg()
            .bg(p.canvas)
            .border_1()
            .border_color(c.border)
            .child(header)
            .child(div().relative().flex_1().min_h_0().child(list).child(jump));
        Some(
            div()
                .id("subagent-layer")
                .absolute()
                .inset_0()
                .occlude()
                .bg(hsla(0., 0., 0., if c.dark { 0.38 } else { 0.18 }))
                .opacity(alpha)
                .pb(px(18. * (1. - alpha)))
                .flex()
                .items_center()
                .justify_center()
                .child(panel)
                .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                .into_any_element(),
        )
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn task_toggle_point(&self) -> (f32, f32) {
        let p = self.thread.child.toggle.get().unwrap().center();
        (p.x.into(), p.y.into())
    }
    pub(in crate::workspace_view) fn subagent_sample(
        &self,
    ) -> (bool, bool, bool, bool, String, usize) {
        let s = &self.thread.child;
        (
            s.open(),
            s.view.found,
            s.view.running,
            s.expanded,
            s.title().into(),
            s.view.messages.len(),
        )
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn task_is_literal_and_the_latest_description_wins() {
        let mut sheet = Sheet {
            fallback: "Inspect".to_string(),
            ..Default::default()
        };
        assert_eq!(sheet.title(), "Inspect");
        sheet.apply(TranscriptView {
            messages: vec![Message {
                id: "1".into(),
                text: "**literal**".into(),
                role: Role::User,
                images: vec![],
            }],
            title: "Inspect window".to_owned(),
            ..Default::default()
        });
        assert_eq!(sheet.title(), "Inspect window");
        assert_eq!(sheet.timeline.docs[0].pieces[0].text, "**literal**");
    }
}
