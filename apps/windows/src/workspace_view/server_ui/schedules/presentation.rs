use super::*;
use gpui::{StyledText, TextRun};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum ScheduleTone {
    Neutral,
    Positive,
    Critical,
    Warning,
    Info,
}
impl ScheduleTone {
    pub(super) fn color(self, t: crate::theme::ThemeColors) -> gpui::Hsla {
        match self {
            Self::Neutral => t.secondary,
            Self::Positive => rgb(if t.dark { 0x30d158 } else { 0x28a745 }).into(),
            Self::Critical => rgb(if t.dark { 0xff6961 } else { 0xe1433b }).into(),
            Self::Info => rgb(if t.dark { 0x409cff } else { 0x1676de }).into(),
            Self::Warning => rgb(if t.dark { 0xff9f0a } else { 0xe38300 }).into(),
        }
    }
}
pub(super) fn outcome(raw: &str) -> (&str, ScheduleTone) {
    use ScheduleTone::*;
    match raw {
        "dispatched" => ("Started", Info),
        "completed" => ("Completed", Positive),
        "failed" => ("Run Failed", Critical),
        "timedOut" | "timed_out" => ("Timed Out", Critical),
        "interrupted" => ("Interrupted", Critical),
        "skippedCalendar" | "skipped_calendar" => ("Skipped (Calendar)", Neutral),
        "skippedPrecondition" | "skipped_precondition" => ("Skipped (Precondition)", Neutral),
        "skippedOverlap" | "skipped_overlap" => ("Skipped (Overlap)", Neutral),
        "missed" => ("Missed", Warning),
        _ => (raw, Neutral),
    }
}

pub(super) fn timestamp(raw: &str) -> Option<String> {
    let utc = OffsetDateTime::parse(raw, &Rfc3339)
        .ok()?
        .to_offset(time::UtcOffset::UTC);
    #[cfg(windows)]
    {
        use windows_sys::Win32::{
            Foundation::SYSTEMTIME, System::Time::SystemTimeToTzSpecificLocalTime,
        };
        let input = SYSTEMTIME {
            wYear: utc.year().try_into().ok()?,
            wMonth: utc.month() as u16,
            wDayOfWeek: 0,
            wDay: utc.day().into(),
            wHour: utc.hour().into(),
            wMinute: utc.minute().into(),
            wSecond: utc.second().into(),
            wMilliseconds: utc.millisecond(),
        };
        let mut local = input;
        // A null time-zone pointer asks Windows to apply the current zone's
        // daylight-saving rules for the date being displayed.
        if unsafe { SystemTimeToTzSpecificLocalTime(std::ptr::null(), &input, &mut local) } != 0 {
            return Some(format!(
                "{:04}-{:02}-{:02} {:02}:{:02}",
                local.wYear, local.wMonth, local.wDay, local.wHour, local.wMinute
            ));
        }
    }
    Some(format!(
        "{:04}-{:02}-{:02} {:02}:{:02} UTC",
        utc.year(),
        utc.month() as u8,
        utc.day(),
        utc.hour(),
        utc.minute()
    ))
}
#[cfg(windows)]
fn iana_zone(key: &[u16]) -> Option<String> {
    use windows_sys::Win32::System::LibraryLoader::{
        GetProcAddress, LoadLibraryExW, LOAD_LIBRARY_SEARCH_SYSTEM32,
    };
    // Use the system ICU mapping where present. Keeping the optional symbol
    // out of the import table lets older systems display their Windows name.
    type MapZone = unsafe extern "C" fn(*const u16, i32, *const u8, *mut u16, i32, *mut i32) -> i32;
    static MAP: std::sync::OnceLock<Option<MapZone>> = std::sync::OnceLock::new();
    let map = (*MAP.get_or_init(|| unsafe {
        let lib = LoadLibraryExW(
            windows_sys::core::w!("icu.dll"),
            std::ptr::null_mut(),
            LOAD_LIBRARY_SEARCH_SYSTEM32,
        );
        if lib.is_null() {
            return None;
        }
        // The module stays loaded for the lifetime of the cached function.
        GetProcAddress(lib, windows_sys::core::s!("ucal_getTimeZoneIDForWindowsID"))
            .map(|ptr| std::mem::transmute::<unsafe extern "system" fn() -> isize, MapZone>(ptr))
    }))?;
    let mut buf = [0u16; 128];
    let mut status = 0;
    let len = unsafe {
        map(
            key.as_ptr(),
            key.len().try_into().ok()?,
            std::ptr::null(),
            buf.as_mut_ptr(),
            buf.len() as i32,
            &mut status,
        )
    };
    if status > 0 || len <= 0 {
        return None;
    }
    String::from_utf16(buf.get(..len as usize)?).ok()
}

pub(super) fn local_zone() -> String {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Time::{
            GetDynamicTimeZoneInformation, DYNAMIC_TIME_ZONE_INFORMATION,
        };
        let mut zone: DYNAMIC_TIME_ZONE_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { GetDynamicTimeZoneInformation(&mut zone) } != u32::MAX {
            let end = zone
                .TimeZoneKeyName
                .iter()
                .position(|c| *c == 0)
                .unwrap_or(zone.TimeZoneKeyName.len());
            if end > 0 {
                let key = &zone.TimeZoneKeyName[..end];
                return iana_zone(key).unwrap_or_else(|| String::from_utf16_lossy(key));
            }
        }
    }
    "UTC".to_string()
}

// SchedulesPage.triggerText only puts an explicit, non-local cron zone
// in parentheses. Interval and one-shot tasks use the defaults column.
fn trigger_summary(trigger: &Value, default_zone: &str, local: &str, every: &str) -> String {
    let fallback = if default_zone.is_empty() { local } else { default_zone };
    let (summary, zone) = if let Some(interval) = trigger.get("interval") {
        let minutes = interval["minutes"].as_u64().unwrap_or_default();
        (every.replace("%d", &minutes.to_string()), fallback)
    } else if let Some(once) = trigger.get("once") {
        let at = string(once, "at");
        (timestamp(at).unwrap_or_else(|| at.to_owned()), fallback)
    } else {
        let cron = &trigger["cron"];
        let expression = string(cron, "expression");
        let zone = string(cron, "timeZoneID").trim();
        if !zone.is_empty() && zone != local {
            return format!("{expression} ({zone})");
        }
        (expression.to_owned(), if zone.is_empty() { fallback } else { zone })
    };
    format!("{summary} · {zone}")
}

// Keep a single wrapping line, with the schedule or timestamp in a fixed
// pitch face and the localized target or outcome in the system face.
fn task_line(head: &str, tail: &str, secondary: gpui::Hsla, tone: gpui::Hsla) -> (String, Vec<TextRun>) {
    let run = |len, face: &'static str, color| TextRun {
        len,
        font: gpui::font(face),
        color,
        background_color: None,
        underline: None,
        strikethrough: None,
    };
    let sep = " · ";
    let mut runs = Vec::with_capacity(3);
    if !head.is_empty() {
        runs.push(run(head.len(), "Consolas", secondary));
    }
    runs.push(run(sep.len(), ".SystemUIFont", secondary));
    if !tail.is_empty() {
        runs.push(run(tail.len(), ".SystemUIFont", tone));
    }
    (format!("{head}{sep}{tail}"), runs)
}

fn name<'a>(id: &str, chats: &[Chat], direct: &'a str) -> String {
    if !id.starts_with("oc_") {
        return direct.into();
    }
    if let Some(c) = chats.iter().find(|c| c.id == id && !c.name.is_empty()) {
        return c.name.clone();
    }
    let n = id.chars().count();
    if n > 16 {
        format!(
            "{}…{}",
            id.chars().take(10).collect::<String>(),
            id.chars().skip(n - 4).collect::<String>()
        )
    } else {
        id.into()
    }
}
fn status(state: &str, expired: bool) -> (&'static str, ScheduleTone, ScheduleTone) {
    use ScheduleTone::*;
    match state {
        "paused" => ("Paused", Neutral, Neutral),
        "completed" => ("Completed", Info, Info),
        _ if expired => ("Calendar Expired", Critical, Warning),
        _ => ("Enabled", Positive, Positive),
    }
}
fn ledger(stats: &Value, template: &str) -> Option<(String, u64)> {
    let count = |key: &str| stats[key].as_u64().unwrap_or_default();
    let failures = count("consecutiveFailures");
    if failures == 0
        && ["dispatched", "skipped", "missed", "failed"]
            .iter()
            .all(|k| count(k) == 0)
    {
        return None;
    }
    Some((
        ["dispatched", "completed", "skipped", "failed", "missed"]
            .iter()
            .fold(template.to_owned(), |s, k| {
                s.replacen("%d", &count(k).to_string(), 1)
            }),
        failures,
    ))
}

impl FugueWorkspace {
    pub(super) fn task_badge(&self, text: &str, tone: ScheduleTone) -> gpui::Div {
        let t = self.theme();
        let color = tone.color(t);
        div()
            .px(px(6.))
            .py(px(1.5))
            .line_height(px(13.))
            .text_size(px(10.))
            .rounded_full()
            .font_weight(FontWeight::MEDIUM)
            .whitespace_nowrap()
            .flex_shrink_0()
            .text_color(color)
            .bg(if tone == ScheduleTone::Neutral {
                t.fg_alpha(0.06)
            } else {
                color.opacity(0.12)
            })
            .child(self.prefs.language.text(text).to_owned())
    }
    pub(super) fn calendar_status(&self, entry: &Value) -> Option<String> {
        let (template, value) = match string(entry, "status") {
            "working" => ("%@: Workday (%@)", string(entry, "date")),
            "rest" => ("%@: Rest day (%@)", string(entry, "date")),
            "bypassed" => ("%@: Manual run (calendar bypassed)", ""),
            "error" => ("%@: Calendar error (%@)", string(entry, "reason")),
            _ => return None,
        };
        Some(
            self.tr(template)
                .replacen("%@", self.tr("China Statutory Work Calendar"), 1)
                .replace("%@", value),
        )
    }
    pub(super) fn task_heading(&self, task: &Value, expired: bool) -> gpui::Div {
        let t = self.theme();
        let (label, tone, dot) = status(string(task, "state"), expired);
        let title = string(task, "name").trim().to_string();
        let tip = title.clone();
        div()
            .flex()
            .items_center()
            .gap(px(6.))
            .w_full()
            .child(div().size(px(7.)).rounded_full().flex_shrink_0().bg(
                if dot == ScheduleTone::Neutral {
                    t.secondary.opacity(0.45)
                } else {
                    dot.color(t)
                },
            ))
            .child(
                div()
                    .id(SharedString::from(format!(
                        "task-label-{}",
                        string(task, "id")
                    )))
                    .min_w_0()
                    .truncate()
                    .font_weight(FontWeight::MEDIUM)
                    .text_size(px(13.))
                    .child(title)
                    .tooltip(move |_, cx| update_notice::detail(tip.clone(), t, cx)),
            )
            .child(self.task_badge(label, tone))
            .when(expired && task["state"] == "paused", |d| {
                d.child(self.task_badge("Calendar Expired", ScheduleTone::Critical))
            })
            .when(task["silent"] == true, |d| {
                d.child(self.task_badge("Silent", ScheduleTone::Neutral))
            })
    }
    pub(super) fn task_details(&self, task: &Value, local: &str) -> gpui::Div {
        let t = self.theme();
        let s = &self.services;
        let cfg = s.bot().map(|b| &b.schedule).unwrap_or(&Value::Null);
        let mut summary = trigger_summary(
            &task["trigger"],
            string(cfg, "default_time_zone").trim(),
            local,
            self.tr("Every %d min"),
        );
        let calendar = string(task, "calendarID").trim();
        if !calendar.is_empty() {
            summary.push_str(&format!(
                " · {calendar}/{}",
                self.tr(if task["calendarDayType"] == "restday" {
                    "Rest day"
                } else {
                    "Workday"
                })
            ));
        }
        let target = |id: &str| name(id, &s.options.chats, self.tr("Direct Message"));
        let target = match string(task, "target") {
            "" | "inherit" => self
                .tr("Inherit Default (%@)")
                .replace("%@", &target(string(cfg, "default_target"))),
            id => target(id),
        };
        let target = format!("{}: {target}", self.tr("Target"));
        let next = timestamp(string(task, "nextRunAt")).unwrap_or_else(|| self.tr("None").into());
        let next = format!("{}: {next}", self.tr("Next"));
        let (last, tone) = outcome(string(task, "lastRunOutcome"));
        let last = if last.is_empty() {
            self.tr("Never").to_string()
        } else {
            let when = timestamp(string(task, "lastRunAt"))
                .map(|s| format!(" ({s})"))
                .unwrap_or_default();
            format!("{}{when}", self.prefs.language.text(last))
        };
        let last = format!("{}: {last}", self.tr("Last"));
        let parts = |head: String, tail: String, tone: ScheduleTone| {
            let (value, runs) = task_line(&head, &tail, t.secondary, tone.color(t));
            div()
                .text_size(px(11.))
                .line_height(px(14.))
                .text_color(t.secondary)
                .child(StyledText::new(value).with_runs(runs))
        };
        div()
            .pl(px(13.))
            .w_full()
            .flex()
            .flex_col()
            .gap(px(2.))
            .child(parts(summary, target, ScheduleTone::Neutral))
            .child(parts(next, last, tone))
            .when_some(
                ledger(
                    &task["stats"],
                    self.tr("Runs %d · Done %d · Skipped %d · Failed %d · Missed %d"),
                ),
                |v, (line, failures)| {
                    v.child(
                        div()
                            .flex()
                            .flex_wrap()
                            .gap(px(6.))
                            .child(self.detail(line))
                            .when(failures > 0, |r| {
                                r.child(
                                    self.detail(format!(
                                        "· {}",
                                        self.tr("Consecutive failures: %d")
                                            .replace("%d", &failures.to_string())
                                    ))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(ScheduleTone::Critical.color(t)),
                                )
                            }),
                    )
                },
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn display_state_and_outcome_cover_both_server_encodings() {
        assert_eq!(outcome("timedOut"), outcome("timed_out"));
        assert_eq!(outcome("skippedCalendar"), outcome("skipped_calendar"));
        assert_eq!(outcome("future"), ("future", ScheduleTone::Neutral));
        assert_eq!(
            status("active", true),
            (
                "Calendar Expired",
                ScheduleTone::Critical,
                ScheduleTone::Warning
            )
        );
        assert_eq!(status("paused", true).0, "Paused");
        assert_eq!(status("completed", true).0, "Completed");
    }
    #[test]
    fn timestamp_uses_the_instant_and_invalid_time_stays_absent() {
        #[cfg(windows)]
        {
            let key: Vec<_> = "Singapore Standard Time".encode_utf16().collect();
            if let Some(iana) = iana_zone(&key) {
                assert_eq!(iana, "Asia/Singapore");
            }
            assert!(iana_zone(&"Unknown/Fugue".encode_utf16().collect::<Vec<_>>()).is_none());
        }
        let ts = timestamp("2026-09-01T19:20:10Z");
        assert!(ts.is_some());
        assert_eq!(ts, timestamp("2026-09-02T03:20:10+08:00"));
        assert!(timestamp("not a date").is_none());
    }
    #[test]
    fn schedule_zone_matches_local_explicit_and_inherited_cron_display() {
        let local = "Asia/Singapore";
        let cron = |zone: &str| {
            let trigger = json!({"cron":{"expression":"0 9 * * 1-5", "timeZoneID":zone}});
            trigger_summary(&trigger, "Asia/Tokyo", local, "")
        };
        assert_eq!(cron(local), "0 9 * * 1-5 · Asia/Singapore");
        assert_eq!(cron(""), "0 9 * * 1-5 · Asia/Tokyo");
        assert_eq!(cron("Europe/Paris"), "0 9 * * 1-5 (Europe/Paris)");
        let interval = json!({"interval":{"minutes":30}});
        assert_eq!(trigger_summary(&interval, "", local, "每 %d 分钟"), "每 30 分钟 · Asia/Singapore");
        let once = json!({"once":{"at":"invalid"}});
        assert_eq!(trigger_summary(&once, "UTC", local, ""), "invalid · UTC");
    }

    #[test]
    fn schedule_metadata_keeps_utf8_boundaries_and_status_color_on_wrapped_lines() {
        let secondary = gpui::hsla(0., 0., 0.5, 1.);
        let error = gpui::hsla(0., 1., 0.5, 1.);
        let (value, runs) = task_line("下次：无", "上次：执行失败", secondary, error);
        let mut start = 0;
        let parts: Vec<_> = runs.iter().map(|run| {
            let offset = start;
            start += run.len;
            &value[offset..start]
        }).collect();
        assert_eq!(parts, ["下次：无", " · ", "上次：执行失败"]);
        assert_eq!(start, value.len());
        assert_eq!(runs[0].font.family.as_str(), "Consolas");
        assert_eq!(runs[1].font.family, runs[2].font.family);
        assert_eq!(runs[0].color, secondary);
        assert_eq!(runs[1].color, secondary);
        assert_eq!(runs[2].color, error);
    }

    #[test]
    fn schedule_help_is_localized_and_preserves_run_history() {
        let language = Language::SimplifiedChinese;
        assert!(language.text(super::super::DELETE_MESSAGE).contains("运行记录会保留"));
        for key in ["Enabled tasks / all tasks", "Choose a dedicated group chat or enter an oc_ ID manually"] {
            assert_ne!(language.text(key), key);
        }
    }

    #[test]
    fn ledger_keeps_server_counts_and_failure_streak() {
        assert!(ledger(&Value::Null, "").is_none());
        let stats = json!({"dispatched":19,"completed":10,"skipped":2,"missed":1,"failed":3,"consecutiveFailures":2});
        assert_eq!(
            ledger(&stats, "%d/%d/%d/%d/%d"),
            Some(("19/10/2/3/1".into(), 2))
        );
        assert_eq!(
            name("oc_1234567890123456789", &[], "direct"),
            "oc_1234567…6789"
        );
        assert_eq!(name("inherit", &[], "direct"), "direct");
    }
}
