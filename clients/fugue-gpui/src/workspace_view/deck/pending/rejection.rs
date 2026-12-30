//! Only an explicit server rejection confirms the prompt was never delivered.
//! A disconnect or timeout keeps the normal unknown-outcome interlock.
use super::*;

pub(super) struct Failure {
    pub(super) name: String,
    reason: String,
}

pub(super) fn status(name: Option<String>, error: &str) -> Status {
    let Some(name) = name else {
        return Status::Unknown;
    };
    let Some((code, reason)) = error.split_once(':') else {
        return Status::Unknown;
    };
    match code {
        "agent_command_missing"
        | "agent_command_not_registered"
        | "agent_command_did_not_start"
        | "agent_command_other_agent"
        | "agent_command_config_dir"
        | "agent_command_config_dir_unreadable" => Status::Rejected(Failure {
            name,
            reason: reason.trim().to_owned(),
        }),
        _ => Status::Unknown,
    }
}

impl Agents {
    pub(super) fn command_failure_card(
        &self,
        t: &Tab,
        failure: &Failure,
        width: f32,
        p: Palette,
        cx: &mut Context<Self>,
    ) -> gpui::AnyElement {
        let zh = self.language.is_chinese();
        let name = &failure.name;
        let title = if zh {
            format!("{name} 没有启动")
        } else {
            format!("{name} didn’t start")
        };
        let retained = if zh {
            "消息没有发送，已保留在输入框中。"
        } else {
            "Your message wasn’t sent. It’s still in the input box."
        };
        let button = |id: &'static str, label: &'static str| {
            div()
                .id(id)
                .rounded(px(7.))
                .h(px(26.))
                .px(px(10.))
                .flex()
                .items_center()
                .justify_center()
                .text_size(px(12.))
                .font_weight(FontWeight::MEDIUM)
                .child(label)
        };
        let key = t.row.key;
        let enabled = t.can_send();
        let buttons = div()
            .mt(px(6.))
            .flex()
            .items_center()
            .gap(px(7.))
            .child(
                button("retry-command-launch", if zh { "重试" } else { "Retry" })
                    .bg(p.accent())
                    .text_color(gpui::white())
                    .when(!enabled, |s| s.opacity(0.45))
                    .when(enabled, |s| {
                        s.hover(|s| s.opacity(0.85))
                            .on_click(cx.listener(move |v, _, _, cx| {
                                if v.selection == Some(key)
                                    && v.pending_tab()
                                        .is_some_and(|t| matches!(t.status, Status::Rejected(_)))
                                {
                                    v.start_pending(cx);
                                }
                            }))
                    }),
            )
            .when(key.host.is_none(), |s| {
                s.child(
                    button(
                        "fix-command-launch",
                        if zh {
                            "打开设置…"
                        } else {
                            "Open Settings…"
                        },
                    )
                    .bg(p.pill())
                    .text_color(p.ink)
                    .hover(move |s| s.bg(p.hover))
                    .on_click(cx.listener(|_, _, w, cx| {
                        server_window::show_agents_page(
                            w,
                            Some(server_window::Jump::AgentCommands),
                            cx,
                        )
                    })),
                )
            });
        div()
            .w(px(width))
            .mb(px(10.))
            .px(px(14.))
            .py(px(12.))
            .rounded(px(12.))
            .bg(p.canvas)
            .border_1()
            .border_color(p.strong_border())
            .flex()
            .items_start()
            .gap(px(8.))
            .child(
                div()
                    .w(px(14.))
                    .text_color(rgb(0xe84b46))
                    .text_size(px(13.))
                    .child("⚠"),
            )
            .child(
                div()
                    .min_w_0()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .gap(px(5.))
                    .text_color(p.muted)
                    .text_size(px(12.))
                    .child(
                        div()
                            .text_size(px(13.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(p.ink)
                            .child(title),
                    )
                    .child(
                        div()
                            .max_h(px(82.))
                            .overflow_hidden()
                            .child(format!("{} {retained}", failure.reason)),
                    )
                    .child(buttons),
            )
            .into_any_element()
    }
}
#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_command_failure(&mut self, cx: &mut Context<Self>) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        assert!(t.client.upgrade().is_none());
        t.status = status(
            t.options.command_name(),
            "agent_command_missing: The shell could not find the registered command.",
        );
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_confirmed_non_delivery_enables_retry() {
        let name = Some("Work".to_owned());
        for msg in [
            "RPC `agent.launch` timed out",
            "connection closed",
            "agent_command_unknown: ambiguous",
        ] {
            assert!(matches!(status(name.clone(), msg), Status::Unknown));
        }
        assert!(matches!(
            status(None, "agent_command_missing: gone"),
            Status::Unknown
        ));
        assert!(matches!(
            status(name, "agent_command_missing: gone"),
            Status::Rejected(_)
        ));
    }
}
