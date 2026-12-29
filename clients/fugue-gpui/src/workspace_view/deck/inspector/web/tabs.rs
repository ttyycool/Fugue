//! DeckWebPageTabsBar and the user-controlled browser activity banner.
use super::*;
impl Agents {
    pub(super) fn browser_tabs(
        &self,
        p: Palette,
        c: Colors,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let pages = &self.inspector.preview.web;
        if pages.models.len() <= 1 && !pages.models.iter().any(|item| item.ephemeral) {
            return None;
        }
        let zh = self.language.is_chinese();
        let mut row = div()
            .id("browser-pages")
            .flex()
            .w_full()
            .h(px(27.))
            .flex_shrink_0()
            .gap(px(5.))
            .px(px(10.))
            .pb(px(5.))
            .track_scroll(&pages.scroll)
            .overflow_x_scroll();
        for (index, item) in pages.models.iter().enumerate() {
            let id = item.id.clone();
            let selected = pages.active.as_ref() == Some(&id);
            row = row.child(
                div()
                    .id(("web-page", index))
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap(px(4.))
                    .h(px(22.))
                    .px(px(8.))
                    .rounded_full()
                    .border_1()
                    .border_color(if selected {
                        c.blue.opacity(0.45)
                    } else {
                        c.border
                    })
                    .bg(if selected {
                        c.blue.opacity(0.10)
                    } else {
                        c.card
                    })
                    .text_color(if selected { c.blue } else { p.muted })
                    .font_weight(if selected {
                        FontWeight::SEMIBOLD
                    } else {
                        FontWeight::NORMAL
                    })
                    .whitespace_nowrap()
                    .text_size(px(10.5))
                    .line_height(px(14.))
                    .child(div().font_family("Consolas").child(id.clone()))
                    .when(item.ephemeral, |v| {
                        v.child(
                            div()
                                .text_size(px(9.))
                                .font_weight(FontWeight::MEDIUM)
                                .text_color(c.weak)
                                .child(if zh { "无痕" } else { "Private" }),
                        )
                    })
                    .occlude()
                    .on_click(cx.listener(move |v, _, _, cx| {
                        let i = &mut v.inspector;
                        i.blur();
                        i.preview.web.select(&id);
                        i.address = Draft::filter();
                        i.sync_address();
                        cx.notify()
                    })),
            );
        }
        Some(row.into_any_element())
    }
    #[cfg(windows)]
    pub(in crate::workspace_view::deck::inspector) fn browser_notices(
        &self,
        width: f32,
        p: Palette,
        c: Colors,
        w: &Window,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let activity = self.browser_banner(p, c, cx)?;
        let Some((ticket, domain)) = self.inspector.control.prompt() else {
            return Some(activity);
        };
        let zh = self.language.is_chinese();
        let amber = Hsla::from(rgb(if self.theme.dark { 0xfbbf24 } else { 0xb45309 }));
        let message = if zh {
            format!("Agent 请求访问外部域名 {domain}")
        } else {
            format!("Agent requests access to {domain}")
        };
        let theme = self.theme;
        let mut font = w.text_style().font();
        font.weight = FontWeight::MEDIUM;
        let available = (width - if zh { 174. } else { 220. }).max(48.);
        let label = caption::middle_with_font(w, &message, 11., available, font);
        let pill = |name: &'static str, text: &'static str, color: Hsla| {
            div()
                .id(name)
                .flex_none()
                .rounded_full()
                .px(px(8.))
                .py(px(3.))
                .text_size(px(10.5))
                .line_height(px(14.))
                .font_weight(FontWeight::SEMIBOLD)
                .text_color(color)
                .bg(color.opacity(0.14))
                .hover(move |s| s.bg(color.opacity(0.22)))
                .child(text)
                .occlude()
        };
        let bar = div()
            .w_full()
            .h(px(32.))
            .flex_shrink_0()
            .px(px(10.))
            .flex()
            .items_center()
            .gap(px(8.))
            .bg(amber.opacity(0.12))
            .child(half_shield(amber))
            .child(
                div()
                    .id(gpui::ElementId::Name(
                        format!("agent-domain-{ticket}-{zh}").into(),
                    ))
                    .flex_1()
                    .min_w_0()
                    .whitespace_nowrap()
                    .overflow_hidden()
                    .text_size(px(11.))
                    .line_height(px(15.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(p.ink)
                    .child(label)
                    .tooltip(move |_, cx| update_notice::detail(message.clone(), theme, cx)),
            )
            .child(
                pill(
                    "agent-domain-yes",
                    if zh {
                        "允许并记住"
                    } else {
                        "Allow & remember"
                    },
                    c.blue,
                )
                .on_click(cx.listener(move |v, _, w, cx| v.decide_browser(ticket, true, w, cx))),
            )
            .child(
                pill("agent-domain-no", if zh { "拒绝" } else { "Deny" }, c.red).on_click(
                    cx.listener(move |v, _, w, cx| v.decide_browser(ticket, false, w, cx)),
                ),
            );
        Some(
            div()
                .w_full()
                .flex_none()
                .flex()
                .flex_col()
                .child(bar)
                .child(activity)
                .into_any_element(),
        )
    }
    #[cfg(windows)]
    fn browser_banner(
        &self,
        p: Palette,
        c: Colors,
        cx: &mut Context<Self>,
    ) -> Option<gpui::AnyElement> {
        let control = &self.inspector.control;
        let stopped = control.stopped;
        let zh = self.language.is_chinese();
        let (message, label) = if stopped {
            if zh {
                ("已停止 Agent 浏览器操作".into(), "允许继续")
            } else {
                ("Agent browser actions stopped".into(), "Allow again")
            }
        } else {
            let step = control.step(zh)?;
            if zh {
                (format!("Agent 正在操作浏览器 · {step}"), "停止")
            } else {
                (format!("Agent using browser · {step}"), "Stop")
            }
        };
        let color = if stopped { c.blue } else { c.red };
        Some(
            div()
                .w_full()
                .flex_shrink_0()
                .h(px(32.))
                .flex()
                .items_center()
                .gap(px(8.))
                .px(px(10.))
                .bg(if stopped {
                    c.card
                } else {
                    c.blue.opacity(0.07)
                })
                .child(
                    div()
                        .flex_none()
                        .size(px(7.))
                        .rounded_full()
                        .bg(if stopped { c.weak } else { c.blue }),
                )
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .truncate()
                        .text_size(px(11.))
                        .text_color(p.ink)
                        .font_weight(FontWeight::MEDIUM)
                        .child(message),
                )
                .child(
                    div()
                        .id("web-stop-agent")
                        .flex_none()
                        .rounded_full()
                        .text_size(px(10.5))
                        .font_weight(FontWeight::SEMIBOLD)
                        .line_height(px(14.))
                        .text_color(color)
                        .bg(color.opacity(0.14))
                        .px(px(8.))
                        .py(px(3.))
                        .child(label)
                        .occlude()
                        .on_click(cx.listener(|v, _, _, cx| {
                            v.inspector.control.toggle();
                            cx.notify();
                        })),
                )
                .into_any_element(),
        )
    }
}

#[cfg(windows)]
fn half_shield(ink: Hsla) -> impl IntoElement {
    gpui::canvas(
        |_, _, _| (),
        move |b, _, w, _| {
            let at = |x, y| b.origin + gpui::point(px(x), px(y));
            for solid in [false, true] {
                let mut path = if solid {
                    gpui::PathBuilder::fill()
                } else {
                    gpui::PathBuilder::stroke(px(1.1))
                };
                path.move_to(at(6., 0.9));
                path.line_to(at(1., 2.7));
                path.line_to(at(1., 6.));
                path.curve_to(at(6., 12.), at(1., 9.5));
                if !solid {
                    path.curve_to(at(11., 6.), at(11., 9.5));
                    path.line_to(at(11., 2.7));
                }
                path.close();
                if let Ok(p) = path.build() {
                    w.paint_path(p, ink);
                }
            }
        },
    )
    .w(px(12.))
    .h(px(13.))
    .flex_none()
}
