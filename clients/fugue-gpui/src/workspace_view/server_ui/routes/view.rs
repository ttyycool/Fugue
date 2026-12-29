use super::*;

const CONNECT: &str =
    "Connect a Feishu bot above to configure session default groups and tab topic routing.";
const PAUSED: &str = "Feishu bridge is paused. Enable Feishu above to edit routes; saved routes are shown read-only.";
const EMPTY: &str = "No available groups loaded. Existing routes can still be reset to Direct Message or refreshed.";
const DIRECT: &str = "Direct Message (Default)";
const COMMANDS: [&str; 3] = [
    "--feishu-chat oc_GROUP",
    "--no-feishu-route",
    "fugue feishu route",
];

#[derive(Clone)]
enum Click {
    Open,
    Close,
    Refresh,
    Clear,
    Filter(bool),
    Collapse,
    Toggle(String),
    Dismiss,
    ExplainFlat(String),
    Choose(Option<Chat>),
    Apply(String),
    Copy(&'static str),
}

fn destination_icon(chat: Option<&Chat>, ink: gpui::Hsla) -> impl IntoElement {
    let topic = chat.is_some_and(|c| c.chat_mode == "topic");
    let group = chat.is_some();
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let p = |x, y| b.origin + gpui::point(px(x), px(y));
            let mut path = gpui::PathBuilder::stroke(px(1.1));
            if topic {
                path.move_to(p(1., 2.));
                for (x, y) in [
                    (9., 2.),
                    (9., 7.5),
                    (5., 7.5),
                    (2.5, 9.5),
                    (2.5, 7.5),
                    (1., 7.5),
                ] {
                    path.line_to(p(x, y));
                }
                path.close();
                path.move_to(p(10., 4.));
                for (x, y) in [
                    (12., 4.),
                    (12., 10.),
                    (11., 10.),
                    (11., 11.5),
                    (8.5, 10.),
                    (6., 10.),
                    (6., 8.5),
                ] {
                    path.line_to(p(x, y));
                }
            } else {
                let x = if group { 4. } else { 6.5 };
                path.move_to(p(x, 1.5));
                path.curve_to(p(x + 2., 3.7), p(x + 2., 1.5));
                path.curve_to(p(x, 6.), p(x + 2., 6.));
                path.curve_to(p(x - 2., 3.7), p(x - 2., 6.));
                path.curve_to(p(x, 1.5), p(x - 2., 1.5));
                path.move_to(p(x - 3.5, 11.));
                path.curve_to(p(x, 7.5), p(x - 3.5, 7.5));
                path.curve_to(p(x + 3.5, 11.), p(x + 3.5, 7.5));
                path.close();
                if group {
                    path.move_to(p(8., 2.));
                    path.curve_to(p(8., 6.), p(12., 4.));
                    path.move_to(p(8.5, 7.5));
                    path.curve_to(p(12., 11.), p(12., 7.5));
                    path.line_to(p(9., 11.));
                }
            }
            if let Ok(shape) = path.build() {
                w.paint_path(shape, ink);
            }
        },
    )
    .size(px(13.))
    .flex_shrink_0()
}

impl Snapshot {
    fn warning(&self) -> Option<&'static str> {
        if !self.configured {
            Some(CONNECT)
        } else if !self.editable {
            Some(PAUSED)
        } else if self.chats.is_empty() {
            Some(EMPTY)
        } else {
            None
        }
    }
}

impl FugueWorkspace {
    fn route_click(&mut self, action: Click, cx: &mut Context<Self>) {
        let s = &mut self.services;
        let r = &mut s.routes;
        match action {
            Click::Open => {
                let Some(data) = r.data.as_ref().filter(|d| d.configured) else {
                    return;
                };
                let refresh = data.editable && data.chats.is_empty();
                r.open = true;
                r.transition = Some((Instant::now(), r.progress));
                r.query.clear();
                r.routed = false;
                r.collapsed.clear();
                r.reset_scroll();
                self.search.blur();
                s.blur();
                s.form_lines[Field::RouteFilter as usize] = Default::default();
                if refresh {
                    self.request_routes(Request::Refresh, cx);
                }
            }
            Click::Close => {
                r.open = false;
                r.transition = Some((Instant::now(), r.progress));
                r.notice = None;
                s.blur();
            }
            Click::Copy(command) => {
                cx.write_to_clipboard(gpui::ClipboardItem::new_string(command.into()));
                let stamp = (command, Instant::now());
                r.copied = Some(stamp);
                cx.spawn(async move |weak, cx| {
                    cx.background_executor()
                        .timer(Duration::from_millis(1500))
                        .await;
                    let _ = weak.update(cx, |v, cx| {
                        if v.services.routes.copied == Some(stamp) {
                            v.services.routes.copied = None;
                            cx.notify();
                        }
                    });
                })
                .detach();
            }
            Click::Refresh => self.request_routes(Request::Refresh, cx),
            Click::Dismiss => r.notice = None,
            Click::ExplainFlat(label) => {
                r.notice = Some((substitute(self.prefs.language.text("Bound to flat group \"%@\" (highest priority). Send /unbind there before routing topics."), &[&label]),true));
            }
            Click::Filter(routed) => {
                r.routed = routed;
                r.reset_scroll();
            }
            Click::Clear => {
                r.query.clear();
                r.reset_scroll();
                s.focus = Some(Field::RouteFilter);
                s.form_lines[Field::RouteFilter as usize].focus("", false);
            }
            Click::Toggle(id) => {
                if !r.collapsed.remove(&id) {
                    r.collapsed.insert(id);
                }
            }
            Click::Collapse => {
                let groups = r.groups(&self.sessions);
                if groups.iter().all(|g| r.collapsed.contains(&g.id)) {
                    r.collapsed.clear();
                } else {
                    r.collapsed = groups.into_iter().map(|g| g.id).collect();
                }
                r.reset_scroll();
            }
            Click::Choose(chat) => {
                if let Some(p) = r.picker.take() {
                    self.request_routes(Request::Change(p.target, chat), cx);
                }
            }
            Click::Apply(id) => self.request_routes(Request::Apply(id), cx),
        }
        cx.notify();
    }

    pub(in crate::workspace_view::server_ui) fn route_key(
        &mut self,
        key: &gpui::Keystroke,
        cx: &mut Context<Self>,
    ) -> bool {
        let s = &mut self.services;
        if !s.routes.open {
            return true;
        }
        if let Some(p) = &mut s.routes.picker {
            let chats = &s.routes.data.as_ref().unwrap().chats;
            let n = chats.len() + 1;
            match key.key.as_str() {
                "escape" | "tab" => s.routes.dismiss_menu(),
                "enter" => {
                    let choice = p.index.checked_sub(1).and_then(|i| chats.get(i)).cloned();
                    if p.index == 0 || choice.is_some() {
                        self.route_click(Click::Choose(choice), cx);
                    } else {
                        s.routes.dismiss_menu();
                    }
                }
                "up" | "down" | "home" | "end" => {
                    p.index = match key.key.as_str() {
                        "up" => (p.index + n - 1) % n,
                        "down" => (p.index + 1) % n,
                        "home" => 0,
                        _ => n - 1,
                    };
                    p.scroll.scroll_to_item(p.index);
                }
                _ => {}
            }
        } else {
            match key.key.as_str() {
                "escape" => self.route_click(Click::Close, cx),
                "w" if key.modifiers.control => self.route_click(Click::Close, cx),
                "f" if key.modifiers.control => {
                    s.focus = Some(Field::RouteFilter);
                    s.form_lines[Field::RouteFilter as usize].focus(&s.routes.query, true);
                }
                "tab" => {
                    if s.focus.is_some() {
                        s.blur();
                    } else {
                        s.focus = Some(Field::RouteFilter);
                        s.form_lines[Field::RouteFilter as usize].focus(&s.routes.query, false);
                    }
                }
                "enter" => (),
                _ => {
                    self.service_text_key(key, cx);
                }
            }
        }
        cx.notify();
        true
    }

    fn route_button(
        &self,
        id: impl Into<gpui::ElementId>,
        text: impl Into<gpui::SharedString>,
        action: Click,
        enabled: bool,
        primary: bool,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        div()
            .id(id)
            .flex()
            .items_center()
            .justify_center()
            .gap(px(5.))
            .h(px(24.))
            .px(px(10.))
            .rounded_full()
            .text_size(px(11.5))
            .whitespace_nowrap()
            .flex_shrink_0()
            .text_color(if primary {
                t.accent_on_solid
            } else {
                t.foreground
            })
            .bg(if primary {
                t.accent_solid
            } else {
                t.fg_alpha(0.065)
            })
            .when_else(
                enabled,
                |d| {
                    d.cursor_pointer()
                        .hover(|s| s.opacity(0.82))
                        .active(|s| s.opacity(0.60))
                        .on_click(cx.listener(move |v, _, _, cx| v.route_click(action.clone(), cx)))
                },
                |d| d.opacity(0.45),
            )
            .child(text.into())
    }

    pub(in crate::workspace_view::server_ui) fn routing_card(
        &self,
        cx: &Context<Self>,
    ) -> Option<gpui::Div> {
        if self.search.server_only {
            return None;
        }
        let t = self.theme();
        let r = &self.services.routes;
        let Some(data) = &r.data else {
            if let Some((error, _)) = &r.notice {
                return Some(self.anchor(
                    "feishu-topic-routing",
                    div().mt(px(12.)).child(self.detail(error.clone())),
                ));
            }
            return None;
        };
        let groups = r.groups(&self.sessions);
        let counts = Counts::of(&groups);
        let summary = substitute(
            self.tr("%d session defaults · %d / %d tabs routed"),
            &[
                &counts.defaults.to_string(),
                &counts.routed.to_string(),
                &counts.total.to_string(),
            ],
        );
        let header = div()
            .px(px(10.))
            .flex()
            .items_center()
            .justify_between()
            .child(
                div()
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(self.tr("Topic Routing")),
            )
            .child(self.detail(summary));
        let mut card = self.panel();
        if data.configured {
            let mut badges = div().flex().flex_wrap().gap(px(5.));
            for group in &groups {
                if let Some(chat) = &group.default {
                    badges = badges.child(
                        div()
                            .rounded(px(6.))
                            .border_1()
                            .border_color(t.fg_alpha(0.08))
                            .bg(t.fg_alpha(0.04))
                            .text_size(px(11.))
                            .px(px(6.))
                            .py(px(2.))
                            .max_w_full()
                            .truncate()
                            .child(format!("{} → {}", group.title, chat.label())),
                    );
                }
            }
            card = card.child(div().flex().gap(px(12.)).items_center().py(px(10.))
                .child(div().flex_1().min_w_0().text_size(px(12.5)).line_height(px(16.))
                    .child(self.tr("Set default Feishu groups for new tabs per session, or route open tabs individually. Unset tabs use Direct Message."))
                    .when(counts.defaults>0,|d|d.child(badges.mt(px(6.)))))
                .child(self.route_button("manage-routes",self.tr("Manage Topic Routing…"),Click::Open,true,true,cx)
                    .h(px(26.)).text_size(px(12.)).child(div().rounded_full().px(px(6.))
                        .text_size(px(10.5)).bg(gpui::white().opacity(0.22)).child(counts.routed.to_string()))));
        }
        if let Some(warning) = data.warning() {
            card = card.child(
                div()
                    .pb(px(10.))
                    .when(!data.configured, |d| d.pt(px(10.)))
                    .child(self.detail(self.tr(warning)).p(px(8.)).rounded(px(7.)).bg(
                        if data.configured {
                            gpui::hsla(0.095, 0.8, 0.55, 0.1)
                        } else {
                            t.fg_alpha(0.04)
                        },
                    )),
            );
        }
        let mut cli = div()
            .border_t_1()
            .border_color(t.fg_alpha(0.08))
            .flex()
            .flex_wrap()
            .items_center()
            .gap(px(6.))
            .py(px(8.))
            .child(self.detail(self.tr("CLI:")));
        for (i, cmd) in COMMANDS.into_iter().enumerate() {
            cli = cli.child(
                self.route_button(("route-command", i), cmd, Click::Copy(cmd), true, false, cx)
                    .rounded(px(5.))
                    .px(px(6.))
                    .h(px(20.))
                    .font_family("Consolas")
                    .text_size(px(10.5)),
            );
        }
        if let Some((cmd, _)) = r.copied {
            cli = cli.child(self.detail(substitute(self.tr("Copied: %@"), &[cmd])));
        }
        let body = div()
            .mt(px(14.))
            .child(header)
            .child(card.mt(px(10.)).child(cli));
        Some(self.anchor("feishu-topic-routing", body))
    }
}

impl FugueWorkspace {
    fn topic_picker(
        &self,
        target: Target,
        chat: Option<&Chat>,
        data: &Snapshot,
        cx: &Context<Self>,
    ) -> gpui::Stateful<gpui::Div> {
        let t = self.theme();
        let enabled = data.editable
            && self.services.routes.pending.is_none()
            && (chat.is_some() || !data.chats.is_empty());
        let selected = chat.map(|c| c.id.clone());
        let label = chat.map(Chat::label).unwrap_or(self.tr(DIRECT)).to_owned();
        div()
            .id(gpui::SharedString::from(format!("route-{target:?}")))
            .w(px(188.))
            .h(px(24.))
            .flex_shrink_0()
            .flex()
            .items_center()
            .px(px(8.))
            .gap(px(6.))
            .rounded(px(6.))
            .border_1()
            .border_color(t.fg_alpha(0.16))
            .bg(t.surface)
            .text_size(px(11.5))
            .text_color(if chat.is_some() {
                t.foreground
            } else {
                t.secondary
            })
            .child(destination_icon(chat, t.secondary))
            .child(div().flex_1().min_w_0().truncate().child(label))
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .text_color(t.tertiary)
                    .child(crate::chrome::chevron("up", 7.))
                    .child(crate::chrome::chevron("down", 7.)),
            )
            .when_else(
                enabled,
                |d| {
                    d.cursor_pointer()
                        .hover(move |d| d.border_color(t.accent_solid))
                        .on_mouse_down(
                            MouseButton::Left,
                            cx.listener(move |v, ev: &MouseDownEvent, _, cx| {
                                let s = &mut v.services;
                                s.blur();
                                let Some(data) = &s.routes.data else { return };
                                let index = data
                                    .chats
                                    .iter()
                                    .position(|c| Some(&c.id) == selected.as_ref())
                                    .map_or(0, |i| i + 1);
                                let scroll = gpui::ScrollHandle::new();
                                scroll.scroll_to_item(index);
                                s.routes.picker = Some(Picker {
                                    target: target.clone(),
                                    position: ev.position,
                                    index,
                                    selected: selected.clone(),
                                    scroll,
                                });
                                cx.stop_propagation();
                                cx.notify();
                            }),
                        )
                },
                |d| d.opacity(0.65),
            )
    }

    fn route_menu(&self, picker: &Picker, data: &Snapshot, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let height = ((data.chats.len().max(1) + 1) as f32 * 28. + 12.).min(290.);
        let limit = self.settings_split.popover_limit(285., height);
        let pos = picker.position;
        let anchor = data
            .chats
            .iter()
            .position(|c| Some(&c.id) == picker.selected.as_ref())
            .map_or(0, |i| i + 1);
        let mut menu = div()
            .id("routing-popup")
            .text_size(px(12.))
            .line_height(px(16.))
            .text_color(t.foreground)
            .absolute()
            .occlude()
            .left(px((f32::from(pos.x) - 120.).clamp(10., f32::from(limit.x))))
            .top(px((f32::from(pos.y) - 18. - 28. * anchor.min(8) as f32)
                .clamp(10., f32::from(limit.y))))
            .w(px(285.))
            .h(px(height))
            .overflow_y_scroll()
            .track_scroll(&picker.scroll)
            .p(px(5.))
            .bg(t.raised_surface)
            .rounded(px(12.))
            .border_1()
            .border_color(t.border)
            .shadow_lg();
        for (i, chat) in std::iter::once(None)
            .chain(data.chats.iter().map(Some))
            .enumerate()
        {
            let mut label = chat.map(Chat::label).unwrap_or(self.tr(DIRECT)).to_owned();
            if let Some(c) = chat {
                let mut tags = Vec::new();
                if c.chat_mode == "topic" {
                    tags.push(self.tr("Topic"));
                }
                if c.recent {
                    tags.push(self.tr("Recent"));
                }
                if !tags.is_empty() {
                    label.push_str(" · ");
                    label.push_str(&tags.join(", "));
                }
            }
            let selected = chat.map(|c| &c.id) == picker.selected.as_ref();
            let choice = chat.cloned();
            menu = menu.child(
                div()
                    .id(("route-option", i))
                    .h(px(28.))
                    .flex()
                    .items_center()
                    .rounded(px(7.))
                    .cursor_pointer()
                    .px(px(7.))
                    .when(i == picker.index, |d| {
                        d.bg(t.accent_solid).text_color(t.accent_on_solid)
                    })
                    .child(div().w(px(18.)).when_else(
                        selected,
                        |d| d.child("✓"),
                        |d| {
                            d.child(destination_icon(
                                chat,
                                if i == picker.index {
                                    t.accent_on_solid
                                } else {
                                    t.secondary
                                },
                            ))
                        },
                    ))
                    .child(div().flex_1().min_w_0().truncate().child(label))
                    .on_hover(cx.listener(move |v, over: &bool, _, cx| {
                        if *over {
                            if let Some(p) = &mut v.services.routes.picker {
                                p.index = i;
                                cx.notify();
                            }
                        }
                    }))
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |v, _, _, cx| {
                            cx.stop_propagation();
                            v.route_click(Click::Choose(choice.clone()), cx);
                        }),
                    ),
            );
        }
        if data.chats.is_empty() {
            menu = menu.child(
                div()
                    .px(px(7.))
                    .line_height(px(28.))
                    .text_color(t.tertiary)
                    .truncate()
                    .child(self.tr("No available groups (DMs & scheduled-task groups excluded)")),
            );
        }
        div()
            .absolute()
            .inset_0()
            .occlude()
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, _, _, cx| {
                    v.services.routes.dismiss_menu();
                    cx.stop_propagation();
                    cx.notify();
                }),
            )
            .child(menu)
    }

    fn route_group(
        &self,
        g: &Group,
        rows: &[&Row],
        data: &Snapshot,
        cx: &Context<Self>,
    ) -> gpui::Div {
        let t = self.theme();
        let r = &self.services.routes;
        let collapsed = r.query.trim().is_empty() && r.collapsed.contains(&g.id);
        let id = g.id.clone();
        let header = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .px(px(10.))
            .py(px(8.))
            .bg(t.fg_alpha(0.025))
            .child(
                div()
                    .id(gpui::SharedString::from(format!("collapse-{}", g.id)))
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .cursor_pointer()
                    .child(div().text_color(t.tertiary).child(crate::chrome::chevron(
                        if collapsed { "right" } else { "down" },
                        9.,
                    )))
                    .child(
                        div()
                            .min_w_0()
                            .truncate()
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(g.title.clone()),
                    )
                    .child(
                        div()
                            .bg(t.fg_alpha(0.06))
                            .rounded_full()
                            .px(px(6.))
                            .text_size(px(10.))
                            .child(rows.len().to_string()),
                    )
                    .on_click(
                        cx.listener(move |v, _, _, cx| {
                            v.route_click(Click::Toggle(id.clone()), cx)
                        }),
                    ),
            )
            .child(self.detail(self.tr("New tabs:")))
            .child(self.topic_picker(Target::Session(g.id.clone()), g.default.as_ref(), data, cx))
            .child(self.route_button(
                gpui::SharedString::from(format!("apply-{}", g.id)),
                self.tr("Apply to Existing"),
                Click::Apply(g.id.clone()),
                data.editable && r.pending.is_none() && g.different().next().is_some(),
                false,
                cx,
            ));
        let mut card = div()
            .rounded(px(11.))
            .overflow_hidden()
            .bg(t.fg_alpha(0.036))
            .border_1()
            .border_color(t.fg_alpha(0.085))
            .child(header);
        if collapsed {
            return card;
        }
        for row in rows {
            let (status, color) = match row.status {
                Status::Flat => ("Flat /bind", gpui::hsla(0.095, 0.75, 0.48, 1.)),
                Status::Pending => ("Waiting for agent", t.accent_solid),
                Status::Bound => ("Topic active", gpui::hsla(0.39, 0.6, 0.42, 1.)),
                Status::Direct => ("DM", t.tertiary),
            };
            let (badge, tint) = match row.agent {
                Some(Agent::Claude) => ("C", gpui::hsla(0.09, 0.92, 0.50, 1.)),
                Some(Agent::Codex) => ("X", gpui::hsla(0.49, 0.75, 0.43, 1.)),
                Some(Agent::Agy) => ("A", gpui::hsla(0.78, 0.65, 0.59, 1.)),
                Some(Agent::Cursor) => ("Cu", gpui::hsla(0.58, 0.85, 0.54, 1.)),
                Some(Agent::Traex) => ("T", gpui::hsla(0.65, 0.65, 0.60, 1.)),
                None => (">_", t.secondary),
            };
            let mut line = div()
                .flex()
                .gap(px(7.))
                .items_center()
                .py(px(7.))
                .pl(px(24.))
                .pr(px(10.))
                .border_t_1()
                .border_color(t.fg_alpha(0.08))
                .child(
                    div()
                        .size(px(18.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .bg(tint.opacity(0.15))
                        .text_color(tint)
                        .rounded(px(5.))
                        .font_family("Consolas")
                        .font_weight(FontWeight::BOLD)
                        .text_size(px(9.5))
                        .child(badge),
                )
                .child(div().min_w_0().truncate().child(row.title.clone()))
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap(px(4.))
                        .rounded_full()
                        .flex_shrink_0()
                        .px(px(6.))
                        .h(px(16.))
                        .text_size(px(10.))
                        .font_weight(FontWeight::MEDIUM)
                        .text_color(if row.status == Status::Direct {
                            t.secondary
                        } else {
                            color
                        })
                        .bg(match row.status {
                            Status::Flat => color.opacity(0.14),
                            Status::Pending => color.opacity(0.12),
                            Status::Bound => color.opacity(0.13),
                            Status::Direct => t.fg_alpha(0.06),
                        })
                        .when(matches!(row.status, Status::Pending | Status::Bound), |d| {
                            d.child(div().rounded_full().size(px(5.)).bg(
                                if row.status == Status::Pending {
                                    color.opacity(0.7)
                                } else {
                                    color
                                },
                            ))
                        })
                        .child(self.tr(status)),
                )
                .child(div().flex_1().min_w_0());
            if row.status == Status::Flat {
                let label = row.chat.as_ref().unwrap().label().to_owned();
                line = line.child(
                    div()
                        .id(gpui::SharedString::from(format!("flat-{}", row.id)))
                        .cursor_pointer()
                        .text_color(color)
                        .border_1()
                        .border_color(color.opacity(0.30))
                        .max_w(px(240.))
                        .flex_shrink_0()
                        .flex()
                        .items_center()
                        .gap(px(4.))
                        .text_size(px(11.))
                        .font_weight(FontWeight::MEDIUM)
                        .h(px(24.))
                        .px(px(8.))
                        .rounded(px(6.))
                        .bg(color.opacity(0.10))
                        .line_height(px(24.))
                        .truncate()
                        .child(
                            gpui::canvas(
                                |_, _, _| (),
                                move |b, _, w, _| {
                                    let p = |x, y| b.origin + gpui::point(px(x), px(y));
                                    let mut pin = gpui::PathBuilder::fill();
                                    pin.move_to(p(6., 0.));
                                    for (x, y) in [
                                        (10., 4.),
                                        (8.5, 4.),
                                        (6., 6.5),
                                        (6., 9.),
                                        (3.8, 6.8),
                                        (0., 10.),
                                        (3.2, 6.2),
                                        (1., 4.),
                                        (3.5, 4.),
                                        (6., 1.5),
                                    ] {
                                        pin.line_to(p(x, y));
                                    }
                                    pin.close();
                                    if let Ok(path) = pin.build() {
                                        w.paint_path(path, color);
                                    }
                                },
                            )
                            .size(px(10.)),
                        )
                        .child(
                            div()
                                .min_w_0()
                                .truncate()
                                .child(substitute(self.tr("Flat · %@"), &[&label])),
                        )
                        .on_click(cx.listener(move |v, _, _, cx| {
                            v.route_click(Click::ExplainFlat(label.clone()), cx)
                        })),
                );
            } else {
                line = line.child(self.topic_picker(
                    Target::Block(row.id.clone()),
                    row.chat.as_ref(),
                    data,
                    cx,
                ));
            }
            card = card.child(line);
        }
        card
    }

    pub(in crate::workspace_view) fn routing_sheet(
        &self,
        cx: &Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let r = &self.services.routes;
        if !r.visible() {
            return None;
        }
        let data = r.data.as_ref()?;
        let t = self.theme();
        let groups = r.groups(&self.sessions);
        let n = Counts::of(&groups);
        let summary = substitute(
            self.tr("%d sessions · %d open tabs (%d routed to groups)"),
            &[
                &groups.len().to_string(),
                &n.total.to_string(),
                &n.routed.to_string(),
            ],
        );
        let header = div()
            .flex()
            .items_center()
            .px(px(18.))
            .py(px(12.))
            .gap(px(10.))
            .flex_shrink_0()
            .child(
                div()
                    .size(px(28.))
                    .rounded(px(8.))
                    .bg(t.accent_alpha(0.14))
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_color(t.accent_solid)
                    .child(
                        gpui::canvas(
                            |_, _, _| (),
                            move |bounds, _, win, _| {
                                let vertex = |x, y| bounds.origin + gpui::point(px(x), px(y));
                                let mut path = gpui::PathBuilder::fill();
                                path.move_to(vertex(0., 6.));
                                path.line_to(vertex(15., 0.));
                                path.line_to(vertex(9., 15.));
                                path.line_to(vertex(6.5, 9.));
                                path.line_to(vertex(12.5, 2.5));
                                path.line_to(vertex(5.5, 8.5));
                                path.close();
                                if let Ok(p) = path.build() {
                                    win.paint_path(p, t.accent_solid);
                                }
                            },
                        )
                        .size(px(15.)),
                    ),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(
                        div()
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_size(px(14.))
                            .child(self.tr("Topic Routing")),
                    )
                    .child(self.detail(summary)),
            )
            .child(
                self.route_button(
                    "route-refresh",
                    self.tr("Refresh Groups"),
                    Click::Refresh,
                    data.editable && r.pending.is_none(),
                    false,
                    cx,
                )
                .child(if r.pending.is_some() { "…" } else { "↻" }),
            );
        let focus = self.services.focus == Some(Field::RouteFilter);
        let input = div()
            .id("route-filter")
            .flex_1()
            .min_w_0()
            .flex()
            .items_center()
            .h(px(26.))
            .px(px(8.))
            .gap(px(6.))
            .cursor_text()
            .rounded(px(7.))
            .bg(t.surface)
            .border_1()
            .border_color(if focus {
                t.accent_solid
            } else {
                t.fg_alpha(0.15)
            })
            .child(div().flex_1().min_w_0().overflow_hidden().child(
                self.services.form_lines[Field::RouteFilter as usize].field(
                    &r.query,
                    self.tr("Filter sessions or tabs…"),
                    focus,
                    false,
                    false,
                    12.,
                    t,
                ),
            ))
            .when(!r.query.is_empty(), |d| {
                d.child(
                    self.route_button("route-clear", "×", Click::Clear, true, false, cx)
                        .size(px(16.))
                        .px(px(0.)),
                )
            })
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|v, e: &MouseDownEvent, _, cx| {
                    v.services.focus = Some(Field::RouteFilter);
                    let (line, value, _) = v.services.active_line().unwrap();
                    line.down(value, e);
                    cx.stop_propagation();
                    cx.notify();
                }),
            );
        let mut pills = div()
            .flex()
            .items_center()
            .p(px(2.))
            .gap(px(2.))
            .rounded(px(7.))
            .bg(t.fg_alpha(0.06));
        for (i, (label, count)) in [("All (%d)", n.total), ("Routed (%d)", n.routed + n.flat)]
            .into_iter()
            .enumerate()
        {
            let active = r.routed == (i == 1);
            pills = pills.child(
                self.route_button(
                    ("route-scope", i),
                    substitute(self.tr(label), &[&count.to_string()]),
                    Click::Filter(i == 1),
                    true,
                    false,
                    cx,
                )
                .rounded(px(6.))
                .h(px(22.))
                .bg(if active {
                    t.raised_surface
                } else {
                    t.fg_alpha(0.)
                }),
            );
        }
        let collapsed = groups.iter().all(|g| r.collapsed.contains(&g.id)) && !groups.is_empty();
        let bar = div()
            .flex()
            .items_center()
            .gap(px(9.))
            .px(px(16.))
            .py(px(9.))
            .flex_shrink_0()
            .border_y_1()
            .border_color(t.fg_alpha(0.1))
            .child(input)
            .child(pills)
            .child(self.route_button(
                "route-collapse",
                self.tr(if collapsed {
                    "Expand All"
                } else {
                    "Collapse All"
                }),
                Click::Collapse,
                !groups.is_empty(),
                false,
                cx,
            ));
        let mut list = div()
            .id("route-list")
            .min_h_0()
            .flex_1()
            .overflow_y_scroll()
            .track_scroll(&r.scroll)
            .px(px(16.))
            .py(px(12.))
            .when(!data.editable, |d| d.opacity(0.62));
        let mut found = false;
        for g in &groups {
            let rows = g.filtered(&r.query, r.routed);
            if rows.is_empty() && (!r.query.trim().is_empty() || r.routed) {
                continue;
            }
            let card = self.route_group(g, &rows, data, cx);
            list = list.child(card.when(found, |d| d.mt(px(10.))));
            found = true;
        }
        if !found {
            list = list.child(
                self.detail(self.tr("No matching sessions or tabs."))
                    .py(px(36.))
                    .text_center(),
            );
        }
        let footer = div().flex().items_center().gap(px(12.)).px(px(18.)).py(px(10.))
            .border_t_1().border_color(t.fg_alpha(0.1)).flex_shrink_0()
            .child(self.detail(self.tr("Tip: Changing a session's default only affects future tabs; click \"Apply to Existing\" to sync open ones.")).flex_1())
            .child(self.route_button("route-close",self.tr("Close"),Click::Close,true,true,cx).px(px(16.)));
        let mut dialog = div()
            .relative()
            .bottom(px(18. * (1. - r.progress)))
            .opacity(r.progress)
            .w(px(710.))
            .max_w_full()
            .h_full()
            .max_h(px(590.))
            .rounded(px(14.))
            .shadow_lg()
            .overflow_hidden()
            .border_1()
            .border_color(t.fg_alpha(0.14))
            .bg(t.window_surface)
            .text_color(t.foreground)
            .text_size(px(12.))
            .line_height(px(16.))
            .flex()
            .flex_col()
            .child(header)
            .child(bar);
        if let Some((message, error)) = r
            .notice
            .as_ref()
            .map(|(s, e)| (s.as_str(), *e))
            .or_else(|| data.warning().map(|s| (self.tr(s), false)))
        {
            dialog = dialog.child(
                div()
                    .mx(px(16.))
                    .mt(px(10.))
                    .rounded(px(7.))
                    .p(px(8.))
                    .flex()
                    .flex_shrink_0()
                    .items_center()
                    .gap(px(6.))
                    .bg(if error {
                        gpui::hsla(0., 0.7, 0.5, 0.1)
                    } else {
                        t.fg_alpha(0.045)
                    })
                    .child(self.detail(message.to_owned()).flex_1().line_clamp(3))
                    .when(r.notice.is_some(), |d| {
                        d.child(self.route_button(
                            "route-dismiss",
                            self.tr("Dismiss"),
                            Click::Dismiss,
                            true,
                            false,
                            cx,
                        ))
                    }),
            );
        }
        Some(
            div()
                .absolute()
                .inset_0()
                .occlude()
                .bg(gpui::black().opacity(0.24 * r.progress))
                .flex()
                .items_center()
                .justify_center()
                .py(px(12.))
                .child(dialog.child(list).child(footer))
                .when_some(r.picker.as_ref(), |d, p| {
                    d.child(self.route_menu(p, data, cx))
                })
                .when(!r.open, |d| d.child(div().absolute().inset_0().occlude()))
                .into_any_element(),
        )
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) async fn exercise_routes(
        view: &gpui::WeakEntity<Self>,
        cx: &mut gpui::AsyncWindowContext,
    ) {
        use visual_tests::{capture, own_handle, LightTarget};
        let executor = cx.background_executor().clone();
        let wait = |ms| executor.timer(Duration::from_millis(ms));
        executor
            .spawn(async {
                let (_server, client) = visual_tests::tray_server();
                assert!(client.fetch_info().unwrap().feishu_routes);
                let data: Snapshot = serde_json::from_value(
                    client.call_rpc("feishu.routes.get", json!({})).unwrap(),
                )
                .unwrap();
                assert!(!data.editable && data.routes.is_empty());
                eprintln!("Checked the isolated server's route feature and snapshot");
            })
            .await;
        view.update_in(cx, |v, _, cx| {
            v.prefs.follow_system = false;
            v.prefs.dark_mode = false;
            v.prefs.language = Language::English;
            v.overlay = ActiveOverlay::Settings(Some(SettingsTab::Integrations));
            cx.notify();
        })
        .unwrap();
        wait(650).await;
        let handle = view
            .update_in(cx, |v, _, cx| {
                v.fixture_service_page("settings-integrations-feishu-top", cx);
                v.services.routes = Routes {
                    data: Some(preview_data()),
                    fixture: true,
                    ..Default::default()
                };
                v.search.target.set(Some("feishu-topic-routing"));
                cx.notify();
                v.settings_window.unwrap()
            })
            .unwrap();
        let (hwnd, target) = handle
            .update(cx, |_, w, _| (own_handle(w), LightTarget::new(w)))
            .unwrap();
        macro_rules! change {
            ($action:expr) => {{
                view.update_in(cx, |v, _, cx| {
                    let action: fn(&mut FugueWorkspace, &mut Context<FugueWorkspace>) = $action;
                    action(v, cx);
                    cx.notify();
                })
                .unwrap()
            }};
        }
        macro_rules! shot {
            ($name:literal) => {{
                wait(320).await;
                executor
                    .spawn(async move { capture(hwnd, concat!("routing-", $name)) })
                    .await;
            }};
        }
        macro_rules! key {
            ($key:literal) => {{
                gpui::AnyWindowHandle::from(handle)
                    .update(cx, |_, w, cx| {
                        w.dispatch_keystroke(gpui::Keystroke::parse($key).unwrap(), cx)
                    })
                    .unwrap();
                wait(100).await;
            }};
        }
        shot!("card");
        change!(|v, _| {
            assert_eq!(v.search.target.get(), None);
            assert!(v.services.scroll.offset().y < px(-250.));
        });
        target.click(612., 466.);
        shot!("sheet");
        change!(|v, _| assert!(v.services.routes.open));
        target.click(145., 94.);
        wait(180).await;
        change!(|v, _| {
            assert!(v.services.focus == Some(Field::RouteFilter));
            v.services.insert("flat-bound");
            assert!(v.search.query.is_empty());
        });
        shot!("filter");
        key!("ctrl-a");
        key!("backspace");
        change!(|v, cx| {
            assert!(v.services.routes.query.is_empty());
            v.route_click(Click::Filter(true), cx);
        });
        shot!("routed");
        change!(|v, cx| v.route_click(Click::Collapse, cx));
        shot!("collapsed");
        target.click(138., 92.);
        wait(150).await;
        change!(|v, _| v.services.insert("flat-bound"));
        shot!("expanded-search");
        change!(|v, cx| {
            v.route_click(Click::Clear, cx);
            v.route_click(Click::Collapse, cx);
            v.route_click(Click::Filter(false), cx);
        });
        wait(200).await;
        target.click(601., 265.);
        wait(180).await;
        change!(|v, cx| {
            assert!(v
                .services
                .routes
                .notice
                .as_ref()
                .unwrap()
                .0
                .contains("/unbind"));
            v.route_click(Click::Dismiss, cx);
        });
        wait(180).await;
        target.click(478., 149.);
        shot!("picker");
        change!(|v, _| assert!(matches!(
            v.services.routes.picker.as_ref().map(|p| &p.target),
            Some(Target::Session(_))
        )));
        key!("home");
        key!("down");
        key!("down");
        key!("enter");
        shot!("default");
        change!(|v, cx| {
            let g = v.services.routes.groups(&v.sessions).pop().unwrap();
            assert_eq!(g.default.unwrap().id, "oc_preview_personal");
            assert_eq!(g.tabs[0].status, Status::Direct);
            assert_eq!(g.tabs[1].status, Status::Bound);
            v.route_click(Click::Apply(g.id), cx);
        });
        shot!("applied");
        change!(|v, cx| {
            let g = v.services.routes.groups(&v.sessions).pop().unwrap();
            assert_eq!(g.tabs[0].status, Status::Pending);
            assert_eq!(g.tabs[1].status, Status::Pending);
            assert_eq!(g.tabs[2].status, Status::Flat);
            v.request_routes(Request::Change(Target::Block("direct".into()), None), cx);
            v.prefs.dark_mode = true;
        });
        shot!("dark");
        change!(|v, _| {
            let r = &mut v.services.routes;
            assert_eq!(r.groups(&v.sessions)[0].tabs[0].status, Status::Direct);
            r.notice = None;
            r.data.as_mut().unwrap().editable = false;
            v.prefs.language = Language::SimplifiedChinese;
        });
        shot!("paused");
        change!(|v, _| {
            let d = v.services.routes.data.as_mut().unwrap();
            d.editable = true;
            d.chats.clear();
            v.prefs.dark_mode = false;
        });
        shot!("empty");
        target.click(610., 262.);
        shot!("reset-menu");
        change!(|v, _| assert!(
            matches!(v.services.routes.picker.as_ref().map(|p|&p.target),Some(Target::Block(id)) if id=="routed")
        ));
        key!("escape");
        change!(|v, _| assert!(v.services.routes.open && v.services.routes.picker.is_none()));
        target.click(646., 43.);
        wait(160).await;
        change!(|v, _| assert_eq!(v.services.routes.data.as_ref().unwrap().chats.len(), 4));
        key!("escape");
        wait(250).await;
        change!(|v, _| {
            assert!(!v.services.routes.visible() && v.settings_window.is_some());
            let d = v.services.routes.data.as_mut().unwrap();
            d.configured = false;
            d.editable = false;
            v.services.scroll.scroll_to_bottom();
        });
        shot!("offline");
        eprintln!("Routing sheet checked search, filters, defaults, flat exclusions, reset, paused state and Escape");
    }
}
