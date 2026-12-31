//! Cron expressions and when a scheduled task fires: a port of
//! `apps/macos/Sources/Terminal/FeishuCronSchedule.swift` (`FeishuCronExpression` and the behaviour of
//! `FeishuScheduleTrigger`, whose data type is `types::ScheduleTrigger`).

use super::calendar::{self, desired_status, resolve_local};
use super::timezone::{self, NamedTimeZone};
use super::types::{CalendarCheck, CalendarDayType, CalendarReason, CalendarStatus, ScheduleTrigger};
use chrono::{DateTime, Datelike, Duration, NaiveDate, NaiveDateTime, TimeZone, Timelike, Utc};
use chrono_tz::Tz;
use std::collections::BTreeSet;
use std::fmt;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CronParseError {
    InvalidFieldCount(usize),
    InvalidField { field: String, token: String },
    OutOfRange { field: String, value: i64, min: i64, max: i64 },
    InvalidStep { field: String, token: String },
}

impl fmt::Display for CronParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidFieldCount(count) => write!(
                f,
                "Cron expression must have 5 fields (minute hour day month weekday); found {count}."
            ),
            Self::InvalidField { field, token } => write!(f, "Invalid cron {field} field: '{token}'."),
            Self::OutOfRange { field, value, min, max } => {
                write!(f, "Cron {field} value {value} is out of range ({min}–{max}).")
            }
            Self::InvalidStep { field, token } => write!(f, "Invalid cron {field} step: '{token}'."),
        }
    }
}

impl std::error::Error for CronParseError {}

/// Standard 5-field cron (`minute hour day-of-month month day-of-week`): `*`, `*/n`, `a`, `a-b`,
/// `a-b/n`, lists, `JAN`–`DEC`, `SUN`–`SAT` (0 and 7 are Sunday) and `@daily`-style macros.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CronExpression {
    pub raw_expression: String,
    pub minutes: BTreeSet<u32>,
    pub hours: BTreeSet<u32>,
    pub days_of_month: BTreeSet<u32>,
    pub months: BTreeSet<u32>,
    /// 0 = Sunday.
    pub days_of_week: BTreeSet<u32>,
    pub is_day_of_month_wildcard: bool,
    pub is_day_of_week_wildcard: bool,
}

const MONTH_ALIASES: [(&str, i64); 12] = [
    ("JAN", 1), ("FEB", 2), ("MAR", 3), ("APR", 4), ("MAY", 5), ("JUN", 6),
    ("JUL", 7), ("AUG", 8), ("SEP", 9), ("OCT", 10), ("NOV", 11), ("DEC", 12),
];
const WEEKDAY_ALIASES: [(&str, i64); 7] =
    [("SUN", 0), ("MON", 1), ("TUE", 2), ("WED", 3), ("THU", 4), ("FRI", 5), ("SAT", 6)];

impl CronExpression {
    pub fn parse(expression: &str) -> Result<Self, CronParseError> {
        let trimmed = expression.trim();
        let expanded = expand_macro(trimmed);
        let fields: Vec<&str> = expanded.split_whitespace().collect();
        if fields.len() != 5 {
            return Err(CronParseError::InvalidFieldCount(fields.len()));
        }
        Ok(Self {
            raw_expression: trimmed.to_string(),
            minutes: parse_field(fields[0], "minute", 0, 59, &[], false)?,
            hours: parse_field(fields[1], "hour", 0, 23, &[], false)?,
            days_of_month: parse_field(fields[2], "day-of-month", 1, 31, &[], false)?,
            months: parse_field(fields[3], "month", 1, 12, &MONTH_ALIASES, false)?,
            days_of_week: parse_field(fields[4], "day-of-week", 0, 7, &WEEKDAY_ALIASES, true)?,
            is_day_of_month_wildcard: fields[2] == "*",
            is_day_of_week_wildcard: fields[4] == "*",
        })
    }

    /// Whether `date`'s minute in `tz` is one the expression fires at.
    pub fn matches(&self, date: DateTime<Utc>, tz: Tz) -> bool {
        let local = date.with_timezone(&tz);
        self.months.contains(&local.month())
            && self.hours.contains(&local.hour())
            && self.minutes.contains(&local.minute())
            && self.day_matches(local.day(), local.weekday().num_days_from_sunday())
    }

    fn day_matches(&self, day_of_month: u32, day_of_week: u32) -> bool {
        let dom = self.days_of_month.contains(&day_of_month);
        let dow = self.days_of_week.contains(&day_of_week);
        if !self.is_day_of_month_wildcard && !self.is_day_of_week_wildcard {
            // Vixie cron: either constrained day field may match.
            dom || dow
        } else {
            dom && dow
        }
    }

    /// The earliest fire instant strictly after `after` (from the next whole minute), within
    /// `max_years_ahead` years. A wall time the clock skips (a DST gap) does not fire; one it
    /// repeats fires at its first occurrence.
    pub fn next_fire_date(&self, after: DateTime<Utc>, tz: Tz, max_years_ahead: i32) -> Option<DateTime<Utc>> {
        let truncated = after.timestamp().div_euclid(60) * 60;
        let first = Utc.timestamp_opt(truncated + 60, 0).single()?;
        let start_local = first.with_timezone(&tz);
        let limit_date = NaiveDate::from_ymd_opt(start_local.year() + max_years_ahead, start_local.month(), 1)?
            + Duration::days(start_local.day() as i64);
        let mut day = start_local.date_naive();
        while day <= limit_date {
            if self.months.contains(&day.month())
                && self.day_matches(day.day(), day.weekday().num_days_from_sunday())
            {
                for &hour in &self.hours {
                    for &minute in &self.minutes {
                        let Some(naive) = day.and_hms_opt(hour, minute, 0) else { continue };
                        let Some(instant) = resolve_exact(tz, naive) else { continue };
                        if instant >= first {
                            return Some(instant);
                        }
                    }
                }
            }
            day = day.succ_opt()?;
        }
        None
    }

    /// `next_fire_date` with the Swift default horizon of five years.
    pub fn next_fire_date_default(&self, after: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
        self.next_fire_date(after, tz, 5)
    }
}

/// The instant of a local wall time that exists (earliest when repeated); `None` in a gap.
fn resolve_exact(tz: Tz, naive: NaiveDateTime) -> Option<DateTime<Utc>> {
    tz.from_local_datetime(&naive).earliest().map(|d| d.with_timezone(&Utc))
}

fn expand_macro(expr: &str) -> String {
    match expr.to_lowercase().as_str() {
        "@yearly" | "@annually" => "0 0 1 1 *".into(),
        "@monthly" => "0 0 1 * *".into(),
        "@weekly" => "0 0 * * 0".into(),
        "@daily" | "@midnight" => "0 0 * * *".into(),
        "@hourly" => "0 * * * *".into(),
        _ => expr.to_string(),
    }
}

fn parse_atom(token: &str, aliases: &[(&str, i64)]) -> Option<i64> {
    if let Ok(n) = token.parse::<i64>() {
        // Swift's `Int(_:)` takes an optional sign but no whitespace; Rust's parse agrees.
        return Some(n);
    }
    let upper = token.to_uppercase();
    aliases.iter().find(|(k, _)| *k == upper).map(|(_, v)| *v)
}

fn parse_field(
    raw: &str,
    name: &str,
    min: i64,
    max: i64,
    aliases: &[(&str, i64)],
    sunday_seven: bool,
) -> Result<BTreeSet<u32>, CronParseError> {
    let invalid = |token: &str| CronParseError::InvalidField { field: name.into(), token: token.into() };
    let normalize = |v: i64| if sunday_seven && v == 7 { 0 } else { v };
    let wildcard_end = if sunday_seven && max == 7 { 6 } else { max };
    let mut result = BTreeSet::new();
    for part in raw.split(',') {
        if part.is_empty() {
            return Err(invalid(raw));
        }
        let slash: Vec<&str> = part.split('/').collect();
        if slash.len() > 2 {
            return Err(CronParseError::InvalidStep { field: name.into(), token: part.into() });
        }
        let base = slash[0];
        let step = if slash.len() == 2 {
            match slash[1].parse::<i64>() {
                Ok(s) if s > 0 => s,
                _ => return Err(CronParseError::InvalidStep { field: name.into(), token: part.into() }),
            }
        } else {
            1
        };
        let (start, end) = if base == "*" {
            (min, wildcard_end)
        } else if base.contains('-') {
            let bounds: Vec<&str> = base.split('-').collect();
            if bounds.len() != 2 {
                return Err(invalid(part));
            }
            let (Some(lhs), Some(rhs)) = (parse_atom(bounds[0], aliases), parse_atom(bounds[1], aliases)) else {
                return Err(invalid(part));
            };
            for v in [lhs, rhs] {
                if !(min..=max).contains(&v) {
                    return Err(CronParseError::OutOfRange { field: name.into(), value: v, min, max });
                }
            }
            if lhs > rhs {
                return Err(invalid(part));
            }
            (lhs, rhs)
        } else {
            let Some(single) = parse_atom(base, aliases) else { return Err(invalid(part)) };
            if !(min..=max).contains(&single) {
                return Err(CronParseError::OutOfRange { field: name.into(), value: single, min, max });
            }
            (single, if slash.len() == 2 { wildcard_end } else { single })
        };
        let mut v = start;
        while v <= end {
            result.insert(normalize(v) as u32);
            v += step;
        }
    }
    if result.is_empty() {
        return Err(invalid(raw));
    }
    Ok(result)
}

/// Why a trigger is not valid (`FeishuScheduleTrigger.validate`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TriggerValidationError {
    Cron(CronParseError),
    InvalidTimeZone(String),
}

impl fmt::Display for TriggerValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cron(e) => e.fmt(f),
            Self::InvalidTimeZone(tz) => f.write_str(&fugue_conversations::lf!(
                "Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).",
                tz
            )),
        }
    }
}

impl std::error::Error for TriggerValidationError {}

impl From<CronParseError> for TriggerValidationError {
    fn from(e: CronParseError) -> Self {
        Self::Cron(e)
    }
}

pub const MIN_CATCH_UP_GRACE_SECONDS: i64 = 120;
pub const MAX_CATCH_UP_GRACE_SECONDS: i64 = 2 * 60 * 60;
/// `maxCandidates` default of `nextEligibleRun`.
pub const DEFAULT_MAX_CANDIDATES: usize = 10_000;

impl ScheduleTrigger {
    pub fn kind_label(&self) -> &'static str {
        match self {
            Self::Cron { .. } => "cron",
            Self::Once { .. } => "once",
            Self::Interval { .. } => "interval",
        }
    }

    pub fn is_once(&self) -> bool {
        matches!(self, Self::Once { .. })
    }

    /// The zone the trigger runs in: a cron trigger's own valid zone, else the bridge's valid
    /// default zone, else the system zone.
    pub fn runtime_time_zone(&self, default_time_zone_id: Option<&str>, system: &NamedTimeZone) -> NamedTimeZone {
        if let Self::Cron { time_zone_id: Some(id), .. } = self {
            if let Some(named) = NamedTimeZone::named(id) {
                return named;
            }
        }
        if let Some(named) = default_time_zone_id.and_then(NamedTimeZone::named) {
            return named;
        }
        system.clone()
    }

    pub fn runtime_time_zone_identifier(&self, default_time_zone_id: Option<&str>, system: &NamedTimeZone) -> String {
        self.runtime_time_zone(default_time_zone_id, system).identifier
    }

    /// `FeishuScheduledTask.resolvedTimeZoneSource`: `task`, `default` or `system`.
    pub fn resolved_time_zone_source(&self, default_time_zone_id: Option<&str>) -> &'static str {
        if let Self::Cron { time_zone_id: Some(id), .. } = self {
            if timezone::validated_identifier(id).is_some() {
                return "task";
            }
        }
        if default_time_zone_id.and_then(timezone::validated_identifier).is_some() {
            return "default";
        }
        "system"
    }

    /// The trigger as lists show it. A cron zone is named unless it is the system's (`system`).
    pub fn display_summary(&self, system: &NamedTimeZone) -> String {
        match self {
            Self::Cron { expression, time_zone_id } => match time_zone_id {
                Some(tz) if !tz.is_empty() && *tz != system.identifier => format!("{expression} ({tz})"),
                _ => expression.clone(),
            },
            Self::Once { at } => format_local_timestamp(*at, system.tz),
            Self::Interval { minutes } => fugue_conversations::lf!("Every %d min", *minutes),
        }
    }

    pub fn validate(&self) -> Result<(), TriggerValidationError> {
        match self {
            Self::Cron { expression, time_zone_id } => {
                CronExpression::parse(expression)?;
                if let Some(tz) = time_zone_id {
                    if !tz.is_empty() && timezone::validated_identifier(tz).is_none() {
                        return Err(TriggerValidationError::InvalidTimeZone(tz.clone()));
                    }
                }
                Ok(())
            }
            Self::Once { .. } => Ok(()),
            Self::Interval { minutes } => {
                if (1..=10_080).contains(minutes) {
                    Ok(())
                } else {
                    Err(CronParseError::OutOfRange { field: "interval".into(), value: *minutes, min: 1, max: 10_080 }
                        .into())
                }
            }
        }
    }

    /// How late a fire may still run: half its period, clamped to 2 min..2 h; `None` for a
    /// one-shot trigger (it always runs).
    pub fn catch_up_grace_window(
        &self,
        scheduled_at: DateTime<Utc>,
        default_time_zone_id: Option<&str>,
        system: &NamedTimeZone,
    ) -> Option<Duration> {
        let period = match self {
            Self::Once { .. } => return None,
            Self::Interval { minutes } => (*minutes).max(1) * 60,
            Self::Cron { .. } => match self.next_raw_fire_date(scheduled_at, default_time_zone_id, system) {
                Some(next) if next > scheduled_at => (next - scheduled_at).num_seconds(),
                _ => MIN_CATCH_UP_GRACE_SECONDS,
            },
        };
        let half = period.div_euclid(2);
        Some(Duration::seconds(half.clamp(MIN_CATCH_UP_GRACE_SECONDS, MAX_CATCH_UP_GRACE_SECONDS)))
    }

    /// The next fire after `after`, ignoring any calendar.
    pub fn next_raw_fire_date(
        &self,
        after: DateTime<Utc>,
        default_time_zone_id: Option<&str>,
        system: &NamedTimeZone,
    ) -> Option<DateTime<Utc>> {
        match self {
            Self::Cron { expression, .. } => {
                let parsed = CronExpression::parse(expression).ok()?;
                let tz = self.runtime_time_zone(default_time_zone_id, system).tz;
                parsed.next_fire_date_default(after, tz)
            }
            Self::Once { at } => (*at > after).then_some(*at),
            Self::Interval { minutes } => (*minutes > 0).then(|| after + Duration::minutes(*minutes)),
        }
    }

    /// The next fire after `now` on a day the bound calendar allows (`calendar_id`/`day_type`).
    /// Non-matching days are skipped a day at a time. Past the calendar's coverage it returns the
    /// trigger's next fire with a `calendar_out_of_coverage` check, so the run fails visibly
    /// instead of the task stopping. A one-shot trigger with a calendar gets no date and a
    /// `calendar_once_unsupported` check.
    #[allow(clippy::too_many_arguments)]
    pub fn next_eligible_run(
        &self,
        now: DateTime<Utc>,
        calendar_id: Option<&str>,
        day_type: CalendarDayType,
        local_file: Option<&Path>,
        auto_file: Option<&Path>,
        max_candidates: usize,
        default_time_zone_id: Option<&str>,
        system: &NamedTimeZone,
    ) -> (Option<DateTime<Utc>>, Option<CalendarCheck>) {
        let Some(normalized) = calendar::normalize_calendar_id(calendar_id) else {
            return (self.next_raw_fire_date(now, default_time_zone_id, system), None);
        };
        if self.is_once() {
            let check = calendar::check_for_task(Some(&normalized), day_type, true, now, local_file, auto_file);
            return (None, check);
        }
        let definition = match calendar::resolve(&normalized, local_file, auto_file) {
            Ok(def) => def,
            Err(_) => {
                let check = calendar::check_for_task(Some(&normalized), day_type, false, now, local_file, auto_file);
                return (None, check);
            }
        };
        let current_check = calendar::check_for_task(Some(&normalized), day_type, false, now, local_file, auto_file);

        let mut candidate = self.next_raw_fire_date(now, default_time_zone_id, system);
        let cal_tz = definition.resolved_time_zone();
        let mut iterations = 0;
        while let Some(current) = candidate {
            if iterations >= max_candidates {
                break;
            }
            iterations += 1;
            let candidate_check = calendar::check(&definition, &normalized, current);
            if candidate_check.status == CalendarStatus::Error {
                if candidate_check.date.as_deref().is_some_and(|d| d > definition.coverage.end.as_str()) {
                    let mut out_of_range = candidate_check;
                    out_of_range.day_type = Some(day_type);
                    out_of_range.matches = Some(false);
                    return (Some(current), Some(out_of_range));
                }
            } else if candidate_check.status == desired_status(day_type) {
                return (Some(current), current_check);
            }
            let Some(midnight) = calendar::next_local_midnight(current, cal_tz) else { break };
            candidate = match self {
                Self::Cron { .. } => {
                    self.next_raw_fire_date(midnight - Duration::seconds(1), default_time_zone_id, system)
                }
                Self::Interval { minutes } => {
                    let step = (*minutes).max(1) * 60;
                    let delta = (midnight - current).num_seconds();
                    let jumps = ((delta + step - 1).div_euclid(step)).max(1);
                    Some(current + Duration::seconds(jumps * step))
                }
                Self::Once { .. } => None,
            };
        }

        let mut error_check = current_check.unwrap_or(CalendarCheck {
            calendar: normalized.clone(),
            status: CalendarStatus::Error,
            reason: CalendarReason::ScheduleExhausted,
            date: None,
            time_zone: None,
            display_names: None,
            day_type: Some(day_type),
            matches: Some(false),
        });
        error_check.status = CalendarStatus::Error;
        error_check.reason =
            if candidate.is_some() { CalendarReason::SearchLimit } else { CalendarReason::ScheduleExhausted };
        error_check.matches = Some(false);
        (None, Some(error_check))
    }

    /// `parseOnceDate`: RFC 3339 (with or without fractions), else `yyyy-MM-dd[T ]HH:mm[:ss]` in `tz`.
    pub fn parse_once_date(raw: &str, tz: Tz) -> Option<DateTime<Utc>> {
        parse_once_date(raw, tz)
    }

    /// `formatLocalTimestamp`: `yyyy-MM-dd HH:mm` in `tz`.
    pub fn format_local_timestamp(date: DateTime<Utc>, tz: Tz) -> String {
        format_local_timestamp(date, tz)
    }
}

/// `FeishuScheduleTrigger.parseOnceDate` (the local formats read in `tz`).
pub fn parse_once_date(raw: &str, tz: Tz) -> Option<DateTime<Utc>> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(d) = DateTime::parse_from_rfc3339(trimmed) {
        return Some(d.with_timezone(&Utc));
    }
    for fmt in ["%Y-%m-%dT%H:%M:%S", "%Y-%m-%dT%H:%M", "%Y-%m-%d %H:%M:%S", "%Y-%m-%d %H:%M"] {
        if let Ok(naive) = NaiveDateTime::parse_from_str(trimmed, fmt) {
            return resolve_local(tz, naive);
        }
    }
    None
}

/// `FeishuScheduleTrigger.formatLocalTimestamp` (in `tz`).
pub fn format_local_timestamp(date: DateTime<Utc>, tz: Tz) -> String {
    date.with_timezone(&tz).format("%Y-%m-%d %H:%M").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::calendar::tests::shanghai_date;

    fn tz(name: &str) -> Tz {
        name.parse().unwrap()
    }

    fn utc_date(y: i32, m: u32, d: u32, h: u32, min: u32) -> DateTime<Utc> {
        Utc.with_ymd_and_hms(y, m, d, h, min, 0).unwrap()
    }

    fn la() -> NamedTimeZone {
        NamedTimeZone::named("America/Los_Angeles").unwrap()
    }

    #[test]
    fn cron_parser_supports_lists_ranges_steps_and_aliases() {
        let sh = tz("Asia/Shanghai");
        let expr = CronExpression::parse("30 7,8 * * 1-5").unwrap();
        let fri_morning = shanghai_date(2026, 11, 27, 7, 30);
        assert!(expr.matches(fri_morning, sh));
        let next = expr.next_fire_date_default(fri_morning, sh).unwrap();
        assert_eq!(next, shanghai_date(2026, 11, 27, 8, 30));
        let after_fri = expr.next_fire_date_default(next, sh).unwrap();
        assert_eq!(after_fri, shanghai_date(2026, 11, 30, 7, 30));

        let sunday7 = CronExpression::parse("0 10 * * 7").unwrap();
        assert!(sunday7.matches(shanghai_date(2026, 11, 29, 10, 0), sh));

        assert!(CronExpression::parse("invalid cron").is_err());
        assert!(CronExpression::parse("60 9 * * *").is_err());
    }

    #[test]
    fn cron_macros_aliases_steps_and_errors() {
        let e = CronExpression::parse("@daily").unwrap();
        assert_eq!(e.raw_expression, "@daily");
        assert_eq!(e.minutes, BTreeSet::from([0]));
        assert_eq!(e.hours, BTreeSet::from([0]));
        let e = CronExpression::parse("*/15 9-17/4 * JAN,mar MON-FRI").unwrap();
        assert_eq!(e.minutes, BTreeSet::from([0, 15, 30, 45]));
        assert_eq!(e.hours, BTreeSet::from([9, 13, 17]));
        assert_eq!(e.months, BTreeSet::from([1, 3]));
        assert_eq!(e.days_of_week, BTreeSet::from([1, 2, 3, 4, 5]));
        let e = CronExpression::parse("0 0 * * 5/1").unwrap();
        assert_eq!(e.days_of_week, BTreeSet::from([5, 6]));
        assert_eq!(CronExpression::parse("0 9 * *"), Err(CronParseError::InvalidFieldCount(4)));
        assert!(matches!(CronExpression::parse("0 9 * * */0"), Err(CronParseError::InvalidStep { .. })));
        assert!(matches!(CronExpression::parse("0 9 5-3 * *"), Err(CronParseError::InvalidField { .. })));
        assert!(matches!(CronExpression::parse("0 24 * * *"), Err(CronParseError::OutOfRange { .. })));
        assert!(matches!(CronExpression::parse("0 9 ,1 * *"), Err(CronParseError::InvalidField { .. })));
        assert_eq!(
            CronExpression::parse("60 9 * * *").unwrap_err().to_string(),
            "Cron minute value 60 is out of range (0–59)."
        );
    }

    #[test]
    fn day_of_month_and_week_union_when_both_constrained() {
        let utc = Tz::UTC;
        // 1st of month OR Monday.
        let e = CronExpression::parse("0 9 1 * 1").unwrap();
        assert!(e.matches(utc_date(2026, 12, 1, 9, 0), utc)); // Tuesday the 1st
        assert!(e.matches(utc_date(2026, 12, 7, 9, 0), utc)); // Monday
        assert!(!e.matches(utc_date(2026, 12, 8, 9, 0), utc));
        // Wildcard dom: weekday only.
        let e = CronExpression::parse("0 9 * * 1").unwrap();
        assert!(!e.matches(utc_date(2026, 12, 1, 9, 0), utc));
    }

    #[test]
    fn next_fire_date_skips_dst_gap_and_handles_month_jumps() {
        let ny = tz("America/New_York");
        // 2026-03-08 02:30 does not exist in New York.
        let e = CronExpression::parse("30 2 * * *").unwrap();
        let next = e.next_fire_date_default(utc_date(2026, 3, 7, 12, 0), ny).unwrap();
        assert_eq!(next.with_timezone(&ny).format("%Y-%m-%d %H:%M").to_string(), "2026-03-09 02:30");
        // Feb 30 never comes; Feb 29 2028 does.
        let e = CronExpression::parse("0 0 29 2 *").unwrap();
        let next = e.next_fire_date_default(utc_date(2026, 3, 1, 0, 0), Tz::UTC).unwrap();
        assert_eq!(next, utc_date(2028, 2, 29, 0, 0));
        assert_eq!(CronExpression::parse("0 0 30 2 *").unwrap().next_fire_date_default(utc_date(2026, 1, 1, 0, 0), Tz::UTC), None);
        // Strictly after: the same minute does not fire again.
        let e = CronExpression::parse("* * * * *").unwrap();
        let at = Utc.with_ymd_and_hms(2026, 12, 1, 9, 0, 30).unwrap();
        assert_eq!(e.next_fire_date_default(at, Tz::UTC), Some(utc_date(2026, 12, 1, 9, 1)));
    }

    #[test]
    fn next_eligible_run_skips_china_labor_day_and_hits_makeup_saturday() {
        let trigger = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Shanghai".into()) };
        let sys = NamedTimeZone::utc();
        let run = |after, day| {
            trigger.next_eligible_run(after, Some("cn"), day, None, None, DEFAULT_MAX_CANDIDATES, None, &sys)
        };
        assert_eq!(run(shanghai_date(2026, 4, 30, 10, 0), CalendarDayType::Workday).0, Some(shanghai_date(2026, 5, 6, 9, 0)));
        assert_eq!(run(shanghai_date(2026, 2, 13, 10, 0), CalendarDayType::Workday).0, Some(shanghai_date(2026, 2, 14, 9, 0)));
        assert_eq!(run(shanghai_date(2026, 4, 30, 10, 0), CalendarDayType::Restday).0, Some(shanghai_date(2026, 5, 1, 9, 0)));

        let once = ScheduleTrigger::Once { at: shanghai_date(2026, 5, 6, 9, 0) };
        let (next, check) = once.next_eligible_run(
            shanghai_date(2026, 5, 1, 9, 0),
            Some("cn"),
            CalendarDayType::Workday,
            None,
            None,
            DEFAULT_MAX_CANDIDATES,
            None,
            &sys,
        );
        assert_eq!(next, None);
        assert_eq!(check.unwrap().reason, CalendarReason::CalendarOnceUnsupported);
    }

    #[test]
    fn next_eligible_run_past_coverage_keeps_the_trigger_cadence() {
        let trigger = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Shanghai".into()) };
        let sys = NamedTimeZone::utc();
        let (next, check) = trigger.next_eligible_run(
            shanghai_date(2027, 12, 31, 10, 0),
            Some("cn"),
            CalendarDayType::Workday,
            None,
            None,
            DEFAULT_MAX_CANDIDATES,
            None,
            &sys,
        );
        assert_eq!(next, Some(shanghai_date(2028, 1, 1, 9, 0)));
        let check = check.unwrap();
        assert_eq!(check.reason, CalendarReason::CalendarOutOfCoverage);
        assert_eq!(check.matches, Some(false));
        assert_eq!(check.day_type, Some(CalendarDayType::Workday));

        // Interval triggers jump whole steps to the next local midnight.
        let every = ScheduleTrigger::Interval { minutes: 60 };
        let (next, _) = every.next_eligible_run(
            shanghai_date(2026, 4, 30, 23, 30),
            Some("cn"),
            CalendarDayType::Workday,
            None,
            None,
            DEFAULT_MAX_CANDIDATES,
            None,
            &sys,
        );
        // 05-01..05-05 rest; the first hourly step on 05-06 local.
        assert_eq!(next, Some(shanghai_date(2026, 5, 6, 0, 30)));

        // Without a calendar: the raw next fire, no check.
        let (next, check) =
            every.next_eligible_run(utc_date(2026, 1, 1, 0, 0), Some("none"), CalendarDayType::Workday, None, None, 10, None, &sys);
        assert_eq!(next, Some(utc_date(2026, 1, 1, 1, 0)));
        assert!(check.is_none());

        // A missing calendar: no date, the error check.
        let (next, check) =
            trigger.next_eligible_run(utc_date(2026, 1, 1, 0, 0), Some("nope"), CalendarDayType::Workday, None, None, 10, None, &sys);
        assert_eq!(next, None);
        assert_eq!(check.unwrap().reason, CalendarReason::CalendarMissing);

        // The search limit.
        let (next, check) = trigger.next_eligible_run(
            shanghai_date(2026, 4, 30, 10, 0),
            Some("cn"),
            CalendarDayType::Workday,
            None,
            None,
            2,
            None,
            &sys,
        );
        assert_eq!(next, None);
        let check = check.unwrap();
        assert_eq!(check.status, CalendarStatus::Error);
        assert_eq!(check.reason, CalendarReason::SearchLimit);
    }

    #[test]
    fn unified_runtime_time_zone_resolution_across_all_trigger_types() {
        let la = la();
        let explicit = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Singapore".into()) };
        assert_eq!(explicit.runtime_time_zone_identifier(Some("America/New_York"), &la), "Asia/Singapore");
        assert_eq!(explicit.runtime_time_zone(Some("America/New_York"), &la).tz, tz("Asia/Singapore"));
        assert_eq!(explicit.resolved_time_zone_source(Some("America/New_York")), "task");
        for t in [
            ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: None },
            ScheduleTrigger::Interval { minutes: 60 },
            ScheduleTrigger::Once { at: utc_date(2026, 12, 10, 1, 0) },
        ] {
            assert_eq!(t.runtime_time_zone_identifier(Some("Asia/Singapore"), &la), "Asia/Singapore");
            assert_eq!(t.resolved_time_zone_source(Some("Asia/Singapore")), "default");
            assert_eq!(t.runtime_time_zone_identifier(None, &la), "America/Los_Angeles");
            assert_eq!(t.resolved_time_zone_source(None), "system");
        }
        // An invalid explicit zone falls through.
        let bad = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("GMT+8".into()) };
        assert_eq!(bad.runtime_time_zone_identifier(None, &la), "America/Los_Angeles");
    }

    #[test]
    fn task_fires_on_asia_singapore_time_when_system_time_zone_is_los_angeles() {
        let la = la();
        let trigger = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Singapore".into()) };
        let next = trigger.next_raw_fire_date(utc_date(2026, 12, 9, 2, 0), None, &la).unwrap();
        assert_eq!(next, utc_date(2026, 12, 10, 1, 0)); // 09:00 SGT
        let legacy = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: None };
        let next = legacy.next_raw_fire_date(utc_date(2026, 12, 9, 2, 0), None, &la).unwrap();
        assert_eq!(next, utc_date(2026, 12, 9, 17, 0)); // 09:00 PST
        let next = legacy.next_raw_fire_date(utc_date(2026, 12, 9, 2, 0), Some("Asia/Singapore"), &la).unwrap();
        assert_eq!(next, utc_date(2026, 12, 10, 1, 0));
    }

    #[test]
    fn validate_display_and_grace_window() {
        let la = la();
        assert!(ScheduleTrigger::Interval { minutes: 0 }.validate().is_err());
        assert!(ScheduleTrigger::Interval { minutes: 10_081 }.validate().is_err());
        assert!(ScheduleTrigger::Interval { minutes: 10_080 }.validate().is_ok());
        assert!(ScheduleTrigger::Once { at: utc_date(2026, 1, 1, 0, 0) }.validate().is_ok());
        let bad_tz = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Mars/Olympus".into()) };
        let err = bad_tz.validate().unwrap_err();
        assert_eq!(err, TriggerValidationError::InvalidTimeZone("Mars/Olympus".into()));
        assert!(err.to_string().contains("Mars/Olympus"));
        assert!(ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some(String::new()) }.validate().is_ok());

        let cron = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Tokyo".into()) };
        assert_eq!(cron.display_summary(&la), "0 9 * * * (Asia/Tokyo)");
        let same = ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("America/Los_Angeles".into()) };
        assert_eq!(same.display_summary(&la), "0 9 * * *");
        assert_eq!(
            ScheduleTrigger::Interval { minutes: 30 }.display_summary(&la),
            fugue_conversations::i18n::format_with(&fugue_conversations::i18n::l("Every %d min"), &[fugue_conversations::i18n::Arg::from(30)])
        );
        assert_eq!(ScheduleTrigger::Once { at: utc_date(2026, 12, 10, 1, 0) }.display_summary(&la), "2026-12-09 17:00");

        assert_eq!(ScheduleTrigger::Once { at: utc_date(2026, 1, 1, 0, 0) }.catch_up_grace_window(utc_date(2026, 1, 1, 0, 0), None, &la), None);
        let g = |t: ScheduleTrigger| t.catch_up_grace_window(utc_date(2026, 1, 1, 9, 0), Some("UTC"), &la).unwrap().num_seconds();
        assert_eq!(g(ScheduleTrigger::Interval { minutes: 1 }), 120);
        assert_eq!(g(ScheduleTrigger::Interval { minutes: 30 }), 900);
        assert_eq!(g(ScheduleTrigger::Interval { minutes: 600 }), 7200);
        assert_eq!(g(ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: None }), 7200);
        assert_eq!(g(ScheduleTrigger::Cron { expression: "*/10 * * * *".into(), time_zone_id: None }), 300);
    }

    #[test]
    fn once_dates_parse_and_format() {
        let sh = tz("Asia/Shanghai");
        assert_eq!(parse_once_date("2026-12-10T09:30:00+08:00", Tz::UTC), Some(utc_date(2026, 12, 10, 1, 30)));
        assert_eq!(parse_once_date("2026-12-10T01:30:00.250Z", Tz::UTC).map(|d| d.timestamp()), Some(utc_date(2026, 12, 10, 1, 30).timestamp()));
        assert_eq!(parse_once_date(" 2026-12-10 09:30 ", sh), Some(utc_date(2026, 12, 10, 1, 30)));
        assert_eq!(parse_once_date("2026-12-10T09:30", sh), Some(utc_date(2026, 12, 10, 1, 30)));
        assert_eq!(parse_once_date("2026-12-10 09:30:15", sh).map(|d| d.second()), Some(15));
        assert_eq!(parse_once_date("tomorrow", sh), None);
        assert_eq!(parse_once_date("", sh), None);
        assert_eq!(format_local_timestamp(utc_date(2026, 12, 10, 1, 30), sh), "2026-12-10 09:30");
    }

    #[test]
    fn kinds_and_labels() {
        assert_eq!(ScheduleTrigger::Interval { minutes: 5 }.kind_label(), "interval");
        assert_eq!(ScheduleTrigger::Once { at: utc_date(2026, 1, 1, 0, 0) }.kind_label(), "once");
        assert!(ScheduleTrigger::Once { at: utc_date(2026, 1, 1, 0, 0) }.is_once());
        assert_eq!(ScheduleTrigger::Cron { expression: "@daily".into(), time_zone_id: None }.kind_label(), "cron");
    }
}
