//! Scheduled task defaults, edited as a draft. Calendar updates are independent.
use super::*;
use fugue_feishu::schedule::{timezone, title};

fn preview(d: &Defaults, language: Language, local: &str) -> Result<String, String> {
    use fugue_conversations::i18n::Language as BridgeLanguage;
    let template = d.title.trim();
    if template.is_empty() {
        return Err(language
            .text("Global default title template cannot be empty.")
            .into());
    }
    let context = title::TitleContext {
        task_name: language.text("Morning Brief").into(),
        scheduled_at: std::time::SystemTime::now().into(),
        time_zone: timezone::time_zone(d.zone.trim())
            .or_else(|| timezone::time_zone(local))
            .unwrap_or_else(|| timezone::system_time_zone().1),
        run_number: 1,
        agent_name: "Claude Code".into(),
        language: Some(if language.is_chinese() {
            BridgeLanguage::SimplifiedChinese
        } else {
            BridgeLanguage::English
        }),
    };
    title::render(template, &context)
        .map(|text| language.text("Preview: %@").replace("%@", &text))
        .map_err(|e| schedule_title_error(e, language))
}

fn outcome(status: &Value) -> (&'static str, bool) {
    match string(status, "outcome") {
        "up_to_date" | "upToDate" => ("Up to date", false),
        "updated" => ("Updated", false),
        "not_published" | "notPublished" => ("Not published yet", false),
        "failed" => ("Check failed", true),
        "validation_failed" | "validationFailed" => ("Validation failed", true),
        "disabled" => ("Disabled", false),
        _ => ("Never checked", false),
    }
}

fn calendar_detail(status: &Value) -> Option<&str> {
    let detail = string(status, "detail").trim();
    if detail.is_empty() {
        return None;
    }
    if outcome(status).1
        || matches!(
            string(status, "outcome"),
            "updated" | "not_published" | "notPublished"
        )
        || ["updated_years", "pending_years"]
            .into_iter()
            .any(|k| status[k].as_array().is_some_and(|a| !a.is_empty()))
    {
        return Some(detail);
    }
    let normalized = detail.trim_matches(['.', '。', ' ']);
    if status["outcome"] == "disabled"
        && matches!(
            normalized,
            "Automatic work calendar updates are disabled" | "工作日历自动更新已关闭"
        )
    {
        return None;
    }
    for prefix in [
        "CN work calendar already covers through ",
        "Coverage through ",
        "中国法定工作日历已覆盖至 ",
        "已覆盖至 ",
        "覆盖至 ",
    ] {
        if let Some(end) = normalized.strip_prefix(prefix).map(str::trim) {
            if (!end.is_empty() && end == string(status, "coverage_end").trim())
                || (end.len() == 10
                    && time::Date::parse(
                        end,
                        &time::format_description::well_known::Iso8601::DEFAULT,
                    )
                    .is_ok())
            {
                return None;
            }
        }
    }
    Some(detail)
}

impl FugueWorkspace {
    fn default_input(&self, key: Field, value: &str, hint: &str, cx: &Context<Self>) -> gpui::Div {
        let t = self.theme();
        let active = self.services.focus == Some(key);
        let numeric = matches!(key, Field::Idle | Field::Limit | Field::Threshold);
        let group = matches!(key, Field::DefaultTarget | Field::Target);
        let font_size = if group { 11.5 } else { 12. };
        div()
            .h(px(if group { 24. } else { 25. }))
            .min_w_0()
            .when(numeric, |d| d.w(px(63.)))
            .when(!numeric, |d| d.w_full())
            .flex()
            .items_center()
            .rounded(px(6.))
            .overflow_hidden()
            .border_1()
            .border_color(if active {
                t.accent_solid
            } else {
                t.fg_alpha(0.15)
            })
            .bg(t.surface)
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .h_full()
                    .px(px(6.))
                    .flex()
                    .items_center()
                    .when(key != Field::Workspace, |d| d.font_family("Consolas"))
                    .cursor_text()
                    .child(
                        self.services.form_lines[key as usize]
                            .field(value, hint, active, false, numeric, font_size, t),
                    )
                    .on_mouse_down(
                        MouseButton::Left,
                        cx.listener(move |v, e, _, cx| v.service_field_down(key, e, cx)),
                    ),
            )
            .when(group, |d| {
                d.child(div().w(px(1.)).h(px(14.)).flex_shrink_0().bg(t.fg_alpha(0.10)))
                    .child(self.picker_button(Picker::Group, "", cx))
            })
    }
    pub(super) fn schedule_group(&self, key: Field, value: &str, cx: &Context<Self>) -> gpui::Div {
        let group = self
            .services
            .options
            .chats
            .iter()
            .find(|c| c.id == value.trim() && !c.name.is_empty());
        div()
            .min_w_0()
            .when(key == Field::Target, |d| d.flex_1())
            .when(key != Field::Target, |d| d.w_full())
            .child(self.default_input(key, value, "oc_…", cx))
            .when(!value.trim().is_empty(), |d| {
                let caption = group
                    .map(|c| self.tr("Group: %@").replace("%@", &c.name))
                    .unwrap_or_else(|| self.tr("Not found in discovered groups").to_owned());
                d.child(self.detail(caption).text_size(px(10.5)).mt(px(3.)).w_full())
            })
    }
    fn defaults_row(
        &self,
        label: &'static str,
        help: &'static str,
        content: impl IntoElement,
    ) -> gpui::Div {
        let t = self.theme();
        let hint = self.tr(help);
        div()
            .w_full()
            .flex()
            .items_center()
            .gap(px(14.))
            .py(px(8.))
            .min_h(px(40.))
            .when(label != "Default Target", |d| {
                d.border_t_1().border_color(t.fg_alpha(0.09))
            })
            .child(
                div().flex_1().min_w_0().child(
                    div()
                        .id(label)
                        .when(!help.is_empty() && self.services.task_menu.is_none(), |d| {
                            d.tooltip(move |_, cx| update_notice::detail(hint, t, cx))
                        })
                        .child(self.tr(label)),
                ),
            )
            .child(
                div()
                    .w(px(250.))
                    .flex_shrink_0()
                    .flex()
                    .flex_col()
                    .items_end()
                    .gap(px(5.))
                    .child(content),
            )
    }
    pub(super) fn schedule_defaults(
        &self,
        d: &Defaults,
        config: &Value,
        model: &Schedule,
        cx: &mut Context<Self>,
    ) -> gpui::Div {
        use Field::*;
        let s = &self.services;
        let lang = self.prefs.language;
        let dirty = d.dirty(&Defaults::read(config, lang), lang);
        let local = presentation::local_zone();
        let preview = match preview(d, lang, &local) {
            Ok(line) => self.detail(line).truncate(),
            Err(reason) => self.detail(reason).text_color(rgb(0xe24343)),
        };
        let target = div()
            .w_full()
            .flex()
            .flex_col()
            .items_end()
            .gap(px(6.))
            .child(self.picker_button(
                Picker::DefaultMode,
                if d.group {
                    "Dedicated Group"
                } else {
                    "Direct Message"
                },
                cx,
            ))
            .when(d.group, |v| {
                v.child(self.schedule_group(DefaultTarget, &d.target, cx))
            });
        let card=self.panel()
            .child(self.defaults_row("Default Target","",target))
            .child(self.defaults_row("Default Title Template","",div().w_full()
                .child(self.default_input(DefaultTitle,&d.title,Defaults::TEMPLATE,cx)).child(preview.mt(px(4.)))))
            .child(self.defaults_row("Default Time Zone","Default IANA time zone for new cron tasks and interval/one-shot runtime (leave blank for system time zone).",
                self.default_input(DefaultZone,&d.zone,&self.tr("System (%@)").replace("%@",&local),cx)))
            .child(self.defaults_row("Idle Tab Close (h)","Hours to keep a completed scheduler tab open while idle (0 disables auto-close).",
                self.default_input(Idle,&d.idle,"12",cx)))
            .child(self.defaults_row("Max Run (h)","Maximum runtime in hours before a scheduled run is marked timed out.",
                self.default_input(Limit,&d.limit,"4",cx)))
            .child(self.defaults_row("Failure Alert","Consecutive failures before sending an alert to the task's target chat (>= 1).",
                self.default_input(Threshold,&d.threshold,"3",cx)))
            .child(self.defaults_row("Dedicated Workspace","Run scheduled agent tabs inside a dedicated Fugue workspace session without stealing focus.",
                self.settings_switch("Dedicated Workspace",d.dedicated,!s.loading,cx.listener(|v,_,_,cx|v.service_action(Action::Dedicated,cx)))))
            .child(self.defaults_row("Workspace Name","Session name for the dedicated scheduler workspace (leave blank for default, up to 60 characters).",
                self.default_input(Workspace,&d.workspace,self.tr("Scheduled Tasks"),cx)));
        div()
            .mt(px(28.))
            .w_full()
            .child(
                self.anchor("feishu-schedule-defaults", self.schedule_heading(
                    "Schedule Defaults",
                    "Used by every task that does not set its own.",
                    dirty,
                )
                    .when(dirty, |v| {
                        v.child(
                            div()
                                .flex()
                                .gap(px(6.))
                                .items_center()
                                .child(self.button(
                                    "reset",
                                    "Reset",
                                    Action::DefaultsReset,
                                    false,
                                    cx,
                                ))
                                .child(self.button(
                                    "apply",
                                    "Apply",
                                    Action::DefaultsApply,
                                    true,
                                    cx,
                                )),
                        )
                    })),
            )
            .child(card)
            .when_some(s.defaults_error.as_ref(), |v, e| {
                v.child(
                    self.detail(e.clone())
                        .text_color(rgb(0xe24343))
                        .px(px(10.))
                        .mt(px(6.)),
                )
            })
            .child(self.calendar_card(config, model, cx).mt(px(10.)))
    }
    fn calendar_card(&self, config: &Value, model: &Schedule, cx: &mut Context<Self>) -> gpui::Div {
        let s = &self.services;
        let t = self.theme();
        let on = config["calendar_auto_update"].as_bool().unwrap_or(true);
        let status = model.auto_update.as_ref();
        let summary = if let Some(st) = status {
            let end = st["coverage_end"]
                .as_str()
                .filter(|v| !v.is_empty())
                .unwrap_or("-");
            let checked = presentation::timestamp(string(st, "last_checked_at"))
                .unwrap_or_else(|| self.tr("Never").into());
            self.tr("Coverage through %@ · Last check: %@ (%@)")
                .replacen("%@", end, 1)
                .replacen("%@", &checked, 1)
                .replacen("%@", self.tr(outcome(st).0), 1)
        } else {
            self.tr("Reading Fugue Server's settings…").to_owned()
        };
        let error = status.is_some_and(|st| outcome(st).1);
        let ink = if error {
            rgb(0xe24343).into()
        } else {
            t.secondary
        };
        self.panel()
            .flex()
            .items_center()
            .gap(px(8.))
            .py(px(11.))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .child(self.tr("Auto-update China Work Calendar"))
                    .child(self.detail(summary).text_color(ink).mt(px(3.)))
                    .when_some(status.and_then(calendar_detail), |d, text| {
                        d.child(self.detail(text.to_owned()).text_color(ink).mt(px(3.)))
                    })
                    .when_some(s.calendar_error.as_ref(), |d, text| {
                        d.child(
                            self.detail(text.clone())
                                .text_color(rgb(0xe24343))
                                .mt(px(3.)),
                        )
                    }),
            )
            .when_some(s.calendar_check, |v, start| {
                v.child(hosts::applying_indicator(
                    start,
                    t.secondary,
                    self.prefs.motion != Motion::Off && !crate::config::reduce_motion(),
                ))
            })
            .when(s.calendar_check.is_none(), |v| {
                v.child(self.button(
                    "calendar-check",
                    "Check Now",
                    Action::CalendarCheck,
                    false,
                    cx,
                ))
            })
            .child(self.settings_switch(
                "Auto-update China Work Calendar",
                on,
                !s.loading,
                cx.listener(move |v, _, _, cx| {
                    v.service_action(
                        Action::Patch(json!({"schedule":{"calendar_auto_update":!on}})),
                        cx,
                    )
                }),
            ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const EN: Language = Language::English;

    #[test]
    fn draft_trims_text_and_preserves_inactive_group_id() {
        let saved = Defaults::read(&Value::Null, EN);
        let mut d = saved.clone();
        d.workspace = "  ".into();
        d.title = format!(" {} ", d.title);
        assert!(!d.dirty(&saved, EN));
        assert_eq!(
            d.patch(EN).unwrap()["schedule"]["workspace_name"],
            "Scheduled Tasks"
        );
        d.group = true;
        d.target = " oc_bad id ".into();
        assert!(d.patch(EN).is_err());
        d.target = " oc_daily ".into();
        assert!(d.dirty(&saved, EN));
        assert_eq!(
            d.patch(EN).unwrap()["schedule"]["default_target"],
            "oc_daily"
        );
        d.group = false;
        d.dedicated = true;
        d.idle = "0".into();
        d.limit = "0.25".into();
        d.zone = "System".into();
        let patch = d.patch(EN).unwrap();
        assert_eq!(patch["schedule"]["default_target"], "direct");
        assert_eq!(patch["schedule"]["max_run_hours"], 0.25);
        assert_eq!(patch["schedule"]["default_time_zone"], Value::Null);
        assert!(patch["schedule"].get("calendar_auto_update").is_none());
    }
    #[test]
    fn invalid_template_zone_threshold_and_unicode_name_are_refused() {
        let mut d = Defaults::read(&Value::Null, EN);
        d.title = "{{other}}".into();
        assert_eq!(
            d.patch(EN).unwrap_err().to_string(),
            preview(&d, EN, "UTC").unwrap_err()
        );
        d.title = "{{name}} {{agent}} #{{run}}".into();
        assert_eq!(
            preview(&d, EN, "UTC").unwrap(),
            "Preview: Morning Brief Claude Code #1"
        );
        d.zone = "GMT+8".into();
        assert!(d.patch(EN).is_err());
        d.zone = "Asia/Singapore".into();
        for value in ["0", "1.1", "-1", ""] {
            d.threshold = value.into();
            assert!(d.patch(EN).is_err());
        }
        d.threshold = "3".into();
        d.workspace = "e\u{301}".repeat(60);
        assert!(d.patch(EN).is_ok());
        for name in [
            "工".repeat(61),
            "A\u{301}\u{300}".repeat(45),
            "Team\tA".to_string(),
        ] {
            d.workspace = name;
            assert!(d.patch(EN).is_err());
        }
    }
    #[test]
    fn calendar_hides_only_redundant_details_and_preserves_expiry_on_failed_lookup() {
        let mut s = Schedule::default();
        s.expired.insert("review".into());
        let mut status = json!({"outcome":"up_to_date","detail":"Coverage through 2027-12-31."});
        assert_eq!(calendar_detail(&status), None);
        status["detail"] = json!("已覆盖至 2027-02-29。");
        assert!(calendar_detail(&status).is_some());
        status["outcome"] = json!("validationFailed");
        assert_eq!(outcome(&status), ("Validation failed", true));
        s.update_calendars(&json!({"auto_update":status}), None);
        assert!(s.expired.contains("review"));
        assert_eq!(s.auto_update.unwrap(), status);
        assert_eq!(
            calendar_detail(&json!({"outcome":"disabled","detail":"工作日历自动更新已关闭。"})),
            None
        );
    }
    #[test]
    fn tab_order_tracks_target_mode_and_workspace_stays_editable() {
        let mut state = State {
            defaults: Some(Defaults::read(&Value::Null, EN)),
            ..Default::default()
        };
        state.next_field(false);
        assert_eq!(state.focus, Some(Field::DefaultTitle));
        state.next_field(true);
        assert_eq!(state.focus, Some(Field::Workspace));
        state.defaults.as_mut().unwrap().group = true;
        state.next_field(false);
        assert_eq!(state.focus, Some(Field::DefaultTarget));
        state.options.chats_loaded = true;
        state.open_task_menu(Picker::Group, Default::default());
        state.task_menu_key("enter");
        assert!(!state.options.chats_loaded);
    }
}
