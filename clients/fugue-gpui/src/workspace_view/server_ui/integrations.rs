use super::*;

// Match FeishuScopes.permissionImportJSON. This is a static console
// template and contains no configuration or credentials from the bot.
pub(super) fn permission_json() -> String {
    let required = [
        "application:application:self_manage",
        "im:message",
        "im:message:send_as_bot",
        "im:message:readonly",
        "im:message.p2p_msg:readonly",
        "im:message.group_at_msg:readonly",
        "im:message.group_msg",
        "im:message.reactions:write_only",
        "im:message.urgent",
        "im:resource",
        "im:chat:read",
        "im:chat:create",
        "im:chat:update",
        "im:chat:operate_as_owner",
    ];
    serde_json::to_string_pretty(&json!({"scopes":{"tenant":required,"user":[]}})).unwrap()
}

pub(super) fn console_url(domain: &str, app_id: &str) -> String {
    let mut url = url::Url::parse(if domain == "lark" {
        "https://open.larksuite.com/app"
    } else {
        "https://open.feishu.cn/app"
    })
    .unwrap();
    let app_id = app_id.trim();
    if !app_id.is_empty() {
        url.path_segments_mut().unwrap().push(app_id).push("auth");
    }
    url.into()
}

// The initial install is allowed to use the server default. Updates must
// explicitly preserve both the enabled and disabled naming preferences.
pub(super) fn agent_change(enabled: bool, naming: Option<bool>) -> (&'static str, Value) {
    match (enabled, naming) {
        (false, _) => ("agent.integrations.uninstall", json!({})),
        (true, None) => ("agent.integrations.install", json!({})),
        (true, Some(value)) => ("agent.integrations.install", json!({"session_naming": value})),
    }
}

impl State {
    pub(super) fn begin_agent_change(&mut self, method: &str) -> bool {
        if !matches!(method, "agent.integrations.install" | "agent.integrations.uninstall") {
            return false;
        }
        self.agent_error = None;
        self.installing_agents = Some(Instant::now());
        true
    }
}

fn agent_name(id: &str) -> &str {
    match id {
        "gemini" => "Gemini",
        "grok" => "Grok",
        _ => Agent::parse(id).map_or(id, |a| a.display_name()),
    }
}

fn item_labels(items: &[IntegrationItem], language: Language) -> String {
    let capitalized = |word: &str| {
        let mut chars = word.chars();
        chars
            .next()
            .map(|first| format!("{}{}", first.to_uppercase(), chars.as_str()))
            .unwrap_or_default()
    };
    items
        .iter()
        .filter(|i| i.state != "unsupported")
        .map(|i| {
            language
                .text(&format!(
                    "{}: {}",
                    capitalized(&i.kind),
                    capitalized(&i.state)
                ))
                .to_owned()
        })
        .collect::<Vec<_>>()
        .join(if language.is_chinese() { "、" } else { ", " })
}

#[test]
fn agent_update_preserves_naming_and_scopes_progress() {
    assert_eq!(agent_change(true, None), ("agent.integrations.install", json!({})));
    for value in [true, false] {
        assert_eq!(agent_change(true, Some(value)),
            ("agent.integrations.install", json!({"session_naming":value})));
        assert_eq!(agent_change(false, Some(value)), ("agent.integrations.uninstall", json!({})));
    }
    for method in ["agent.integrations.install", "agent.integrations.uninstall"] {
        let mut state = State::default();
        state.agent_error = Some("old".into());
        assert!(!state.begin_agent_change("webshell.rotate"));
        assert!(state.agent_error.is_some());
        assert!(state.begin_agent_change(method));
        assert!(state.agent_error.is_none() && state.installing_agents.is_some());
    }
    assert_eq!(agent_name("gemini"), "Gemini");
    assert_eq!(agent_name("grok"), "Grok");
    assert_eq!(agent_name("other"), "other");
}

#[test]
fn agent_labels_localize_detected_items_in_server_order() {
    let items = [
        ("skill", "outdated"),
        ("hook", "current"),
        ("other", "unsupported"),
    ]
    .map(|(kind, state)| IntegrationItem {
        kind: kind.into(),
        state: state.into(),
    });
    assert_eq!(
        item_labels(&items, Language::English),
        "Skill: Outdated, Hook: Current"
    );
    assert_eq!(
        item_labels(&items, Language::SimplifiedChinese),
        "技能：需更新、钩子：已安装"
    );
}
impl FugueWorkspace {
    pub(super) fn integrations(&self, r: &Report, cx: &mut Context<Self>) -> gpui::AnyElement {
        let mut root = div()
            .when(!self.prefs.language.is_chinese(), |d| {
                d.font_family("Segoe UI Variable Small")
            })
            .child(self.heading("Coding Agents", None));
        root = if !r.agent_launch {
            root.child(self.panel().py(px(10.)).child(self.detail(self.tr(
                "This Fugue Server does not install agent integrations. Update it to manage them here."
            ))))
        } else {
            match &r.agents {
                // A transient status error must not hide the Terminal's local
                // naming preference or suggest that no agents were detected.
                Err(e) => root.child(self.agents_panel(&Agents { harnesses: vec![] }, cx))
                    .child(self.server_error(e.to_string(), cx)),
                Ok(a) => root.child(self.agents_panel(a, cx)),
            }
        };
        root = root.child(div().h(px(28.)));
        root = match &r.web {
            Err(e) => root
                .child(self.heading("Web Shell", None))
                .child(self.server_error(e.to_string(), cx)),
            Ok(web) => root.child(self.web_panel(web, cx)),
        };
        root = root.child(div().h(px(28.)));
        root = match &r.bot {
            Err(e) => root
                .child(self.heading("Feishu", None))
                .child(self.server_error(e.to_string(), cx)),
            Ok(bot) => root.child(self.bot_panel(bot, cx)),
        };
        if let Some(card) = self.collaborator_card(cx) {
            root = root.child(card);
        }
        if let Some(card) = self.server_bot_card(cx) {
            root = root.child(card);
        }
        if let Some(card) = self.routing_card(cx) {
            root = root.child(card);
        }
        root.into_any_element()
    }
    pub(super) fn agents_panel(&self, a: &Agents, cx: &mut Context<Self>) -> gpui::Div {
        let t = self.theme();
        let logos = crate::program::agent_logos();
        let mut card = self.panel().when(!logos.is_empty(), |panel| {
            // Eight points above the strip. The toggle's own top inset
            // supplies the gap below it, keeping the switch on the text row.
            panel.child(div().pt(px(8.)).flex().items_center().gap(px(10.))
                .children(logos.iter().map(|&id| {
                    crate::program::header(id, t.secondary).size(px(18.)).flex_shrink_0()
                })))
        }).child(self.toggle(
            "Integrate with available agents",
            "Installs a Fugue skill and session hooks for supported agents",
            a.enabled(),
            Action::ToggleAgents(!a.enabled()),
            48.,
            cx,
        ));
        if a.enabled() {
            for h in a.harnesses.iter().filter(|h| h.detected) {
                let text = item_labels(&h.items, self.prefs.language);
                card = card.child(
                    div()
                        .border_t_1()
                        .border_color(t.fg_alpha(0.08))
                        .flex()
                        .justify_between()
                        .items_center()
                        .min_h(px(34.))
                        .gap(px(8.))
                        .py(px(7.))
                        .child(div().flex_shrink_0().child(agent_name(&h.id).to_owned()))
                        .child(self.detail(text).min_w_0()),
                );
            }
        }
        let footnote = |key| {
            self.detail(self.tr(key))
                .text_size(px(10.55))
                .text_color(self.server_footnote_ink())
                .mt(px(9.))
                .px(px(10.))
        };
        if let Some(report) = self.services.report.as_ref() {
            if !matches!(report.commands, Ok(None)) {
                card = card.child(self.command_link(report, cx));
            }
        }
        let mut root=div().child(card).child(footnote("Teach Claude Code, Codex, TRAE, Antigravity and Cursor how to use Fugue."));
        if a.enabled() {
            root = root
                .child(self.anchor("session-naming", self.panel().mt(px(10.)).child(self.toggle(
                    "Let agents name tabs",
                    "Agents label the tab after the task they’re working on",
                    a.naming(),
                    Action::Naming(!a.naming()),
                    52.,
                    cx,
                ))))
                .child(footnote("Changes apply to new agent sessions."));
        }
        if !self.search.server_only {
            root = root.child(self.anchor("session-clear-tab-naming", self.session_clear_panel(cx)).mt(px(10.)));
        }
        if self.services.report.as_ref().is_some_and(|r| r.agents.is_ok())
            && !a.harnesses.iter().any(|h| h.detected)
        {
            root = root.child(footnote("No supported agents were found."));
        }
        if let Some(error) = &self.services.agent_error {
            root = root.child(self.detail(error.clone()).mt(px(8.)).px(px(10.))
                .text_color(rgb(if t.dark { 0xff6961 } else { 0xd04d48 })));
        }
        if a.needs_update() {
            root = root.child(div().mt(px(8.)).flex().child(self.button(
                "update-integrations",
                "Update Integrations",
                Action::Naming(a.naming()),
                false,
                cx,
            )));
        }
        root
    }
    fn session_clear_panel(&self, cx: &mut Context<Self>) -> gpui::Div {
        use crate::session_clear::{DEFAULT, name};
        let on = self.prefs.reset_tab_on_clear;
        let card = self.panel().child(self.toggle(
            "Reset tab name on new session",
            "Renames the tab using the template below on /clear or /new",
            on, Action::ClearNaming(!on), 52., cx,
        ));
        if !on { return card; }
        let t = self.theme();
        let key = Field::TabTemplate;
        let active = self.services.focus == Some(key);
        let raw = &self.prefs.clear_tab_template;
        let preview = name(raw, "Agent", Some(Agent::Claude), "/Projects/Fugue");
        let field = div().id("session-clear-template")
            .flex_1().min_w_0().h(px(25.)).px(px(6.))
            .flex().items_center().overflow_hidden().cursor_text()
            .bg(t.surface).rounded(px(5.)).border_1()
            .border_color(if active { t.accent_solid } else { t.border_alpha(0.6) })
            .font_family("Consolas")
            .child(self.services.form_lines[key as usize].field(
                raw, DEFAULT, active, false, false, 12., t,
            ))
            .on_mouse_down(MouseButton::Left, cx.listener(move |this, e, _, cx| {
                this.service_field_down(key, e, cx);
            }));
        let row = div().flex().items_center().gap(px(8.))
            .child(div().min_w(px(92.)).text_size(px(12.)).child(self.tr("Name template")))
            .child(field)
            .when(!raw.trim().is_empty() && raw.trim() != DEFAULT, |d| {
                d.child(self.button("session-clear-reset", "Reset", Action::ResetTemplate, false, cx))
            });
        card.child(div().flex().flex_col().gap(px(6.)).py(px(10.))
            .border_t_1().border_color(t.fg_alpha(0.08))
            .child(row)
            .child(self.detail(self.tr("Preview: %@").replace("%@", &preview)).truncate())
            .child(self.detail(self.tr("Variables: {{group}} (workspace), {{agent}} (Claude/Codex/…), {{dir}} (folder). Leave blank for default."))
                .text_size(px(10.55)).text_color(self.server_footnote_ink())))
    }

    fn bot_panel(&self, b: &Bot, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let on = b.availability == Availability::Enabled;
        let color = if !on {
            0
        } else if b.state == "connected" && b.paired {
            0x40ba63
        } else if !b.error.is_empty() || b.label() == "Connection failed" {
            0xe45646
        } else {
            0xef9e35
        };
        let mut root = div().child(self.heading("Feishu", Some((b.label(), color))));
        if b.availability != Availability::Unconfigured {
            root = root.child(self.connected_bot(b, cx));
        }
        if b.availability == Availability::Unconfigured {
            root = root.child(self.setup_bot(false, cx));
        } else if b.availability == Availability::Enabled && s.change_progress > 0. {
            let p = s.change_progress;
            root = root.child(
                s.change_height.reveal(self.setup_bot(true, cx), p).mt(px(10. * p)),
            );
        }
        let error = s.bot_error.as_ref().or_else(|| (!b.error.is_empty()).then_some(&b.error));
        let banner = error.cloned().or_else(|| s.options.note.as_ref()
            .map(|n| self.prefs.language.text(n).replace("%@", &b.target)));
        let reveal = s.reveal_bot_end.clone();
        let scroll = s.scroll.clone();
        // Capture before paint. The requested anchor may already have
        // consumed its one-shot target by the time the canvas runs.
        let following_link = self.search.target.get().is_some();
        root.when_some(banner, |d, text| {
            d.child(self.detail(text).px(px(10.)).mt(px(8.)).text_size(px(11.))
                .when(error.is_some(), |line| line.text_color(rgb(0xe45646))))
        }).relative().child(gpui::canvas(
            |_, _, _| (),
            move |rect, _, window, _| {
                // The collaborator and server-only cards follow the editor. Keep
                // its own bottom edge in view as nested disclosures animate.
                if !reveal.replace(false) || following_link { return; }
                let viewport = scroll.bounds();
                let Some(delta) = disclosure_scroll_delta(rect.bottom(), viewport.top(), viewport.bottom()) else {
                    return;
                };
                let mut offset = scroll.offset();
                offset.y -= delta;
                scroll.set_offset(offset);
                window.request_animation_frame();
            },
        ).absolute().inset_0())
    }
}

// Measure the body at the current detail width and animate just its clip.
// Nested disclosures, translated hints and validation errors can all change
// the height while the Settings window is open.
// An expanding editor must not scroll backwards just because its bottom
// is above the lower edge. A delayed QR code or error may also appear
// entirely above the viewport after the user has scrolled to another card.
fn disclosure_scroll_delta(
    end: gpui::Pixels,
    top: gpui::Pixels,
    bottom: gpui::Pixels,
) -> Option<gpui::Pixels> {
    let delta = end + px(20.) - bottom;
    (bottom > top && (end < top || delta > px(0.5))).then_some(delta)
}

#[derive(Default)]
pub(super) struct DisclosureHeight(std::rc::Rc<std::cell::Cell<Option<gpui::Pixels>>>);

impl DisclosureHeight {
    pub(super) fn reveal(&self, body: gpui::Div, progress: f32) -> gpui::Div {
        let height = self.0.clone();
        let clip = height.get().map_or(px(1.), |h| h * progress);
        let measure = gpui::canvas(
            move |bounds, win, _| {
                let full = bounds.size.height;
                if height.replace(Some(full)) != Some(full) && progress < 1. {
                    win.request_animation_frame();
                }
            },
            |_, _, _, _| {},
        ).absolute().inset_0();
        div().w_full().opacity(progress)
            .when(progress < 1., |d| d.h(clip).overflow_hidden())
            .child(body.relative().w_full().flex_shrink_0().child(measure))
    }

    #[cfg(all(windows, feature = "visual-tests"))]
    pub(super) fn measured(&self) -> Option<f32> {
        self.0.get().map(f32::from)
    }
}

pub(super) fn disclosure_chevron(progress: f32) -> impl IntoElement {
    let (sin, cos) = (std::f32::consts::FRAC_PI_2 * progress).sin_cos();
    gpui::canvas(
        |_, _, _| (),
        move |bounds, _, window, _| {
            let vertex = |x: f32, y: f32| {
                bounds.center() + gpui::point(px(x * cos - y * sin), px(x * sin + y * cos))
            };
            let mut path = gpui::PathBuilder::stroke(px(1.35));
            path.move_to(vertex(-2., -4.));
            path.line_to(vertex(2., 0.));
            path.line_to(vertex(-2., 4.));
            if let Ok(path) = path.build() {
                window.paint_path(path, window.text_style().color);
            }
        },
    ).size(px(10.)).flex_shrink_0()
}

pub(super) fn disclosure(
    transition: &mut Option<(Instant, f32)>,
    progress: &mut f32,
    open: bool,
    duration_ms: u64,
    now: Instant,
    animate: bool,
) -> bool {
    let goal = if open { 1. } else { 0. };
    let Some((started, from)) = *transition else {
        *progress = goal;
        return false;
    };
    let t = now.saturating_duration_since(started).as_secs_f32() * 1000. / duration_ms as f32;
    if animate && t < 1. {
        *progress = from + (goal - from) * Motion::ease_in_out(t);
    } else {
        *transition = None;
        *progress = goal;
    }
    // Include the final layout so scroll-to-bottom uses the full form height.
    true
}

impl FugueWorkspace {
    fn scan_controls(&self, compact: bool, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let enabled = s.allows_action(&Action::Register);
        let t = self.theme();
        let row = div()
            .flex()
            .items_center()
            .gap(px(10.))
            .text_size(px(12.))
            .text_color(t.secondary);
        match &s.scan {
            Scan::Starting(start) if !s.options.grant => row
                .child(hosts::applying_indicator(*start,t.secondary,self.prefs.motion!=Motion::Off && !crate::config::reduce_motion()))
                .child(div().flex_1().child(self.tr("Generating Feishu QR code…")))
                .child(self.button("register-cancel","Cancel",Action::CancelScan,false,cx)),
            Scan::Showing(reg) if !s.options.grant => row
                .p(px(10.)).rounded(px(10.)).bg(t.fg_alpha(0.03)).gap(px(14.))
                .child(div().size(px(150.)).flex_shrink_0().flex().items_center().justify_center()
                    .rounded(px(10.)).bg(rgb(0xffffff)).border_1().border_color(t.fg_alpha(0.14))
                    .child(sized_qr(&reg.url,136.)))
                .child(div().flex_1().min_w_0().flex().flex_col().gap(px(8.))
                    .child(div().text_size(px(12.5)).font_weight(FontWeight::SEMIBOLD).text_color(t.foreground)
                        .child(self.tr("Scan with Feishu on your phone")))
                    .child(self.detail(self.tr("Tap Confirm on your phone — Fugue will connect and message you on Feishu automatically.")))
                    .when(s.scan_lark == Some(true), |d| d.child(self.detail(self.tr("Switched to Lark international domain…")).text_color(t.accent_solid)))
                    .child(div().flex().flex_wrap().gap(px(8.))
                       .child(self.button("register-open","Open in Browser",Action::Open(reg.url.clone()),true,cx))
                       .child(self.button("register-cancel","Cancel",Action::CancelScan,false,cx)))),
            Scan::Failed => row
                .child(svg(br##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32" viewBox="0 0 16 16"><path fill="#ff9500" d="M7 2Q8 0 9 2L15 13Q16 15 14 15H2Q0 15 1 13Z"/><path stroke="white" stroke-width="1.6" stroke-linecap="round" d="M8 5V9M8 12V12.1"/></svg>"##.to_vec(),16.))
                .child(div().flex_1().text_size(px(11.5)).line_clamp(2).child(self.tr("Connection failed")))
                .child(self.button("register-retry","Try Again",Action::Register,false,cx)),
            _ => row.child(
                div().id("register").h(px(24.)).min_w(px(if compact {178.}else{170.})).rounded(px(6.)).px(px(10.)).flex().gap(px(8.)).items_center().justify_center()
                .when(!compact && !self.prefs.language.is_chinese(), |d| {
                    d.pl(px(11.)).pr(px(9.)).gap(px(10.))
                })
                .bg(self.settings_tint(&t)).text_color(t.accent_on_solid).font_weight(FontWeight::MEDIUM)
                .text_size(px(if compact || self.prefs.language.is_chinese() { 12.5 } else { 13.15 }))
                .when(!enabled,|d|d.opacity(0.55))
                .when(enabled,|d|d.cursor_pointer()
                    .hover(|d|d.opacity(0.88)).active(|d|d.opacity(0.7))
                    .on_click(cx.listener(|this,_,_,cx|this.service_action(Action::Register,cx))))
                .child(svg(br##"<svg xmlns="http://www.w3.org/2000/svg" width="36" height="36" viewBox="0 0 16 16"><path fill="none" stroke="white" stroke-width="1.35" stroke-linecap="round" d="M1 5V3Q1 1 3 1H5 M11 1H13Q15 1 15 3V5 M15 11V13Q15 15 13 15H11 M5 15H3Q1 15 1 13V11 M4 4H7V7H4Z M9 4H12V7H9Z M4 9H7V12H4Z M9 9H12V12H10"/></svg>"##.to_vec(),13.))
                .child(self.tr(if compact {"Scan QR for New Bot"}else{"Scan QR to Connect"}))),
        }
    }

    fn setup_bot(&self, compact: bool, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let t = self.theme();
        let mut card = self.panel().pt(px(12.));
        if compact {
            card=card.child(div().px(px(2.)).h(px(16.)).flex().items_center().justify_between().text_size(px(12.))
                .child(div().font_weight(FontWeight::SEMIBOLD).child(self.tr("Switch or Update Bot")))
                .child(div().id("disconnect-bot").text_size(px(11.5)).font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(if t.dark {0xff453a}else{0xff3b30})).child(self.tr("Disconnect"))
                    .when(!s.reconfigure || s.loading,|d|d.opacity(0.55))
                    .when(s.reconfigure && !s.loading,|d|d.cursor_pointer().active(|d|d.opacity(0.55))
                        .on_click(cx.listener(|this,_,_,cx|{
                            if this.services.reconfigure && !this.services.loading {
                                this.service_action(Action::Patch(json!({"enabled":false,"app_id":"","app_secret":""})),cx);
                            }
                        })))));
        } else {
            card=card.child(div().px(px(2.)).flex().gap(px(12.)).child(feishu_icon(34.))
                .child(div().flex_1().min_w_0().pr(px(20.)).child(div().font_weight(FontWeight::MEDIUM).line_height(px(16.))
                    .when(!self.prefs.language.is_chinese(), |d| d.text_size(px(13.4)).font_weight(FontWeight::SEMIBOLD))
                    .child(self.tr("Connect Feishu in one scan")))
                .child(self.detail(self.tr("Scan with Feishu on your phone to create a personal bot automatically — stream live agent window output in thread segments and reply to send prompts.")).mt(px(3.)))));
        }
        let gap = if compact { 10. } else { 12. };
        card = card.child(
            div()
                .px(px(2.))
                .mt(px(gap))
                .child(self.scan_controls(compact, cx)),
        );
        card = card.child(
            div()
                .id("manual-connect")
                .mt(px(gap))
                .border_t_1()
                .border_color(t.fg_alpha(0.08))
                .h(px(if compact { 38. } else { 34. }))
                .px(px(2.))
                .flex()
                .items_center()
                .justify_between()
                .cursor_pointer()
                .text_size(px(if self.prefs.language.is_chinese() { 12. } else { 12.35 }))
                .text_color(if t.dark || self.prefs.language.is_chinese() { t.secondary } else { t.fg_alpha(0.57) })
                .hover(move |h| h.text_color(t.foreground))
                .active(|h| h.opacity(0.65))
                .child(div().when(!self.prefs.language.is_chinese(), |d| d.relative().bottom(px(1.)))
                    .child(self.tr(if compact {
                        "Edit App ID & Secret manually"
                    } else {
                        "Use an existing bot (App ID & Secret)"
                    })))
                .child(div().text_color(t.fg_alpha(0.24)).child(disclosure_chevron(s.progress)))
                .on_click(cx.listener(|this, _, _, cx| this.service_action(Action::Manual, cx))),
        );
        if s.progress > 0. {
            let form = div()
                .px(px(2.))
                .child(
                    div()
                        .flex()
                        .justify_between()
                        .items_center()
                        .h(px(36.))
                        .text_size(px(12.))
                        .child(self.tr("Platform"))
                        .child(self.picker_button(
                            schedules::Picker::BotPlatform,
                            if s.domain == "lark" { "Lark (Global)" } else { "Feishu (CN)" },
                            cx,
                        )),
                )
                .child(self.service_field(Field::AppId, "App ID", &s.app_id, "cli_...", cx))
                .child(self.service_field(Field::Secret, "App Secret", &s.secret, if s.reveal_draft {"App Secret"} else {"••••••••••••••••"}, cx))
                .child(self.detail(self.tr("Enable Bot capability and choose WebSocket Long Connection under Events & Callbacks in the Developer Console. After connecting, send any message to the bot in Feishu to pair automatically.")).mt(px(6.)))
                .child(
                    div().flex().flex_wrap().items_center().gap(px(8.)).py(px(12.))
                        .child(self.button("console","Open Console",Action::Open(console_url(&s.domain,&s.app_id)),false,cx))
                        .child(self.button("copy-bot-permissions", if s.copied_permissions.is_some() {"Copied ✓"} else {"Copy Permissions JSON"},Action::CopyPermissions,false,cx))
                        .child(div().flex_1())
                        .child(match s.bot_write.filter(|(kind, _)| *kind == BotWrite::Connect).map(|(_, start)| start) {
                            Some(start) => div().w(px(95.)).h(px(24.)).rounded(px(6.))
                                .bg(self.settings_tint(&t)).flex().items_center().justify_center()
                                .child(hosts::applying_indicator(start, t.accent_on_solid,
                                    self.prefs.motion != Motion::Off && !crate::config::reduce_motion()))
                                .into_any_element(),
                            None => self.button("connect", "Connect Bot", Action::Connect, true, cx)
                                .into_any_element(),
                        }),
                );
            card = card.child(s.manual_height.reveal(form, s.progress));
        }
        card
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn permissions_match_the_shared_mac_catalog_and_console_uses_one_path_segment() {
        let swift = include_str!(
            "../../../../../Sources/FugueServerSettingsKit/Model/ServerSettingsStore+Feishu.swift"
        );
        let list = swift
            .split_once("public static let required: [String] = [")
            .unwrap()
            .1
            .split(']')
            .next()
            .unwrap();
        let required: Vec<_> = list
            .lines()
            .filter_map(|line| {
                line.trim()
                    .strip_suffix(',')?
                    .strip_prefix('"')?
                    .strip_suffix('"')
            })
            .collect();
        let object: Value = serde_json::from_str(&permission_json()).unwrap();
        assert_eq!(object, json!({"scopes":{"tenant":required,"user":[]}}));
        assert_eq!(console_url("feishu", "  "), "https://open.feishu.cn/app");
        assert_eq!(
            console_url("lark", " cli_id/2? "),
            "https://open.larksuite.com/app/cli_id%2F2%3F/auth"
        );
    }

    #[test]
    fn registration_depends_on_the_current_server_but_manual_setup_does_not() {
        let mut s = State::default();
        s.report = Some(Report::empty());
        assert!(s.allows_action(&Action::Register));
        s.report.as_mut().unwrap().features.registration = false;
        assert!(!s.allows_action(&Action::Register));
        assert!(s.allows_action(&Action::Manual));
        s.manual = true;
        s.app_id = "cli_manual".into();
        s.secret = "fixture".into();
        assert!(s.can_connect() && s.allows_action(&Action::Connect));
        s.report = Some(Report::empty());
        s.begin_scan();
        assert!(!s.allows_action(&Action::Register));
    }

    #[test]
    fn scan_cancel_invalidates_only_its_request_and_preserves_manual_fields() {
        let mut s = State::default();
        s.manual = true;
        s.app_id = "draft".into();
        s.secret = "fixture".into();
        s.begin_scan();
        let epoch = s.scan_epoch;
        assert!(matches!(s.scan, Scan::Starting(_)));
        s.loading = true;
        s.scan_request = true;
        s.cancel_scan();
        assert!(!s.loading && !s.scan.active() && s.manual);
        assert_eq!(s.app_id, "draft");
        assert_eq!(s.secret, "fixture");
        assert_ne!(s.scan_epoch, epoch);
        s.begin_scan();
        assert_ne!(s.scan_epoch, epoch);
        s.scan = Scan::Showing(Registration {
            id: "demo".into(),
            url: "https://example.invalid".into(),
            seconds: 5,
        });
        s.loading = true;
        s.cancel_scan();
        assert!(s.loading, "a separate settings update is still running");
        assert!(!s.scan.active());
    }

    #[test]
    fn changing_bot_restores_platform_and_id_but_never_secrets() {
        let mut s = State::default();
        let mut report = Report::empty();
        report.bot = Bot::new(
            json!({"enabled":true,"domain":"lark","app_id":"existing","app_secret":"fixture"}),
            json!({}),
        );
        s.report = Some(report);
        s.toggle_change();
        assert!(s.reconfigure);
        assert_eq!(s.app_id, "existing");
        assert_eq!(s.domain, "lark");
        assert!(s.secret.is_empty());
        s.manual = true;
        s.app_id = "discard".into();
        assert!(!s.can_connect());
        s.secret = "unsaved".into();
        s.reveal_draft = true;
        assert!(s.can_connect());
        s.begin_scan();
        s.toggle_change();
        assert!(!s.manual && !s.reconfigure && !s.scan.active());
        assert!(!s.can_connect() && !s.reveal_draft);
        assert!(s.secret.is_empty());
        s.toggle_change();
        assert_eq!(s.app_id, "existing");
        assert!(!s.manual);
    }

    #[test]
    fn expanding_above_the_fold_keeps_the_current_viewport_until_it_overflows() {
        let delta = |end| disclosure_scroll_delta(px(end), px(54.), px(560.));
        for end in [200., 370., 531., 540., 540.25] {
            assert_eq!(delta(end), None);
        }
        assert_eq!(delta(548.), Some(px(8.)));
        assert_eq!(delta(692.), Some(px(152.)));
        assert_eq!(delta(30.), Some(px(-510.)));
        assert_eq!(disclosure_scroll_delta(px(90.), px(0.), px(0.)), None);
    }

    #[test]
    fn disclosure_tracks_swiftui_between_endpoints() {
        let now = Instant::now();
        for open in [true, false] {
            let mut p = if open { 0. } else { 1. };
            let mut start = Some((now, p));
            for (ms, value) in [(0, 0.), (40, 0.12916), (80, 0.5), (120, 0.87084), (160, 1.)] {
                assert!(disclosure(&mut start, &mut p, open, 160,
                    now + Duration::from_millis(ms), true));
                let expected = if open { value } else { 1. - value };
                assert!((p - expected).abs() < 0.0001, "{ms} ms: {p}");
            }
            assert!(start.is_none());
        }
    }

    #[test]
    fn disclosure_reverses_at_current_height_and_respects_motion_off() {
        let now = Instant::now();
        let mut start = Some((now, 0.));
        let mut p = 0.;
        let middle = now + Duration::from_millis(80);
        assert!(disclosure(&mut start, &mut p, true, 160, middle, true));
        assert!((p - 0.5).abs() < 0.001);
        start = Some((middle, p));
        disclosure(
            &mut start,
            &mut p,
            false,
            150,
            middle + Duration::from_millis(75),
            true,
        );
        assert!((p - 0.25).abs() < 0.001);
        disclosure(
            &mut start,
            &mut p,
            false,
            150,
            middle + Duration::from_millis(150),
            true,
        );
        assert_eq!(p, 0.);
        assert!(start.is_none());
        start = Some((now, 0.));
        disclosure(&mut start, &mut p, true, 160, now, false);
        assert_eq!(p, 1.);
        assert!(start.is_none());
    }
}
