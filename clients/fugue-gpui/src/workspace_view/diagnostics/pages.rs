use super::*;
use gpui::Div;

impl Diagnostics {
    fn section(&self, title: &'static str) -> Div {
        div()
            .flex()
            .items_center()
            .mt(px(24.))
            .mb(px(9.))
            .px(px(10.))
            .gap(px(6.))
            .child(
                div()
                    .flex_1()
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(self.tr(title)),
            )
    }
    fn card(&self) -> Div {
        div()
            .rounded(px(11.))
            .px(px(10.))
            .bg(self
                .theme
                .foreground
                .opacity(if self.theme.dark { 0.06 } else { 0.04 }))
    }
    fn button(
        &self,
        id: &'static str,
        label: &'static str,
        enabled: bool,
        primary: bool,
        cx: &Context<Self>,
        on_click: impl Fn(&mut Self, &mut Context<Self>) + 'static,
    ) -> impl IntoElement {
        let t = self.theme;
        div()
            .id(id)
            .rounded(px(7.))
            .flex()
            .items_center()
            .justify_center()
            .h(px(24.))
            .px(px(10.))
            .text_size(px(12.))
            .whitespace_nowrap()
            .flex_shrink_0()
            .bg(if primary { t.accent_solid } else { t.surface })
            .text_color(if primary {
                t.accent_on_solid
            } else {
                t.foreground
            })
            .border_1()
            .border_color(t.border_alpha(0.4))
            .when(enabled, |d| {
                d.cursor_pointer()
                    .hover(move |s| {
                        s.bg(if primary {
                            t.accent_solid.opacity(0.86)
                        } else {
                            t.hover_fill()
                        })
                    })
                    .active(|s| s.opacity(0.7))
                    .on_click(cx.listener(move |v, e: &gpui::ClickEvent, _, cx| {
                        // GPUI can pair a pending left down with an unrelated
                        // mouse-up. Never run a server command on that release.
                        if let gpui::ClickEvent::Mouse(click) = e {
                            if click.down.button != MouseButton::Left || click.up.button != MouseButton::Left {
                                return;
                            }
                        }
                        on_click(v, cx);
                    }))
            })
            .when(!enabled, |d| d.opacity(0.4))
            .child(self.tr(label))
    }
    fn row(&self, cx: &Context<Self>, key: &'static str, value: String, copy: bool) -> Div {
        let t = self.theme;
        let web = matches!(key, "Mobile Web" | "Phone Pairing");
        let explanation = key == "Phone Pairing" && !copy;
        let display = if web && copy {
            pairing::display_address(&value)
        } else {
            value.clone()
        };
        // The text surface, hover help and keyboard selection share the
        // displayed address. Only the explicit URL buttons use its query.
        let copy_tip = self.tr("Copy %@").replace("%@", self.tr(key));
        let mobile = value.clone();
        div()
            .min_h(px(39.))
            .flex()
            .items_center()
            .gap(px(9.))
            .border_b_1()
            .border_color(t.border_alpha(0.32))
            .child(
                div()
                    .text_color(t.secondary)
                    .whitespace_nowrap()
                    .child(self.tr(key)),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .text_right()
                    .when_else(
                        explanation,
                        |d| d.py(px(8.)),
                        |d| d.whitespace_nowrap().overflow_hidden().text_ellipsis(),
                    )
                    .when_else(
                        copy,
                        |d| d.child(self.selectable(key, &display, cx)),
                        |d| d.child(display.clone()),
                    ),
            )
            .when(
                key == "Mobile Web"
                    && (mobile.starts_with("http://") || mobile.starts_with("https://")),
                |d| {
                    d.child(
                        div()
                            .id("mobile-open")
                            .cursor_pointer()
                            .hover(|s| s.opacity(0.8))
                            .active(|s| s.opacity(0.5))
                            .text_color(t.accent_solid)
                            .child(self.tr("Open"))
                            .on_click(move |_, _, cx| cx.open_url(&mobile)),
                    )
                },
            )
            .when(copy, |d| {
                d.child(
                    div()
                        .id(key)
                        .tooltip(move |_, cx| update_notice::detail(copy_tip.clone(), t, cx))
                        .cursor_pointer()
                        .active(|s| s.opacity(0.6))
                        .size(px(22.))
                        .flex()
                        .items_center()
                        .justify_center()
                        .rounded(px(5.))
                        .hover(move |s| s.bg(t.hover_fill()))
                        .text_color(t.secondary)
                        .child(
                            div()
                                .relative()
                                .size(px(15.))
                                .child(
                                    div()
                                        .absolute()
                                        .top_0()
                                        .left_0()
                                        .h(px(11.))
                                        .w(px(9.))
                                        .rounded(px(2.))
                                        .border_1()
                                        .border_color(t.secondary),
                                )
                                .child(
                                    div()
                                        .absolute()
                                        .bottom_0()
                                        .right_0()
                                        .h(px(11.))
                                        .w(px(9.))
                                        .rounded(px(2.))
                                        .bg(t.window_surface)
                                        .border_1()
                                        .border_color(t.secondary),
                                ),
                        )
                        .on_click(move |_, _, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(value.clone()))
                        }),
                )
            })
    }
    fn status(&self, indicator: Indicator, title: &'static str, subtitle: String) -> Div {
        div()
            .flex()
            .gap(px(9.))
            .items_center()
            .flex_1()
            .min_w_0()
            .child(indicator.icon(
                self.theme.secondary,
                if self.motion == Motion::Off || crate::config::reduce_motion() {
                    0.
                } else {
                    self.busy_since.elapsed().as_secs_f32() * 6.
                },
            ))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(
                        div()
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr(title)),
                    )
                    .when(!subtitle.is_empty(), |d| {
                        d.child(
                            div()
                                .text_size(px(11.))
                                .text_color(self.theme.secondary)
                                .child(subtitle),
                        )
                    }),
            )
    }
    pub(super) fn server(&self, cx: &Context<Self>) -> Div {
        let s = &self.snapshot;
        let info = &s.info;
        let num = |k: &str| info[k].as_u64().unwrap_or_default();
        let text = |k: &str| info[k].as_str().unwrap_or("—");
        let running = s.pid() != 0;
        let status = match self.busy {
            Some(Action::Start) => "Starting Fugue Server…",
            Some(Action::Restart | Action::Update) => "Restarting Fugue Server…",
            Some(Action::Stop) => "Stopping Fugue Server…",
            _ if running => "Fugue Server is running",
            _ if s.error.is_some() => "Fugue Server is unavailable",
            _ => "Fugue Server is stopped",
        };
        let indicator = Indicator::server(self.busy, running, s.error.is_some());
        let summary = if self.checking.is_some() {
            self.tr("Checking active terminals…").to_owned()
        } else if indicator == Indicator::Working {
            String::new()
        } else if running {
            format!(
                "v{} · PID {} · {} {} · {} {}",
                text("version"),
                s.pid(),
                num("session_count"),
                self.tr("sessions"),
                num("block_count"),
                self.tr("terminals")
            )
        } else {
            s.error.clone().unwrap_or_default()
        };
        let button = |a: Action, enabled: bool, primary| {
            self.button(
                a.label(),
                a.label(),
                self.busy.is_none() && self.checking.is_none() && enabled,
                primary,
                cx,
                move |v, cx| v.request(a, cx),
            )
        };
        let installed = self.service.exe.is_file();
        let header = self
            .card()
            .flex()
            .items_center()
            .gap(px(8.))
            .py(px(12.))
            .child(self.status(indicator, status, summary))
            .when(running && indicator != Indicator::Working, |d| {
                d.when(s.update.is_some(), |d| d.child(button(Action::Update, installed, true)))
                    .child(button(Action::Restart, installed, false))
                    .child(button(Action::Stop, true, false))
            })
            .when(!running && indicator != Indicator::Working, |d| {
                d.child(button(Action::Start, installed, s.error.is_none()))
            });
        let mut card = self.card();
        if running {
            card = card
                .child(self.row(
                    cx,
                    "Version",
                    format!("{} (protocol v{})", text("version"), num("protocol")),
                    true,
                ))
                .child(self.row(cx, "Process ID", s.pid().to_string(), true))
                .child(self.row(cx, "Uptime", runtime::uptime(num("uptime_seconds")), false))
                .child(self.row(
                    cx,
                    "Active",
                    format!(
                        "{} {} · {} {} · {} {}",
                        num("session_count"),
                        self.tr("sessions"),
                        num("window_count"),
                        self.tr("tabs"),
                        num("block_count"),
                        self.tr("terminals")
                    ),
                    false,
                ));
            if self.service.exe.is_file() {
                card = card.child(self.row(cx, "Binary", self.service.exe.display().to_string(), true));
            } else if let Some(exe) = info["executable"].as_str() {
                card = card.child(self.row(cx, "Binary", exe.into(), true));
            }
            for (key, field) in [
                ("Endpoint", "server_socket"),
                ("CLI Socket", "control_socket"),
                ("Settings Folder", "state_dir"),
                ("Mobile Web", "mobile_url"),
            ] {
                if let Some(v) = info[field].as_str() {
                    card = card.child(self.row(cx, key, v.into(), true));
                }
            }
            let (pair, copy) = pairing::phone(info, self.language);
            card = card
                .child(self.row(cx, "Phone Pairing", pair, copy))
                .child(self.row(cx, "Feishu", pairing::feishu(info, self.language), false));
        } else {
            card = card
                .child(self.row(cx, "Binary", self.service.exe.display().to_string(), true))
                .child(self.row(
                    cx,
                    "State Directory",
                    self.service.dir.display().to_string(),
                    true,
                ));
        }
        let empty = s.logs.is_empty();
        div()
            .child(header)
            .child(self.section(if running { "Server" } else { "Installation" }))
            .child(card)
            .child(
                self.section("Server Logs")
                    .child(self.button(
                        "refresh",
                        "Refresh",
                        self.busy.is_none(),
                        false,
                        cx,
                        |v, cx| {
                            v.error = None;
                            v.refresh(cx)
                        },
                    ))
                    .child(self.button("copy-log", "Copy", !empty, false, cx, |v, cx| {
                        cx.write_to_clipboard(ClipboardItem::new_string(v.snapshot.logs.clone()))
                    }))
                    .child(button(Action::Clear, !empty, false)),
            )
            .child(
                self.card().py(px(8.)).child(
                    div()
                        .id("log-scroll")
                        .p(px(6.))
                        .min_h(px(140.))
                        .max_h(px(240.))
                        .overflow_y_scroll()
                        .text_size(px(11.))
                        .line_height(px(15.))
                        .font_family("Consolas")
                        .text_color(if empty {
                            self.theme.secondary
                        } else {
                            self.theme.foreground
                        })
                        .when_else(
                            empty,
                            |d| d.child(self.tr("No server log output yet.")),
                            |d| d.child(self.selectable(selection::LOG, &s.logs, cx)),
                        ),
                ),
            )
    }
    pub(super) fn binary(&self, cx: &Context<Self>) -> Div {
        let ready = self.tools.ready;
        let installed = if ready {
            "Included Fugue ready"
        } else {
            "Included Fugue tools unavailable"
        };
        let hash = self
            .hash
            .clone()
            .unwrap_or_else(|| self.tr("Calculating…").into());
        div().child(self.card().py(px(13.)).child(self.status(if ready {Indicator::Ready} else {Indicator::Unavailable},installed,String::new())))
        .child(self.section("Installation")).child(self.card()
            .child(self.row(cx, "Kind",self.tr("Included with Fugue for Windows").into(),false))
            .child(self.row(cx, "Version",self.tools.version.clone(),true))
            .child(self.row(cx, "Final SHA-256",hash,self.hash.is_some())))
        .child(self.section("Support Bundle"))
        .child(self.card().py(px(10.))
            .child(div().flex().flex_wrap().gap(px(10.)).child(self.button("export","Export Redacted Diagnostics…",self.hash.is_some(),false,cx,|v,cx|v.export(false,cx)))
            .child(self.button("copy-report",if self.copied{"Copied"}else{"Copy Diagnostics"},self.hash.is_some(),false,cx,|v,cx|v.export(true,cx))))
            .child(div().mt(px(10.)).text_size(px(11.)).text_color(self.theme.secondary).child(self.tr("Includes version, memory, tool readiness and recent log locations. Messages, credentials and user paths are omitted."))))
    }
    pub(super) fn confirmation(&self, action: Action, progress: f32, cx: &Context<Self>) -> Div {
        let enabled = self.pending.is_some();
        let Some(sheet) = self.sheet.as_ref() else { return div() };
        let cancel_selected = sheet.cancel_selected;
        let detail = sheet.impact.detail(action, self.language);
        let rows = sheet.impact.lines(self.language);
        div()
            .absolute()
            .inset_0()
            .flex()
            .items_center()
            .justify_center()
            .opacity(progress.clamp(0., 1.))
            .bg(self.theme.dimmed_backdrop())
            .child(div().id("confirm-mask").absolute().inset_0().occlude())
            .child(
                div()
                    .relative()
                    .bottom(px(18. * (1. - progress)))
                    .w(px(346.))
                    .rounded(px(16.))
                    .bg(self.theme.raised_surface)
                    .p(px(18.))
                    .shadow_lg()
                    .child(
                        div()
                            .font_weight(FontWeight::SEMIBOLD)
                            .child(self.tr(match action {
                                Action::Stop => "Stop the Fugue Server?",
                                Action::Restart => "Restart the Fugue Server?",
                                Action::Update => "Update the Fugue Server?",
                                _ => unreachable!("only stopping or restarting can end terminals"),
                            })),
                    )
                    .child(
                        div()
                            .mt(px(7.))
                            .text_color(self.theme.secondary)
                            .child(detail),
                    )
                    .when(!rows.is_empty(), |d| {
                        // Keep the reason legible even for a long agent title.
                        d.child(div().mt(px(12.)).text_size(px(12.)).children(
                            rows.into_iter().map(|(name, reason)| {
                                div().flex().items_center().gap(px(4.))
                                    .child(div().min_w_0().truncate().child(name))
                                    .when(!reason.is_empty(), |row| row.child(
                                        div().flex_shrink_0().text_color(self.theme.secondary).child(reason)
                                    ))
                            }),
                        ))
                    })
                    .child(
                        div()
                            .mt(px(16.))
                            .flex()
                            .justify_end()
                            .gap(px(8.))
                            .child(
                                self.button("cancel", "Cancel", enabled, cancel_selected, cx, |v, cx| {
                                    v.cancel(cx)
                                }),
                            )
                            .child(self.button(
                                "confirm",
                                action.label(),
                                enabled,
                                !cancel_selected,
                                cx,
                                |v, cx| v.confirm(cx),
                            )),
                    ),
            )
    }
}

impl Diagnostics {
    pub(super) fn gpu(&self) -> Div {
        let t = self.theme;
        let data: Vec<_> = self.history.0.iter().map(|s| s.values).collect();
        let peak = self.history.stats(0)[2].max(self.history.stats(1)[2]);
        let limit = [1., 2., 4., 8., 12., 20., 40., 60., 80., 100.]
            .into_iter()
            .find(|v| *v >= peak)
            .unwrap_or(100.);
        let colors = [rgb(0x2285ef), rgb(0x29b667)];
        let plot = gpui::canvas(
            |_, _, _| (),
            move |b, _, w, _| {
                let width = f32::from(b.size.width);
                let height = f32::from(b.size.height);
                for i in 0..=4 {
                    let y = height * i as f32 / 4.;
                    let mut lines = gpui::PathBuilder::stroke(px(1.));
                    lines.move_to(b.origin + point(px(0.), px(y)));
                    lines.line_to(b.origin + point(px(width), px(y)));
                    if let Ok(p) = lines.build() {
                        w.paint_path(p, t.border_alpha(0.55));
                    }
                }
                for (index, color) in colors.iter().enumerate() {
                    let mut line = gpui::PathBuilder::stroke(px(2.));
                    for (i, s) in data.iter().enumerate() {
                        let x = width * i as f32 / (data.len() - 1).max(1) as f32;
                        let y = height * (1. - (s[index] / limit) as f32);
                        let p = b.origin + point(px(x), px(y));
                        if i == 0 {
                            line.move_to(p)
                        } else {
                            line.line_to(p)
                        }
                    }
                    if data.len() >= 2 {
                        if let Ok(p) = line.build() {
                            w.paint_path(p, *color);
                        }
                    }
                }
            },
        )
        .flex_1()
        .h(px(179.));
        let cell = |value: String| div().w(px(81.)).text_right().child(value);
        let mut table = self.card().py(px(9.)).child(
            div()
                .flex()
                .pl(px(142.))
                .text_size(px(11.))
                .text_color(t.secondary)
                .children(["Now", "Mean", "Peak"].map(|s| cell(self.tr(s).into()))),
        );
        for (i, label) in ["Fugue", "DWM", "Total"].iter().enumerate() {
            table = table.child(
                div()
                    .flex()
                    .mt(px(5.))
                    .when(i == 2, |d| d.font_weight(FontWeight::SEMIBOLD))
                    .child(div().w(px(142.)).child(self.tr(label)))
                    .children(self.history.stats(i).map(|n| {
                        cell(if self.history.0.is_empty() {
                            "—".into()
                        } else {
                            format!("{n:.1}%")
                        })
                    })),
            );
        }
        let mut others = self.card().py(px(8.));
        if let Some(s) = self.history.0.back().filter(|s| !s.others.is_empty()) {
            for (label, load) in &s.others {
                others = others.child(
                    div()
                        .flex()
                        .justify_between()
                        .py(px(5.))
                        .child(label.clone())
                        .child(format!("{load:.1}%")),
                );
            }
        } else {
            others = others
                .text_color(t.secondary)
                .child(self.tr(if !self.sampled {
                    "Sampling…"
                } else if self.history.0.is_empty() {
                    "GPU counters unavailable"
                } else {
                    "No other process used the GPU in the last second."
                }));
        }
        div().child(div().pl(px(10.)).text_size(px(22.)).line_height(px(27.)).font_weight(FontWeight::BOLD).child("GPU"))
            .child(div().pl(px(10.)).mt(px(14.)).mb(px(8.)).child(self.tr("Usage"))).child(table)
            .child(self.section("Last 120 Seconds"))
            .child(self.card().py(px(12.)).child(div().flex().gap(px(10.)).child(plot)
                .child(div().flex().flex_col().justify_between().text_size(px(10.)).text_color(t.secondary).children([4,3,2,1,0].map(|n|div().child(format!("{}%",limit*n as f64/4.))))))
                .child(div().flex().gap(px(16.)).mt(px(8.)).text_size(px(11.)).children(["Fugue","DWM"].into_iter().enumerate().map(|(i,label)|div().flex().items_center().gap(px(5.)).child(div().size(px(8.)).rounded_full().bg(colors[i])).child(label)))))
            .child(self.section("Other Processes")).child(others)
            .child(div().mt(px(6.)).text_size(px(11.)).text_color(t.secondary).child(self.tr("Windows reports the busiest GPU engine per process. Desktop Window Manager (DWM) composites all windows.")))
    }
}

