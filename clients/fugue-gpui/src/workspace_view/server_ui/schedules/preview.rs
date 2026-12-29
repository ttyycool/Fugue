//! The date of the next eligible run is independent of typing a prompt or title.
//! Keep calendar I/O and cron searches off the terminal's paint thread.
use super::*;
use fugue_feishu::{
    i18n::Language as BridgeLanguage,
    schedule::{
        calendar,
        cron::DEFAULT_MAX_CANDIDATES,
        timezone::NamedTimeZone,
        title,
        types::{CalendarDayType, LauncherAgent, ScheduleTrigger},
    },
};
use std::time::{SystemTime, UNIX_EPOCH};
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, PartialEq)]
struct Timing {
    trigger: Option<ScheduleTrigger>,
    calendar: String,
    day: CalendarDayType,
    local: NamedTimeZone,
    default_zone: String,
    minute: u64,
}
impl Timing {
    fn new(d: &TaskDraft, local: NamedTimeZone, default_zone: String, now: SystemTime) -> Self {
        Self {
            trigger: d.schedule_trigger(Language::English, &local).ok(),
            calendar: if d.trigger == Trigger::Once {
                String::new()
            } else {
                d.calendar.trim().to_owned()
            },
            day: if d.rest_day {
                CalendarDayType::Restday
            } else {
                CalendarDayType::Workday
            },
            local,
            default_zone,
            minute: now.duration_since(UNIX_EPOCH).unwrap_or_default().as_secs() / 60,
        }
    }
    fn next(&self, now: SystemTime, dir: Option<&std::path::Path>) -> SystemTime {
        let Some(trigger) = self.trigger.as_ref() else {
            return now;
        };
        let local = dir.map(calendar::default_local_calendars_path);
        let auto = dir.map(calendar::default_auto_calendars_path);
        trigger
            .next_eligible_run(
                now.into(),
                Some(&self.calendar),
                self.day,
                local.as_deref(),
                auto.as_deref(),
                DEFAULT_MAX_CANDIDATES,
                Some(&self.default_zone),
                &self.local,
            )
            .0
            .map(SystemTime::from)
            .unwrap_or(now)
    }
    fn zone(&self) -> NamedTimeZone {
        if let Some(trigger) = &self.trigger {
            trigger.runtime_time_zone(Some(&self.default_zone), &self.local)
        } else {
            NamedTimeZone::named(&self.default_zone).unwrap_or_else(|| self.local.clone())
        }
    }
}

fn calendar_dir() -> Option<std::path::PathBuf> {
    if cfg!(debug_assertions) {
        if let Some(dir) = std::env::var_os("FUGUE_GPUI_DEV_DIR") {
            return Some(dir.into());
        }
    }
    if let Some(dir) = std::env::var_os("FUGUE_STATE_DIR").filter(|d| !d.is_empty()) {
        return Some(dir.into());
    }
    #[cfg(windows)]
    {
        dirs::data_local_dir().map(|base| base.join("Fugue").join("server"))
    }
    #[cfg(target_os = "macos")]
    {
        dirs::data_dir().map(|base| base.join("Fugue"))
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        dirs::state_dir().map(|base| base.join("fugue"))
    }
}

pub(in crate::workspace_view::server_ui) struct Preview {
    timing: Timing,
    next: Option<SystemTime>,
    // A new editor with the same date must not accept an old read.
    id: Uuid,
}
impl Preview {
    fn render(
        &self,
        d: &TaskDraft,
        template: &str,
        dispatched: i64,
        language: Language,
    ) -> Result<String, String> {
        let label = d.name.trim();
        let task_name = if !label.is_empty() {
            label.to_owned()
        } else if !d.prompt.trim().is_empty() {
            d.prompt.trim().graphemes(true).take(36).collect()
        } else {
            language.text("Untitled Task").into()
        };
        let effective = if d.title.trim().is_empty() {
            template
        } else {
            d.title.trim()
        };
        let Some(next) = self.next else {
            return Ok("…".into());
        };
        title::render(
            effective,
            &title::TitleContext {
                task_name,
                scheduled_at: next.into(),
                time_zone: self.timing.zone().tz,
                run_number: dispatched.saturating_add(1).max(1),
                agent_name: LauncherAgent::parse(&d.agent)
                    .unwrap_or_default()
                    .display_name()
                    .into(),
                language: Some(if language.is_chinese() {
                    BridgeLanguage::SimplifiedChinese
                } else {
                    BridgeLanguage::English
                }),
            },
        )
        .map(|name| language.text("Next title preview: %@").replace("%@", &name))
        .map_err(|e| schedule_title_error(e, language))
    }
}
impl FugueWorkspace {
    pub(super) fn prepare_task_preview(&mut self, cx: &mut Context<Self>) {
        let s = &mut self.services;
        let Some(d) = &s.draft else {
            if s.closing_task.is_none() {
                s.task_preview = None;
            }
            return;
        };
        let now = SystemTime::now();
        let default_zone = s
            .bot()
            .map(|bot| string(&bot.schedule, "default_time_zone"))
            .unwrap_or_default();
        let timing = Timing::new(d, NamedTimeZone::system(), default_zone.into(), now);
        if s.task_preview
            .as_ref()
            .is_some_and(|current| current.timing == timing)
        {
            return;
        }
        let id = Uuid::new_v4();
        s.task_preview = Some(Preview {
            timing: timing.clone(),
            next: None,
            id,
        });
        cx.spawn(async move |view, cx| {
            // Collapse a burst of trigger edits before reading a custom calendar.
            cx.background_executor()
                .timer(Duration::from_millis(65))
                .await;
            if !view
                .update(cx, |v, _| {
                    v.services.task_preview.as_ref().is_some_and(|p| p.id == id)
                })
                .unwrap_or(false)
            {
                return;
            }
            let next = cx
                .background_executor()
                .spawn(async move { timing.next(now, calendar_dir().as_deref()) })
                .await;
            let _ = view.update(cx, |v, cx| {
                if let Some(p) = v.services.task_preview.as_mut().filter(|p| p.id == id) {
                    p.next = Some(next);
                    cx.notify();
                }
            });
        })
        .detach();
    }
    pub(super) fn task_preview_line(&self, d: &TaskDraft, template: &str) -> gpui::Div {
        let s = &self.services;
        let dispatched = s
            .report
            .as_ref()
            .and_then(|r| r.schedule.as_ref().ok())
            .and_then(|schedule| schedule.tasks.iter().find(|t| t["id"] == d.id))
            .and_then(|t| t["stats"]["dispatched"].as_i64())
            .unwrap_or(0);
        match s
            .task_preview
            .as_ref()
            .map(|p| p.render(d, template, dispatched, self.prefs.language))
        {
            Some(Ok(text)) => self.detail(text).line_clamp(2),
            Some(Err(error)) => self.detail(error).text_color(rgb(0xd94242)),
            None => div(),
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use fugue_feishu::schedule::types::iso8601;
    const EN: Language = Language::English;
    fn draft() -> TaskDraft {
        TaskDraft::read(
            &json!({"name":"Review","prompt":"Read the changes","agent":"codex"}),
            "claude",
        )
    }
    fn instant(raw: &str) -> SystemTime {
        iso8601::parse(raw).unwrap().into()
    }

    #[test]
    fn local_minutes_and_seconds_become_absolute_instants() {
        let sg = NamedTimeZone::named("Asia/Singapore").unwrap();
        let mut d = draft();
        d.trigger = Trigger::Once;
        for (raw, expected) in [
            ("2027-03-05 15:40", "2027-03-05T07:40:00Z"),
            ("2027-03-05T15:40", "2027-03-05T07:40:00Z"),
            ("2027-03-05 15:40:57", "2027-03-05T07:40:57Z"),
            ("2027-03-05T15:40:57", "2027-03-05T07:40:57Z"),
            ("2027-03-05T15:40:57.123-05:00", "2027-03-05T20:40:57Z"),
        ] {
            d.at = raw.into();
            assert_eq!(
                serde_json::to_value(d.schedule_trigger(EN, &sg).unwrap()).unwrap()["once"]["at"],
                expected
            );
        }
        let ny = NamedTimeZone::named("America/New_York").unwrap();
        for raw in ["2027-02-29 16:00", "2026-03-08 02:30", "2027-02-01", ""] {
            d.at = raw.into();
            assert!(d.schedule_trigger(EN, &ny).is_err(), "{raw}");
        }
    }
    #[test]
    fn unrelated_edits_keep_unknown_agent_and_exact_saved_time() {
        let at = "2026-11-01T06:30:57Z";
        let mut d = TaskDraft::read(
            &json!({"id":"a","name":"old","prompt":"msg","agent":"future-agent","trigger":{"once":{"at":at}}}),
            "codex",
        );
        d.name = "New".into();
        assert_eq!(d.at.len(), 16);
        let fields = d.fields(EN).unwrap();
        assert_eq!(fields["trigger"]["once"]["at"], at);
        assert_eq!(fields["agent"], "future-agent");
        let s = State::default();
        let (items, index) = s.choices(Picker::Agent, &d);
        assert_eq!(index, 5);
        assert_eq!(items[index].0, "future-agent");
        assert_eq!(items[3].0, "antigravity");
    }
    #[test]
    fn cron_limits_aliases_and_first_validation_error() {
        let mut d = draft();
        assert_eq!(d.minutes, "60");
        for text in [
            "@daily",
            "@HOURLY",
            "0 10 * JAN,MAR MON-FRI",
            "*/15 9-17 * * 1-5",
        ] {
            d.cron = text.into();
            assert_eq!(d.fields(EN).unwrap()["trigger"]["cron"]["expression"], text);
        }
        for text in [
            "60 10 * * *",
            "0 24 * * *",
            "0 9 * * 8",
            "0 9 * * */0",
            "@unknown",
        ] {
            d.cron = text.into();
            assert!(d.fields(EN).is_err(), "{text}");
        }
        d.prompt.clear();
        d.zone = "GMT+8".into();
        assert!(d
            .fields(EN)
            .unwrap_err()
            .to_string()
            .contains("Invalid time zone"));
        d.trigger = Trigger::Interval;
        d.minutes = "10081".into();
        assert!(d.fields(EN).unwrap_err().to_string().contains("10080"));
        d.minutes = "10080".into();
        assert_eq!(
            d.fields(EN).unwrap_err().to_string(),
            "Schedule prompt cannot be empty."
        );
        d.prompt = "Text".into();
        d.title = "{{unknown}}".into();
        assert!(d.fields(EN).is_err());
        d.title.clear();
        assert_eq!(
            d.fields(EN).unwrap()["trigger"]["interval"]["minutes"],
            10080
        );
    }
    #[test]
    fn preview_uses_next_calendar_match_localized_agent_and_run_count() {
        let mut d = draft();
        d.cron = "0 9 * * *".into();
        d.calendar = "cn".into();
        d.zone = "Asia/Shanghai".into();
        let now = instant("2026-04-30T02:00:00Z");
        for (rest, expected) in [(false, "2026-05-06"), (true, "2026-05-01")] {
            d.rest_day = rest;
            let timing = Timing::new(&d, NamedTimeZone::utc(), "UTC".into(), now);
            let next = timing.next(now, None);
            let p = Preview {
                timing,
                next: Some(next),
                id: Uuid::new_v4(),
            };
            assert_eq!(
                p.render(&d, "{{name}} {{date}} {{time}} {{agent}} #{{run}}", 6, EN)
                    .unwrap(),
                format!("Next title preview: Review {expected} 09:00 Codex #7")
            );
        }
        d.name.clear();
        d.prompt = "🚀".repeat(42);
        d.title = "{{name}}".into();
        d.trigger = Trigger::Once;
        d.at = "2027-12-01 00:01".into();
        let timing = Timing::new(&d, NamedTimeZone::utc(), "UTC".into(), now);
        let p = Preview {
            next: Some(timing.next(now, None)),
            timing,
            id: Uuid::new_v4(),
        };
        assert_eq!(p.next, Some(instant("2027-12-01T00:01:00Z")));
        assert_eq!(
            p.render(&d, "unused", 0, EN).unwrap(),
            format!("Next title preview: {}", "🚀".repeat(36))
        );
    }
}

#[cfg(all(windows, feature = "visual-tests"))]
impl FugueWorkspace {
    pub(in crate::workspace_view) fn check_trigger(&self, case: &str) {
        let s = &self.services;
        let preview = s.task_preview.as_ref().expect("preview");
        assert!(
            preview.next.is_some(),
            "calendar calculation did not finish for {case}"
        );
        let d = s.draft.as_ref().unwrap();
        let defaults = Defaults::read(&s.bot().unwrap().schedule, self.prefs.language);
        let label = preview.render(d, &defaults.title, 6, self.prefs.language);
        if case == "title-error" {
            assert_eq!(label.unwrap_err(), *s.error.as_ref().unwrap());
            return;
        }
        let label = label.unwrap();
        match case {
            "once" => assert!(
                label.contains("2030-12-15") && label.contains("11:30"),
                "{label}"
            ),
            "once-zh" => assert!(
                label.contains("每周进度") && label.contains("周"),
                "{label}"
            ),
            "macro" => assert!(label.contains("00:00 #7"), "{label}"),
            "agent" => assert!(d.agent == "future-cli" && self.task_menu_visible()),
            "once-error" => {
                assert!(preview.timing.trigger.is_none());
                assert!(label.contains("Morning review · "), "{label}");
                assert!(s.error.as_deref().is_some_and(|msg| msg.starts_with("One-shot time")));
            }
            "fallback" => assert!(label.contains("Weekly summary")),
            "range" => assert!(self.selected_task_error().contains("Cron")),
            _ => assert!(label.contains("Codex #7"), "{label}"),
        }
        assert_eq!(
            s.error.is_some(),
            case.ends_with("-error") || case == "range"
        );
    }
}
