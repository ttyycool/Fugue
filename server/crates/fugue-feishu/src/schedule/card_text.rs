//! The texts of the scheduler's alert cards, as the Mac app's coordinator wrote them
//! (`sendScheduledFailureAlertCard`, `sendScheduledBlockedReminderCard`,
//! `buildScheduledMissedAlertCardContent`, `sendScheduledCalendarAlertCard`). Each returns
//! `(title, tag text, tag color, body markdown)` for a launcher status card.

use crate::card20::escape_markdown_inline;
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use fugue_schedules::calendar::CHINA_CALENDAR_ID;
use fugue_schedules::cron::format_local_timestamp;
use fugue_schedules::model::{
    CalendarAlertKind, ScheduleBlockedReminderContext, ScheduleCalendarAlertContext, ScheduleFailureAlertContext,
    ScheduleMissedAlertContext,
};
use fugue_schedules::timezone::NamedTimeZone;
use fugue_schedules::types::CalendarSourceKind;

pub type CardText = (String, String, &'static str, String);

/// Where the app's calendar texts name the custom calendars file.
const APP_CALENDARS_PATH: &str = "~/Library/Application Support/Fugue/feishu-work-calendars.json";

/// Days left at which a calendar's expiry reminder turns red (`calendarExpiryDailyThresholdDays`).
const CALENDAR_EXPIRY_DAILY_THRESHOLD_DAYS: i64 = 7;

pub fn failure_alert(context: &ScheduleFailureAlertContext, system: &NamedTimeZone) -> CardText {
    let task = &context.task;
    let mut lines = vec![lf!(
        "Task **%@** (%@) has failed %d times in a row (threshold: %d).",
        escape_markdown_inline(&task.name),
        format!("`{}`", task.short_id()),
        context.consecutive_failures,
        context.threshold
    )];
    if !context.recent_failures.is_empty() {
        lines.push(String::new());
        lines.push(format!("**{}**", l("Recent Failures")));
        for failure in context.recent_failures.iter().take(3) {
            let ts = format_local_timestamp(failure.completed_at.unwrap_or(failure.finished_at), system.tz);
            let raw = failure.detail.trim();
            let summary = if raw.is_empty() { failure.outcome.raw().to_string() } else { raw.to_string() };
            lines.push(format!(
                "• `{ts}` [`{}`] {}",
                failure.outcome.raw(),
                escape_markdown_inline(&summary)
            ));
        }
    }
    lines.push(String::new());
    lines.push(lf!(
        "Run %@ to inspect full history.",
        format!("`fugue feishu schedule runs {}`", task.short_id())
    ));
    (
        format!("🚨 {}", lf!("Scheduled Task Failing: %@", task.name.clone())),
        lf!("%d consecutive failures", context.consecutive_failures),
        "red",
        lines.join("\n"),
    )
}

pub fn blocked_reminder(context: &ScheduleBlockedReminderContext) -> CardText {
    let task = &context.task;
    let minutes = ((context.blocked_duration / 60.0).floor() as i64).max(1);
    let lines = [
        lf!(
            "Scheduled task **%@** (%@) has been waiting for input for %d minutes.",
            escape_markdown_inline(&task.name),
            format!("`{}`", task.short_id()),
            minutes
        ),
        l("Check the task's topic thread or terminal tab in Fugue to respond and let it continue."),
    ];
    (
        format!("⏳ {}", lf!("Action Needed: %@", task.name.clone())),
        l("Waiting for you"),
        "orange",
        lines.join("\n"),
    )
}

/// `formatScheduleRunArgument`: a task name as `/schedule run` takes it.
pub fn format_schedule_run_argument(task_name: &str) -> String {
    let trimmed = task_name.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.chars().any(|c| c.is_whitespace() || c == '"' || c == '\'') {
        return format!("\"{}\"", trimmed.replace('"', "\\\""));
    }
    trimmed.to_string()
}

/// `buildScheduledMissedAlertCardContent`.
pub fn missed_alert(context: &ScheduleMissedAlertContext, system: &NamedTimeZone) -> Option<CardText> {
    let precondition_note =
        || l("This task has a precondition and multiple triggers configured; a later trigger may catch it up automatically.");
    if context.items.is_empty() {
        return None;
    }
    if context.items.len() == 1 {
        let item = &context.items[0];
        let missed = format_local_timestamp(item.scheduled_for, system.tz);
        let next = item
            .next_run_at
            .map(|d| format_local_timestamp(d, system.tz))
            .unwrap_or_else(|| l("None"));
        let run_arg = format_schedule_run_argument(&item.task.name);
        let mut lines = vec![
            format!("**{}** (`{}`)", escape_markdown_inline(&item.task.name), item.task.short_id()),
            format!("• {}: `{missed}`", l("Missed scheduled time")),
            format!("• {}", l("Possible cause: Fugue was not running, or your Mac was asleep or offline.")),
            format!("• {}: `{next}`", l("Next scheduled run")),
        ];
        if item.task.precondition.as_ref().is_some_and(|p| p.enabled) {
            lines.push(format!("• {}", precondition_note()));
        }
        lines.push(String::new());
        lines.push(lf!(
            "To catch up now, send %@ in Feishu or run %@ in terminal.",
            format!("`/schedule run {run_arg}`"),
            format!("`fugue feishu schedule run {run_arg}`")
        ));
        return Some((
            format!("⏰ {}", lf!("Missed Scheduled Task: %@", item.task.name.clone())),
            l("Missed"),
            "orange",
            lines.join("\n"),
        ));
    }
    let mut lines = vec![
        l("Possible cause: Fugue was not running, or your Mac was asleep or offline."),
        String::new(),
    ];
    for item in &context.items {
        let missed = format_local_timestamp(item.scheduled_for, system.tz);
        let next = item
            .next_run_at
            .map(|d| format_local_timestamp(d, system.tz))
            .unwrap_or_else(|| l("None"));
        let pre = if item.task.precondition.as_ref().is_some_and(|p| p.enabled) {
            format!(" · {}", precondition_note())
        } else {
            String::new()
        };
        lines.push(lf!(
            "• **%@** (%@) — missed `%@` · next `%@`%@",
            escape_markdown_inline(&item.task.name),
            format!("`{}`", item.task.short_id()),
            missed,
            next,
            pre
        ));
    }
    lines.push(String::new());
    let placeholder = l("<task name>");
    lines.push(lf!(
        "To catch up a task now, send %@ in Feishu or run %@ in terminal.",
        format!("`/schedule run {placeholder}`"),
        format!("`fugue feishu schedule run {placeholder}`")
    ));
    Some((
        format!("⏰ {}", lf!("Missed %d Scheduled Tasks", context.items.len())),
        lf!("%d missed", context.items.len()),
        "orange",
        lines.join("\n"),
    ))
}

/// `sendScheduledCalendarAlertCard`. `custom_calendars_path` is where this server reads custom
/// calendars; it replaces the app's path in the texts.
pub fn calendar_alert(context: &ScheduleCalendarAlertContext, custom_calendars_path: &str) -> CardText {
    let at_path = |text: String| text.replace(APP_CALENDARS_PATH, custom_calendars_path);
    let escaped_cal = escape_markdown_inline(&context.calendar_display_name);
    let is_custom = context.calendar_source == Some(CalendarSourceKind::Local)
        || (context.calendar_source.is_none() && context.calendar_id != CHINA_CALENDAR_ID);
    let is_china = !is_custom && context.calendar_id == CHINA_CALENDAR_ID;
    let mut lines: Vec<String> = Vec::new();
    match context.kind {
        CalendarAlertKind::ExpiringSoon => {
            let days = context.days_remaining.unwrap_or(0).max(0);
            let end = context.coverage_end.clone().unwrap_or_default();
            let title = format!("📅 {}", lf!("Work Calendar Expiring Soon: %@", context.calendar_display_name.clone()));
            let tag = if days == 0 { l("Expires today") } else { lf!("%d days left", days) };
            let color = if days <= CALENDAR_EXPIRY_DAILY_THRESHOLD_DAYS { "red" } else { "orange" };
            if days == 0 {
                lines.push(lf!(
                    "Work calendar **%@** (%@) expires today (**%@**) and has no data for the next year yet.",
                    escaped_cal.clone(),
                    format!("`{}`", context.calendar_id),
                    end
                ));
            } else {
                lines.push(lf!(
                    "Work calendar **%@** (%@) expires on **%@** (%d days left) and has no data for the next year yet.",
                    escaped_cal.clone(),
                    format!("`{}`", context.calendar_id),
                    end,
                    days
                ));
            }
            if !context.affected_tasks.is_empty() {
                lines.push(String::new());
                lines.push(format!("**{}**", l("Affected Tasks")));
                for task in context.affected_tasks.iter().take(10) {
                    lines.push(format!("• **{}** (`{}`)", escape_markdown_inline(&task.name), task.short_id()));
                }
            }
            lines.push(String::new());
            if is_china {
                if context.auto_update_enabled {
                    lines.push(at_path(l("Automatic updates will fetch next year's schedule once published, or you can run `fugue feishu schedule calendars --refresh`, or add a custom definition to `~/Library/Application Support/Fugue/feishu-work-calendars.json`.")));
                } else {
                    lines.push(at_path(l("Enable automatic calendar updates or add next year's schedule to `~/Library/Application Support/Fugue/feishu-work-calendars.json`.")));
                }
            } else {
                lines.push(at_path(l("Update this custom calendar in `~/Library/Application Support/Fugue/feishu-work-calendars.json` to extend its coverage.")));
            }
            (title, tag, color, lines.join("\n"))
        }
        CalendarAlertKind::OutOfCoverage => {
            let title = format!("⚠️ {}", lf!("Work Calendar Out of Coverage: %@", context.calendar_display_name.clone()));
            let failed = context.out_of_coverage_date.clone().unwrap_or_default();
            let end = context.coverage_end.clone().unwrap_or_default();
            if let Some(task) = context.affected_tasks.first() {
                let escaped_task = escape_markdown_inline(&task.name);
                if !end.is_empty() {
                    lines.push(lf!(
                        "Scheduled task **%@** (%@) failed because **%@** is outside work calendar **%@** (%@) coverage (ended **%@**).",
                        escaped_task,
                        format!("`{}`", task.short_id()),
                        failed,
                        escaped_cal.clone(),
                        format!("`{}`", context.calendar_id),
                        end
                    ));
                } else {
                    lines.push(lf!(
                        "Scheduled task **%@** (%@) failed because **%@** is outside work calendar **%@** (%@) coverage.",
                        escaped_task,
                        format!("`{}`", task.short_id()),
                        failed,
                        escaped_cal.clone(),
                        format!("`{}`", context.calendar_id)
                    ));
                }
            }
            lines.push(l("The task will remain active and automatically recover once updated calendar data is available."));
            lines.push(String::new());
            if is_china {
                lines.push(at_path(l("Run `fugue feishu schedule calendars --refresh` to check for updates, or add updated data to `~/Library/Application Support/Fugue/feishu-work-calendars.json`.")));
            } else {
                lines.push(at_path(l("Update this custom calendar in `~/Library/Application Support/Fugue/feishu-work-calendars.json` to extend its coverage.")));
            }
            (title, l("Calendar Expired"), "red", lines.join("\n"))
        }
    }
}
