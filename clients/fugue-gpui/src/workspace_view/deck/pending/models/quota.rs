//! Account quota in the composer, provider rail and model list.
use super::*;
use fugue_protocol::{
    format_quota_window_name, AgentQuotaSnapshot as Snapshot, SUPPORTED_QUOTA_AGENTS,
};
use resolve::Reason;

mod resolve;

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

fn countdown(ms: i64) -> String {
    let minutes = ms / 60_000;
    if minutes < 1 {
        return "<1m".into();
    }
    if minutes < 60 {
        return format!("{minutes}m");
    }
    let (a, b, unit, small) = if minutes >= 1440 {
        (minutes / 1440, minutes / 60 % 24, "d", "h")
    } else {
        (minutes / 60, minutes % 60, "h", "m")
    };
    if b == 0 {
        format!("{a}{unit}")
    } else {
        format!("{a}{unit}{b}{small}")
    }
}

fn age(ms: i64, zh: bool) -> String {
    let m = ms / 60_000;
    let (n, unit, en) = match m {
        ..=0 => return if zh { "刚刚更新" } else { "Just updated" }.into(),
        1..=59 => (m, "分钟", "m"),
        60..=1439 => (m / 60, "小时", "h"),
        _ => (m / 1440, "天", "d"),
    };
    if zh {
        format!("更新于 {n} {unit}前")
    } else {
        format!("Updated {n}{en} ago")
    }
}

impl Reason {
    fn message(self, zh: bool) -> &'static str {
        let (cn, en) = match self {
            Self::Empty => (
                "暂无数据 · 下次对话后更新",
                "No data · Updated after next chat",
            ),
            Self::Disconnected => (
                "未接上状态栏 · 见 设置 › 集成",
                "Check Settings › Integrations",
            ),
            Self::NoPlan => ("当前登录方式没有套餐额度", "No quota for this login"),
            Self::Reset => ("已重置 · 下次对话后更新", "Reset · Updated after next chat"),
            Self::MissingModel => ("暂无该模型桶 · 对话后更新", "No data for this model yet"),
            Self::OldServer => ("需更新 fugue-server", "Update fugue-server"),
        };
        if zh {
            cn
        } else {
            en
        }
    }
}

struct RowData {
    label: String,
    used: Option<f32>,
    reset: Option<String>,
    has_deadline: bool,
}

pub(super) struct Quota {
    title: String,
    rows: Vec<RowData>,
    reason: Option<Reason>,
    updated: String,
    credits: Option<String>,
    zh: bool,
}

impl Agents {
    // The existing deck timer notices events and minute boundaries. Only a
    // connection change or opening the picker needs a fresh server snapshot.
    pub(in crate::workspace_view::deck) fn sync_quota(&mut self, cx: &mut Context<Self>) {
        let Some(client) = self.model_tab().and_then(Tab::target) else {
            if self.pending.quota_tick.take().is_some() {
                cx.notify();
            }
            return;
        };
        let weak = Arc::downgrade(&client);
        let (supported, revision) = client.quota_version();
        let minute = now_ms() / 60_000;
        if let Some((old, enabled, version, last)) = &self.pending.quota_tick {
            if weak.ptr_eq(old) && *enabled == supported {
                if *version == revision && *last == minute {
                    return;
                }
            } else {
                client.refresh_quota();
            }
        } else {
            client.refresh_quota();
        }
        self.pending.quota_tick = Some((weak, supported, revision, minute));
        cx.notify();
    }

    pub(super) fn account_quota(&self, t: &Tab, a: Preset) -> Option<Quota> {
        if !SUPPORTED_QUOTA_AGENTS.contains(&a.id)
            || (a.id == "codex" && t.options.custom_provider)
            || (a == t.selected && t.row.pane.upgrade().is_some_and(|p| p.own_account()))
        {
            return None;
        }
        let client = t.target();
        let snapshot = client.as_ref().and_then(|c| c.quota(a.id));
        #[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
        let snapshot = t
            .options
            .sample_quota
            .clone()
            .filter(|s| s.agent == a.id)
            .or(snapshot);
        if client.is_none() && snapshot.is_none() {
            return None;
        }
        let old = client.is_some_and(|c| !c.quota_version().0) && snapshot.is_none();
        let hint = t
            .options
            .selected(a)
            .map(|m| {
                if m.orchestrator() {
                    t.options.roles.planner_hint(&t.options.models)
                } else if m.id.is_empty() {
                    String::new()
                } else {
                    format!("{} {}", m.id, m.label)
                }
            })
            .unwrap_or_default();
        let empty = Snapshot::default();
        let s = snapshot.as_deref().unwrap_or(&empty);
        let now = now_ms();
        let zh = self.language.is_chinese();
        let reading = resolve::resolve(s, &hint, now);
        let reason = if old {
            Some(Reason::OldServer)
        } else {
            reading.reason
        };
        let mut title = String::from(if zh { "账号额度" } else { "Account quota" });
        if !reading.scope.is_empty() && matches!(reason, None | Some(Reason::MissingModel)) {
            title.push_str(" · ");
            title.push_str(&reading.scope);
        }
        let rows = reading
            .rows
            .into_iter()
            .map(|w| {
                let active = !resolve::expired(w, now, s.updated_at_ms);
                RowData {
                    label: format_quota_window_name(w.window_minutes),
                    used: active.then_some(w.used_percent.clamp(0., 100.) as f32),
                    has_deadline: w.resets_at_ms.is_some_and(|ms| ms > 0),
                    reset: w
                        .resets_at_ms
                        .filter(|ms| active && *ms > now)
                        .map(|ms| countdown(ms - now)),
                }
            })
            .collect();
        let credits = s.credits.as_ref().and_then(|c| {
            if c.unlimited {
                Some(
                    if zh {
                        "Credits · 无限制"
                    } else {
                        "Unlimited credits"
                    }
                    .into(),
                )
            } else {
                c.balance
                    .as_ref()
                    .filter(|b| c.has_credits && !b.is_empty() && *b != "0")
                    .map(|b| format!("Credits · {b}"))
            }
        });
        Some(Quota {
            title,
            rows,
            reason,
            credits,
            zh,
            updated: age(now.saturating_sub(s.updated_at_ms), zh),
        })
    }

    pub(in crate::workspace_view::deck) fn quota_badge(
        &self,
        p: Palette,
        dot_only: bool,
    ) -> Option<gpui::AnyElement> {
        let t = self.model_tab()?;
        if t.options.on_command() { return None; }
        let q = self.account_quota(t, t.selected)?;
        let mut badge = div()
            .id("account-quota")
            .flex()
            .items_center()
            .h(px(28.))
            .px(px(6.))
            .gap(px(4.5))
            .flex_shrink_0()
            .text_size(px(11.))
            .font_weight(FontWeight::MEDIUM)
            .text_color(p.tertiary())
            .quota_help(q.help());
        if let Some(reason) = q.reason {
            let label = match (reason, q.zh) {
                (Reason::Reset, true) => "已重置",
                (Reason::Reset, false) => "Reset",
                (_, true) => "额度 --",
                (_, false) => "Quota --",
            };
            badge = badge.child(ring(p)).when(!dot_only, |s| {
                s.text_size(px(10.8))
                    .text_color(p.tertiary().opacity(0.65))
                    .child(label)
            });
        } else {
            let max = q.max_used();
            badge = badge.child(
                div()
                    .size(px(6.))
                    .rounded_full()
                    .bg(tint(p, max).opacity(if max >= 80. { 0.95 } else { 0.72 })),
            );
            if !dot_only {
                for (i, row) in q.rows.iter().enumerate() {
                    if i > 0 {
                        badge = badge.child("·");
                    }
                    let color = match row.used {
                        Some(u) if u >= 80. => tint(p, u),
                        Some(_) => p.tertiary(),
                        None => p.tertiary().opacity(0.65),
                    };
                    badge = badge.child(div().text_color(color).child(format!(
                        "{} {}",
                        row.label,
                        row.value(q.zh)
                    )));
                }
            }
        }
        Some(badge.into_any_element())
    }
}

fn ring(p: Palette) -> gpui::Div {
    div()
        .flex_shrink_0()
        .size(px(7.))
        .rounded_full()
        .border(px(1.5))
        .border_color(p.tertiary().opacity(0.45))
}

fn tint(p: Palette, used: f32) -> Hsla {
    if used >= 95. {
        rgb(if p.canvas.l < 0.5 { 0xf87171 } else { 0xdc2626 }).into()
    } else if used >= 80. {
        p.amber()
    } else {
        p.accent()
    }
}

impl RowData {
    fn help(&self, zh: bool) -> String {
        let value = self.value(zh);
        if self.used.is_none() {
            return format!("{} {value}", self.label);
        }
        let reset = match (&self.reset, self.has_deadline, zh) {
            (Some(r), _, true) => format!("{r} 后重置"),
            (Some(r), _, false) => format!("Resets in {r}"),
            (None, true, true) => "即将重置".into(),
            (None, true, false) => "Resets soon".into(),
            (None, false, true) => "重置时间未知".into(),
            (None, false, false) => "Reset time unknown".into(),
        };
        if zh {
            format!("{}：已用 {value} · {reset}", self.label)
        } else {
            format!("{} {value} used · {reset}", self.label)
        }
    }

    fn value(&self, zh: bool) -> String {
        self.used
            .map(|u| format!("{}%", u.round() as u32))
            .unwrap_or_else(|| if zh { "已重置" } else { "Reset" }.into())
    }
}

impl Quota {
    fn max_used(&self) -> f32 {
        self.rows.iter().filter_map(|w| w.used).fold(0., f32::max)
    }

    pub(super) fn warning(&self, p: Palette) -> Option<gpui::Div> {
        let used = self.max_used();
        (used >= 80.).then(|| {
            div()
                .absolute()
                .top(px(3.))
                .right(px(8.))
                .size(px(5.5))
                .rounded_full()
                .bg(tint(p, used))
        })
    }

    pub(super) fn help(&self) -> String {
        let mut lines = vec![self.title.clone()];
        if let Some(reason) = self.reason {
            lines.push(reason.message(self.zh).into());
        } else {
            for w in &self.rows {
                lines.push(w.help(self.zh));
            }
            lines.extend(self.credits.clone());
            lines.push(self.updated.clone());
        }
        lines.join("\n")
    }

    pub(super) fn footer(&self, p: Palette) -> (f32, gpui::AnyElement) {
        let dim = self.reason.is_some();
        let h = if dim {
            29.
        } else {
            30. + 17. * self.rows.len() as f32
        };
        // Leave room for the model family at the fixed 254 px column width.
        // Hover retains the full status and integration guidance.
        let caption = match (self.reason, self.zh) {
            (Some(Reason::MissingModel), true) => "暂无数据",
            (Some(Reason::MissingModel), false) => "No data",
            (Some(reason), true) => reason.message(true),
            (Some(Reason::Empty), false) => "Updates after next chat",
            (Some(Reason::Reset), false) => "Reset · Awaiting next chat",
            (Some(Reason::Disconnected), false) => "Settings › Integrations",
            (Some(reason), false) => reason.message(false),
            (None, false) => self.updated.strip_prefix("Updated ").unwrap_or("Just now"),
            (None, true) => &self.updated,
        }
        .to_string();
        let header = div()
            .flex()
            .items_center()
            .gap(px(5.))
            .h(px(13.))
            .when(dim, |s| {
                s.child(ring(p)).text_color(p.tertiary().opacity(0.75))
            })
            .child(
                div()
                    .min_w_0()
                    .truncate()
                    .font_weight(FontWeight::MEDIUM)
                    .child(self.title.clone()),
            )
            .child(div().flex_1())
            .child(
                div()
                    .flex_shrink_0()
                    .text_size(px(10.))
                    .text_color(p.tertiary())
                    .child(caption),
            );
        let mut box_ = div()
            .id("model-quota")
            .w_full()
            .h(px(h))
            .px(px(10.))
            .pt(px(8.))
            .border_t_1()
            .border_color(p.card_border())
            .bg(p.sidebar.opacity(0.45))
            .text_size(px(10.2))
            .line_height(px(13.))
            .text_color(p.muted)
            .quota_help(self.help())
            .child(header);
        if !dim {
            let timer = self.rows.iter().any(|r| r.reset.is_some());
            for (i, row) in self.rows.iter().enumerate() {
                let used = row.used.unwrap_or_default();
                let width = if timer && row.used.is_some() {
                    125.
                } else {
                    169.
                };
                let bar = div()
                    .w(px(width))
                    .h(px(4.))
                    .rounded_full()
                    .bg(p.ink.opacity(0.08))
                    .when(used > 0., |s| {
                        s.child(
                            div()
                                .w(px((width * used / 100.).max(3.)))
                                .h_full()
                                .rounded_full()
                                .bg(tint(p, used)),
                        )
                    });
                let label = if row.used.is_none() {
                    p.tertiary()
                } else if used >= 80. {
                    tint(p, used)
                } else {
                    p.ink
                };
                box_ = box_.child(
                    div()
                        .flex()
                        .items_center()
                        .mt(px(if i == 0 { 5. } else { 4. }))
                        .gap(px(6.))
                        .h(px(13.))
                        .child(div().w(px(24.)).child(row.label.clone()))
                        .child(bar)
                        .child(
                            div()
                                .w(px(28.))
                                .text_right()
                                .text_color(label)
                                .font_weight(FontWeight::SEMIBOLD)
                                .child(row.value(self.zh)),
                        )
                        .when(timer && row.used.is_some(), |s| {
                            s.child(
                                div()
                                    .w(px(38.))
                                    .text_right()
                                    .text_size(px(9.8))
                                    .text_color(p.tertiary())
                                    .child(row.reset.clone().unwrap_or_default()),
                            )
                        }),
                );
            }
        }
        (h, box_.into_any_element())
    }
}

#[cfg(all(windows, debug_assertions, feature = "visual-tests"))]
impl Agents {
    pub(in crate::workspace_view) fn sample_quota(&mut self, reset: bool, cx: &mut Context<Self>) {
        let t = self.pending.tab_mut(self.selection.unwrap()).unwrap();
        assert!(t.client.upgrade().is_none());
        let now = now_ms();
        let mut s = Snapshot {
            agent: "agy".into(),
            updated_at_ms: now - 120_000,
            ..Default::default()
        };
        for (key, minutes, used, left) in [
            ("gemini-neon-5h", 300, 97., 205),
            ("gemini-carbon-5h", 300, 22., 166),
            ("gemini-weekly", 10080, 81., 3120),
        ] {
            s.buckets.insert(
                key.into(),
                fugue_protocol::QuotaWindowSnapshot {
                    id: key.into(),
                    window_minutes: minutes,
                    used_percent: used,
                    resets_at_ms: Some(if reset {
                        now - 1000
                    } else {
                        now + left * 60_000 + 30_000
                    }),
                    reset_relative: false,
                },
            );
        }
        t.options.sample_quota = Some(Arc::new(s));
        cx.notify();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hover_distinguishes_unknown_reset_and_grace() {
        let mut row = RowData {
            label: "5h".into(),
            used: Some(15.),
            reset: None,
            has_deadline: false,
        };
        assert_eq!(row.help(true), "5h：已用 15% · 重置时间未知");
        row.has_deadline = true;
        assert_eq!(row.help(true), "5h：已用 15% · 即将重置");
        row.used = None;
        assert_eq!(row.help(false), "5h Reset");
    }

    #[test]
    fn countdown_uses_two_largest_units() {
        for (minutes, label) in [
            (0, "<1m"),
            (1, "1m"),
            (60, "1h"),
            (205, "3h25m"),
            (3120, "2d4h"),
        ] {
            assert_eq!(countdown(minutes * 60_000), label);
        }
    }
}
