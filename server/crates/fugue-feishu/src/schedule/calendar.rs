//! Work calendars (statutory workdays and holidays) for scheduled tasks: a port of
//! `Sources/Fugue/FeishuWorkCalendar.swift`. The built-in China calendar, the user's custom
//! calendars (`feishu-work-calendars.json`) and the auto-updated one
//! (`feishu-work-calendars.auto.json`), both in the server's persistent directory.

use super::types::{
    CalendarCheck, CalendarDayType, CalendarDisplayNames, CalendarReason, CalendarSourceKind,
    CalendarStatus,
};
use chrono::{DateTime, Datelike, Duration, LocalResult, NaiveDate, NaiveDateTime, TimeZone, Utc};
use chrono_tz::Tz;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::str::FromStr;

pub const CHINA_CALENDAR_ID: &str = "cn";
pub const MAX_LOCAL_FILE_BYTES: u64 = 1024 * 1024;

/// `state_dir/feishu-work-calendars.json`: the user's own calendars.
pub fn default_local_calendars_path(state_dir: &Path) -> PathBuf {
    state_dir.join("feishu-work-calendars.json")
}

/// `state_dir/feishu-work-calendars.auto.json`: the calendars the updater keeps current.
pub fn default_auto_calendars_path(state_dir: &Path) -> PathBuf {
    state_dir.join("feishu-work-calendars.auto.json")
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkCalendarCoverage {
    pub start: String,
    pub end: String,
}

/// `FeishuWorkCalendarDefinition`, as the calendar files hold it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkCalendarDefinition {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_names: Option<CalendarDisplayNames>,
    pub time_zone: String,
    pub coverage: WorkCalendarCoverage,
    /// 0 = Sunday, 1 = Monday, ..., 6 = Saturday.
    pub work_week: Vec<i64>,
    pub rest_dates: Vec<String>,
    pub work_dates: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CalendarValidationError {
    InvalidTimeZone(String),
    InvalidDate(String),
    InvalidCoverage(String, String),
    InvalidWeekday(i64),
    DuplicateEntries(String),
    ConflictingDates(String),
    DateOutsideCoverage(String),
}

impl fmt::Display for CalendarValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidTimeZone(tz) => write!(f, "Invalid calendar time zone: {tz}"),
            Self::InvalidDate(date) => write!(f, "Invalid calendar date: {date}"),
            Self::InvalidCoverage(start, end) => write!(f, "Invalid calendar coverage: {start} > {end}"),
            Self::InvalidWeekday(day) => write!(f, "Invalid weekday index: {day}"),
            Self::DuplicateEntries(field) => write!(f, "Duplicate entries in calendar {field}"),
            Self::ConflictingDates(date) => write!(f, "Date appears in both restDates and workDates: {date}"),
            Self::DateOutsideCoverage(date) => write!(f, "Date is outside calendar coverage: {date}"),
        }
    }
}

impl std::error::Error for CalendarValidationError {}

impl WorkCalendarDefinition {
    pub fn validated(&self) -> Result<Self, CalendarValidationError> {
        if self.time_zone.is_empty() || self.time_zone == "Etc/Unknown" || Tz::from_str(&self.time_zone).is_err() {
            return Err(CalendarValidationError::InvalidTimeZone(self.time_zone.clone()));
        }
        if !is_valid_iso_date(&self.coverage.start) {
            return Err(CalendarValidationError::InvalidDate(self.coverage.start.clone()));
        }
        if !is_valid_iso_date(&self.coverage.end) {
            return Err(CalendarValidationError::InvalidDate(self.coverage.end.clone()));
        }
        if self.coverage.start > self.coverage.end {
            return Err(CalendarValidationError::InvalidCoverage(
                self.coverage.start.clone(),
                self.coverage.end.clone(),
            ));
        }
        let mut seen_week = HashSet::new();
        for day in &self.work_week {
            if !(0..=6).contains(day) {
                return Err(CalendarValidationError::InvalidWeekday(*day));
            }
            if !seen_week.insert(*day) {
                return Err(CalendarValidationError::DuplicateEntries("workWeek".into()));
            }
        }
        let mut rest = HashSet::new();
        for date in &self.rest_dates {
            if !is_valid_iso_date(date) {
                return Err(CalendarValidationError::InvalidDate(date.clone()));
            }
            if *date < self.coverage.start || *date > self.coverage.end {
                return Err(CalendarValidationError::DateOutsideCoverage(date.clone()));
            }
            if !rest.insert(date.clone()) {
                return Err(CalendarValidationError::DuplicateEntries("restDates".into()));
            }
        }
        let mut work = HashSet::new();
        for date in &self.work_dates {
            if !is_valid_iso_date(date) {
                return Err(CalendarValidationError::InvalidDate(date.clone()));
            }
            if *date < self.coverage.start || *date > self.coverage.end {
                return Err(CalendarValidationError::DateOutsideCoverage(date.clone()));
            }
            if !work.insert(date.clone()) {
                return Err(CalendarValidationError::DuplicateEntries("workDates".into()));
            }
            if rest.contains(date) {
                return Err(CalendarValidationError::ConflictingDates(date.clone()));
            }
        }
        Ok(self.clone())
    }

    /// The calendar's zone; UTC+8 when it names none the database knows.
    pub fn resolved_time_zone(&self) -> Tz {
        Tz::from_str(&self.time_zone).unwrap_or(Tz::Etc__GMTMinus8)
    }
}

/// `FeishuWorkCalendarDefinition.isValidISODate`: `yyyy-MM-dd` naming a real day.
pub fn is_valid_iso_date(value: &str) -> bool {
    parse_iso_date(value).is_some()
}

fn parse_iso_date(value: &str) -> Option<NaiveDate> {
    let bytes = value.as_bytes();
    if bytes.len() != 10 || bytes[4] != b'-' || bytes[7] != b'-' {
        return None;
    }
    let digits = |r: std::ops::Range<usize>| -> Option<u32> {
        let s = &value[r];
        if s.bytes().all(|b| b.is_ascii_digit()) {
            s.parse().ok()
        } else {
            None
        }
    };
    let y = digits(0..4)?;
    let m = digits(5..7)?;
    let d = digits(8..10)?;
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return None;
    }
    NaiveDate::from_ymd_opt(y as i32, m, d)
}

/// One calendar as `fugue feishu schedule calendars` and Settings list it
/// (`FeishuWorkCalendarSummary`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkCalendarSummary {
    pub id: String,
    pub kind: CalendarSourceKind,
    pub display_names: Option<CalendarDisplayNames>,
    pub time_zone: Option<String>,
    pub coverage: Option<WorkCalendarCoverage>,
    pub error: Option<String>,
}

impl WorkCalendarSummary {
    pub fn display_label(&self) -> String {
        let title = self.display_names.as_ref().map(|n| n.localized()).unwrap_or_default();
        if title.is_empty() {
            self.id.clone()
        } else {
            format!("{title} ({})", self.id)
        }
    }
}

/// A resolved calendar and where it came from (`FeishuWorkCalendarResolution`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkCalendarResolution {
    pub definition: WorkCalendarDefinition,
    pub source: CalendarSourceKind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolveError {
    Missing,
    Invalid,
}

impl fmt::Display for ResolveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Missing => write!(f, "calendar_missing"),
            Self::Invalid => write!(f, "calendar_invalid"),
        }
    }
}

impl std::error::Error for ResolveError {}

/// Official China Statutory Work Calendar for 2026–2027:
/// - 2026: 国务院办公厅《关于2026年部分节假日安排的通知》（`国办发明电〔2025〕7号`）(33 rest, 6 work)
/// - 2027: 国务院办公厅《关于2027年部分节假日安排的通知》（`国办发明电〔2026〕10号`）(29 rest, 5 work)
pub fn builtin_china() -> WorkCalendarDefinition {
    let s = |v: &[&str]| v.iter().map(|d| d.to_string()).collect::<Vec<_>>();
    WorkCalendarDefinition {
        display_names: Some(CalendarDisplayNames {
            zh: Some("中国法定工作日历".into()),
            en: Some("China Statutory Work Calendar".into()),
        }),
        time_zone: "Asia/Shanghai".into(),
        coverage: WorkCalendarCoverage { start: "2026-01-01".into(), end: "2027-12-31".into() },
        work_week: vec![1, 2, 3, 4, 5],
        rest_dates: s(&[
            // 2026
            "2026-01-01", "2026-01-02", "2026-01-03",
            "2026-02-15", "2026-02-16", "2026-02-17", "2026-02-18", "2026-02-19",
            "2026-02-20", "2026-02-21", "2026-02-22", "2026-02-23",
            "2026-04-04", "2026-04-05", "2026-04-06",
            "2026-05-01", "2026-05-02", "2026-05-03", "2026-05-04", "2026-05-05",
            "2026-06-19", "2026-06-20", "2026-06-21",
            "2026-09-25", "2026-09-26", "2026-09-27",
            "2026-10-01", "2026-10-02", "2026-10-03", "2026-10-04",
            "2026-10-05", "2026-10-06", "2026-10-07",
            // 2027
            "2027-01-01", "2027-01-02", "2027-01-03",
            "2027-02-05", "2027-02-06", "2027-02-07", "2027-02-08", "2027-02-09",
            "2027-02-10", "2027-02-11", "2027-02-12", "2027-02-13",
            "2027-04-03", "2027-04-04", "2027-04-05",
            "2027-05-01", "2027-05-02", "2027-05-03", "2027-05-04", "2027-05-05",
            "2027-06-09", "2027-09-15",
            "2027-10-01", "2027-10-02", "2027-10-03", "2027-10-04",
            "2027-10-05", "2027-10-06", "2027-10-07",
        ]),
        work_dates: s(&[
            // 2026
            "2026-01-04", "2026-02-14", "2026-02-28",
            "2026-05-09", "2026-09-20", "2026-10-10",
            // 2027
            "2027-01-31", "2027-02-14", "2027-05-08",
            "2027-09-26", "2027-10-09",
        ]),
    }
}

/// The built-in calendars by id.
pub fn builtin_calendar(id: &str) -> Option<WorkCalendarDefinition> {
    (id == CHINA_CALENDAR_ID).then(builtin_china)
}

pub fn builtin_calendar_ids() -> Vec<&'static str> {
    vec![CHINA_CALENDAR_ID]
}

/// `normalizeCalendarID`: the trimmed id, or `None` for blank, `none` or an invalid name.
pub fn normalize_calendar_id(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() || trimmed.to_lowercase() == "none" {
        return None;
    }
    is_valid_calendar_name(trimmed).then(|| trimmed.to_string())
}

/// Letters and digits, `_` and `-`, starting with a letter or digit, at most 64 characters.
pub fn is_valid_calendar_name(name: &str) -> bool {
    if name.is_empty() || name.chars().count() > 64 || name.to_lowercase() == "none" {
        return false;
    }
    let mut chars = name.chars();
    match chars.next() {
        Some(first) if first.is_alphanumeric() => {}
        _ => return false,
    }
    name.chars().all(|c| c.is_alphanumeric() || c == '_' || c == '-')
}

fn source_priority(kind: CalendarSourceKind) -> i32 {
    match kind {
        CalendarSourceKind::Local => 3,
        CalendarSourceKind::AutoUpdated => 2,
        CalendarSourceKind::Builtin => 1,
    }
}

/// The calendar `calendar_id`: of the valid candidates (custom file, auto-updated file,
/// built-in), the one covering the furthest; on a tie custom beats auto-updated beats built-in.
pub fn resolve_detailed(
    calendar_id: &str,
    local_file: Option<&Path>,
    auto_file: Option<&Path>,
) -> Result<WorkCalendarResolution, ResolveError> {
    if !is_valid_calendar_name(calendar_id) {
        return Err(ResolveError::Invalid);
    }
    let mut candidates: Vec<WorkCalendarResolution> = Vec::new();
    let mut local_had_invalid_entry = false;

    match load_local_calendars_map(local_file) {
        Ok(map) => {
            if let Some(local) = map.get(calendar_id) {
                match local.validated() {
                    Ok(valid) => candidates.push(WorkCalendarResolution { definition: valid, source: CalendarSourceKind::Local }),
                    Err(_) => local_had_invalid_entry = true,
                }
            } else if load_raw_local_calendar_objects(local_file).is_some_and(|raw| raw.contains_key(calendar_id)) {
                local_had_invalid_entry = true;
            }
        }
        Err(ResolveError::Missing) => {}
        Err(ResolveError::Invalid) => local_had_invalid_entry = true,
    }

    if let Some(auto) = load_valid_managed_calendar(calendar_id, auto_file) {
        candidates.push(WorkCalendarResolution { definition: auto, source: CalendarSourceKind::AutoUpdated });
    }

    if let Some(builtin) = builtin_calendar(calendar_id).and_then(|b| b.validated().ok()) {
        candidates.push(WorkCalendarResolution { definition: builtin, source: CalendarSourceKind::Builtin });
    }

    let winner = candidates.into_iter().reduce(|best, next| {
        let next_wins = if next.definition.coverage.end != best.definition.coverage.end {
            next.definition.coverage.end > best.definition.coverage.end
        } else {
            source_priority(next.source) > source_priority(best.source)
        };
        if next_wins {
            next
        } else {
            best
        }
    });
    if let Some(winner) = winner {
        return Ok(winner);
    }
    if local_had_invalid_entry {
        Err(ResolveError::Invalid)
    } else {
        Err(ResolveError::Missing)
    }
}

pub fn resolve(
    calendar_id: &str,
    local_file: Option<&Path>,
    auto_file: Option<&Path>,
) -> Result<WorkCalendarDefinition, ResolveError> {
    resolve_detailed(calendar_id, local_file, auto_file).map(|r| r.definition)
}

/// A valid definition from the auto-updated file; `None` if missing, unreadable or invalid.
pub fn load_valid_managed_calendar(calendar_id: &str, auto_file: Option<&Path>) -> Option<WorkCalendarDefinition> {
    let map = load_local_calendars_map(auto_file).ok()?;
    map.get(calendar_id)?.validated().ok()
}

/// Every calendar: the built-in ones (as they resolve now), then the custom file's (invalid ones
/// with `error: calendar_invalid`), then those only the auto-updated file has.
pub fn list_calendars(local_file: Option<&Path>, auto_file: Option<&Path>) -> Vec<WorkCalendarSummary> {
    let mut result = Vec::new();
    let mut listed = HashSet::new();
    let mut builtin_ids = builtin_calendar_ids();
    builtin_ids.sort();
    for id in builtin_ids {
        let resolved = resolve_detailed(id, local_file, auto_file).unwrap_or_else(|_| WorkCalendarResolution {
            definition: builtin_calendar(id).expect("builtin"),
            source: CalendarSourceKind::Builtin,
        });
        result.push(summary_of(id, &resolved));
        listed.insert(id.to_string());
    }

    if let Some(raw) = load_raw_local_calendar_objects(local_file) {
        let mut ids: Vec<&String> = raw.keys().collect();
        ids.sort();
        for id in ids {
            if listed.contains(id) {
                continue;
            }
            listed.insert(id.clone());
            let invalid = || WorkCalendarSummary {
                id: id.clone(),
                kind: CalendarSourceKind::Local,
                display_names: None,
                time_zone: None,
                coverage: None,
                error: Some(CalendarReason::CalendarInvalid.raw().into()),
            };
            if !is_valid_calendar_name(id) {
                result.push(invalid());
                continue;
            }
            match resolve_detailed(id, local_file, auto_file) {
                Ok(resolved) => result.push(summary_of(id, &resolved)),
                Err(_) => result.push(invalid()),
            }
        }
    }

    if let Ok(auto) = load_local_calendars_map(auto_file) {
        let mut ids: Vec<&String> = auto.keys().collect();
        ids.sort();
        for id in ids {
            if listed.contains(id) || !is_valid_calendar_name(id) {
                continue;
            }
            let Ok(valid) = auto[id].validated() else { continue };
            listed.insert(id.clone());
            result.push(WorkCalendarSummary {
                id: id.clone(),
                kind: CalendarSourceKind::AutoUpdated,
                display_names: valid.display_names.clone(),
                time_zone: Some(valid.time_zone.clone()),
                coverage: Some(valid.coverage.clone()),
                error: None,
            });
        }
    }
    result
}

fn summary_of(id: &str, resolved: &WorkCalendarResolution) -> WorkCalendarSummary {
    WorkCalendarSummary {
        id: id.to_string(),
        kind: resolved.source,
        display_names: resolved.definition.display_names.clone(),
        time_zone: Some(resolved.definition.time_zone.clone()),
        coverage: Some(resolved.definition.coverage.clone()),
        error: None,
    }
}

/// Whether `instant` is a workday or a rest day in `calendar` (an error outside its coverage).
pub fn check(calendar: &WorkCalendarDefinition, calendar_id: &str, instant: DateTime<Utc>) -> CalendarCheck {
    let tz = calendar.resolved_time_zone();
    let date = local_date_string(instant, tz);
    let make = |status, reason| CalendarCheck {
        calendar: calendar_id.to_string(),
        status,
        reason,
        date: Some(date.clone()),
        time_zone: Some(calendar.time_zone.clone()),
        display_names: calendar.display_names.clone(),
        day_type: None,
        matches: None,
    };
    if date < calendar.coverage.start || date > calendar.coverage.end {
        return make(CalendarStatus::Error, CalendarReason::CalendarOutOfCoverage);
    }
    if calendar.work_dates.contains(&date) {
        return make(CalendarStatus::Working, CalendarReason::WorkDate);
    }
    if calendar.rest_dates.contains(&date) {
        return make(CalendarStatus::Rest, CalendarReason::RestDate);
    }
    let weekday = local_weekday_zero_based_sunday(instant, tz) as i64;
    if calendar.work_week.contains(&weekday) {
        make(CalendarStatus::Working, CalendarReason::WorkWeek)
    } else {
        make(CalendarStatus::Rest, CalendarReason::RestWeek)
    }
}

/// The check a task bound to `calendar_id` gets at `instant`, with `matches` saying whether the
/// day is of `day_type`. `None` when the task has no calendar. A one-shot task cannot have one.
pub fn check_for_task(
    calendar_id: Option<&str>,
    day_type: CalendarDayType,
    is_once_trigger: bool,
    instant: DateTime<Utc>,
    local_file: Option<&Path>,
    auto_file: Option<&Path>,
) -> Option<CalendarCheck> {
    let raw_id = calendar_id?.trim();
    if raw_id.is_empty() {
        return None;
    }
    let error = |calendar: String, reason, names: Option<CalendarDisplayNames>| CalendarCheck {
        calendar,
        status: CalendarStatus::Error,
        reason,
        date: None,
        time_zone: None,
        display_names: names,
        day_type: Some(day_type),
        matches: Some(false),
    };
    if is_once_trigger {
        return Some(error(
            raw_id.to_string(),
            CalendarReason::CalendarOnceUnsupported,
            builtin_calendar(raw_id).and_then(|b| b.display_names),
        ));
    }
    match resolve(raw_id, local_file, auto_file) {
        Ok(def) => {
            let mut result = check(&def, raw_id, instant);
            result.day_type = Some(day_type);
            result.matches = Some(if result.status == CalendarStatus::Error {
                false
            } else {
                result.status == desired_status(day_type)
            });
            Some(result)
        }
        Err(ResolveError::Missing) => Some(error(raw_id.to_string(), CalendarReason::CalendarMissing, None)),
        Err(ResolveError::Invalid) => Some(error(
            if is_valid_calendar_name(raw_id) { raw_id.to_string() } else { "(invalid)".to_string() },
            CalendarReason::CalendarInvalid,
            builtin_calendar(raw_id).and_then(|b| b.display_names),
        )),
    }
}

/// A manual run ignores the calendar: the check says so (`bypassed`, `manual_bypass`).
pub fn manual_bypass_check(
    calendar_id: Option<&str>,
    day_type: CalendarDayType,
    local_file: Option<&Path>,
    auto_file: Option<&Path>,
) -> Option<CalendarCheck> {
    let raw_id = calendar_id?.trim();
    if raw_id.is_empty() {
        return None;
    }
    let names = resolve(raw_id, local_file, auto_file)
        .ok()
        .and_then(|d| d.display_names)
        .or_else(|| builtin_calendar(raw_id).and_then(|b| b.display_names));
    Some(CalendarCheck {
        calendar: raw_id.to_string(),
        status: CalendarStatus::Bypassed,
        reason: CalendarReason::ManualBypass,
        date: None,
        time_zone: None,
        display_names: names,
        day_type: Some(day_type),
        matches: Some(true),
    })
}

/// The status a task of `day_type` runs on.
pub fn desired_status(day_type: CalendarDayType) -> CalendarStatus {
    match day_type {
        CalendarDayType::Restday => CalendarStatus::Rest,
        CalendarDayType::Workday => CalendarStatus::Working,
    }
}

// MARK: - Date helpers

/// `yyyy-MM-dd` of `date` in `tz`.
pub fn local_date_string(date: DateTime<Utc>, tz: Tz) -> String {
    let local = date.with_timezone(&tz);
    format!("{:04}-{:02}-{:02}", local.year(), local.month(), local.day())
}

pub fn local_year(date: DateTime<Utc>, tz: Tz) -> i32 {
    date.with_timezone(&tz).year()
}

/// The year of a `yyyy-MM-dd` date.
pub fn iso_year(iso_date: &str) -> Option<i32> {
    parse_iso_date(iso_date).map(|d| d.year())
}

/// Days from `instant`'s local date in the calendar's zone to its coverage end.
pub fn days_until_coverage_end(calendar: &WorkCalendarDefinition, instant: DateTime<Utc>) -> Option<i64> {
    let today = local_date_string(instant, calendar.resolved_time_zone());
    days_between_iso_dates(&today, &calendar.coverage.end)
}

pub fn days_between_iso_dates(start: &str, end: &str) -> Option<i64> {
    let start = parse_iso_date(start)?;
    let end = parse_iso_date(end)?;
    Some((end - start).num_days())
}

/// 0 = Sunday ... 6 = Saturday.
pub fn local_weekday_zero_based_sunday(date: DateTime<Utc>, tz: Tz) -> u32 {
    date.with_timezone(&tz).weekday().num_days_from_sunday()
}

/// The instant a local wall time in `tz` names: the earlier one when the clock repeats it, the
/// first instant after the gap when it skips it (as Foundation's `Calendar.date(from:)`).
pub fn resolve_local(tz: Tz, local: NaiveDateTime) -> Option<DateTime<Utc>> {
    match tz.from_local_datetime(&local) {
        LocalResult::Single(d) => Some(d.with_timezone(&Utc)),
        LocalResult::Ambiguous(a, b) => Some(a.min(b).with_timezone(&Utc)),
        LocalResult::None => {
            // In a gap: move forward minute by minute (gaps are at most a few hours).
            let mut probe = local;
            for _ in 0..(24 * 60) {
                probe += Duration::minutes(1);
                if let Some(d) = tz.from_local_datetime(&probe).earliest() {
                    return Some(d.with_timezone(&Utc));
                }
            }
            None
        }
    }
}

/// The start of `date`'s local day in `tz`.
pub fn start_of_day(date: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
    let local_date = date.with_timezone(&tz).date_naive();
    resolve_local(tz, local_date.and_hms_opt(0, 0, 0)?)
}

/// The next local midnight after `date` in `tz` (start of day + one day).
pub fn next_local_midnight(date: DateTime<Utc>, tz: Tz) -> Option<DateTime<Utc>> {
    let local_date = date.with_timezone(&tz).date_naive().succ_opt()?;
    resolve_local(tz, local_date.and_hms_opt(0, 0, 0)?)
}

// MARK: - Calendar files

fn read_small_file(path: &Path) -> Result<Vec<u8>, ResolveError> {
    let meta = std::fs::metadata(path).map_err(|_| ResolveError::Missing)?;
    if !meta.is_file() || meta.len() > MAX_LOCAL_FILE_BYTES {
        return Err(ResolveError::Invalid);
    }
    std::fs::read(path).map_err(|_| ResolveError::Invalid)
}

/// The `calendars` object of a version-1 calendars file.
fn calendars_object(data: &[u8]) -> Option<serde_json::Map<String, Value>> {
    let root: Value = serde_json::from_slice(data).ok()?;
    let root = root.as_object()?;
    if root.get("version").and_then(Value::as_i64) != Some(1) {
        return None;
    }
    root.get("calendars")?.as_object().cloned()
}

fn load_raw_local_calendar_objects(path: Option<&Path>) -> Option<serde_json::Map<String, Value>> {
    let path = path?;
    if !path.exists() {
        return None;
    }
    let data = read_small_file(path).ok()?;
    calendars_object(&data)
}

/// The definitions a calendars file holds (entries that do not decode are left out).
fn load_local_calendars_map(path: Option<&Path>) -> Result<HashMap<String, WorkCalendarDefinition>, ResolveError> {
    let path = path.ok_or(ResolveError::Missing)?;
    if !path.exists() {
        return Err(ResolveError::Missing);
    }
    let data = read_small_file(path)?;
    let calendars = calendars_object(&data).ok_or(ResolveError::Invalid)?;
    Ok(calendars
        .into_iter()
        .filter_map(|(k, v)| serde_json::from_value::<WorkCalendarDefinition>(v).ok().map(|d| (k, d)))
        .collect())
}

/// Sorted map helper for writing calendar files deterministically.
pub fn sorted_calendars(map: &HashMap<String, WorkCalendarDefinition>) -> BTreeMap<String, WorkCalendarDefinition> {
    map.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub fn shanghai_date(y: i32, m: u32, d: u32, h: u32, min: u32) -> DateTime<Utc> {
        let tz: Tz = "Asia/Shanghai".parse().unwrap();
        tz.with_ymd_and_hms(y, m, d, h, min, 0).single().unwrap().with_timezone(&Utc)
    }

    fn sh(y: i32, m: u32, d: u32) -> DateTime<Utc> {
        shanghai_date(y, m, d, 9, 0)
    }

    pub struct TempDir(pub PathBuf);
    impl TempDir {
        pub fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("fugue-calendar-{tag}-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
        pub fn path(&self, name: &str) -> PathBuf {
            self.0.join(name)
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn china_2026_statutory_holidays_and_makeup_workdays() {
        let cal = resolve("cn", None, None).unwrap();
        let cases = [
            ((2026, 1, 1), CalendarStatus::Rest, CalendarReason::RestDate),
            ((2026, 1, 4), CalendarStatus::Working, CalendarReason::WorkDate),
            ((2026, 2, 14), CalendarStatus::Working, CalendarReason::WorkDate),
            ((2026, 2, 17), CalendarStatus::Rest, CalendarReason::RestDate),
            ((2026, 10, 1), CalendarStatus::Rest, CalendarReason::RestDate),
            ((2026, 10, 10), CalendarStatus::Working, CalendarReason::WorkDate),
            ((2026, 11, 25), CalendarStatus::Working, CalendarReason::WorkWeek),
            ((2026, 11, 28), CalendarStatus::Rest, CalendarReason::RestWeek),
            ((2028, 1, 5), CalendarStatus::Error, CalendarReason::CalendarOutOfCoverage),
        ];
        for ((y, m, d), status, reason) in cases {
            let c = check(&cal, "cn", sh(y, m, d));
            assert_eq!((c.status, c.reason), (status, reason), "{y}-{m}-{d}");
        }
    }

    #[test]
    fn builtin_china_2027_statutory_holidays_and_makeup_workdays() {
        let cal = resolve("cn", None, None).unwrap();
        assert_eq!(cal.coverage.start, "2026-01-01");
        assert_eq!(cal.coverage.end, "2027-12-31");
        let count = |v: &Vec<String>, p: &str| v.iter().filter(|d| d.starts_with(p)).count();
        assert_eq!(count(&cal.rest_dates, "2026-"), 33);
        assert_eq!(count(&cal.work_dates, "2026-"), 6);
        assert_eq!(count(&cal.rest_dates, "2027-"), 29);
        assert_eq!(count(&cal.work_dates, "2027-"), 5);
        for (m, d) in [(1, 1), (2, 5), (2, 8), (2, 13), (5, 1), (6, 9), (9, 15), (10, 1)] {
            let c = check(&cal, "cn", sh(2027, m, d));
            assert_eq!(c.status, CalendarStatus::Rest, "2027-{m}-{d}");
            assert_eq!(c.reason, CalendarReason::RestDate);
        }
        for (m, d) in [(1, 31), (2, 14), (5, 8), (9, 26), (10, 9)] {
            let c = check(&cal, "cn", sh(2027, m, d));
            assert_eq!(c.status, CalendarStatus::Working, "2027-{m}-{d}");
            assert_eq!(c.reason, CalendarReason::WorkDate);
        }
        let out = check(&cal, "cn", sh(2028, 1, 5));
        assert_eq!(out.status, CalendarStatus::Error);
        assert_eq!(out.reason, CalendarReason::CalendarOutOfCoverage);

        let trigger = crate::schedule::types::ScheduleTrigger::Cron {
            expression: "0 9 * * *".into(),
            time_zone_id: Some("Asia/Shanghai".into()),
        };
        let system = crate::schedule::timezone::NamedTimeZone::utc();
        let (next, _) = trigger.next_eligible_run(
            shanghai_date(2027, 2, 4, 10, 0),
            Some("cn"),
            CalendarDayType::Workday,
            None,
            None,
            10_000,
            None,
            &system,
        );
        assert_eq!(next, Some(shanghai_date(2027, 2, 14, 9, 0)));
    }

    #[test]
    fn local_custom_calendar_loading_and_fault_isolation() {
        let dir = TempDir::new("custom");
        let cal_path = dir.path("feishu-work-calendars.json");
        std::fs::write(
            &cal_path,
            r#"{
              "version": 1,
              "calendars": {
                "custom-team": {
                  "displayNames": { "zh": "团队日历", "en": "Team Calendar" },
                  "timeZone": "Asia/Shanghai",
                  "coverage": { "start": "2026-01-01", "end": "2026-12-31" },
                  "workWeek": [1, 2, 3, 4, 5],
                  "restDates": ["2026-11-27"],
                  "workDates": ["2026-11-28"]
                },
                "broken-cal": {
                  "timeZone": "Not/AZone",
                  "coverage": { "start": "2026-12-31", "end": "2026-01-01" },
                  "workWeek": [9],
                  "restDates": [],
                  "workDates": []
                }
              }
            }"#,
        )
        .unwrap();
        let list = list_calendars(Some(&cal_path), None);
        assert!(list.iter().any(|s| s.id == "cn" && s.kind == CalendarSourceKind::Builtin && s.error.is_none()));
        assert!(list.iter().any(|s| s.id == "custom-team" && s.kind == CalendarSourceKind::Local && s.error.is_none()));
        assert!(list.iter().any(|s| s.id == "broken-cal" && s.error.as_deref() == Some("calendar_invalid")));

        let rest = check_for_task(Some("custom-team"), CalendarDayType::Workday, false, sh(2026, 11, 27), Some(&cal_path), None)
            .unwrap();
        assert_eq!(rest.status, CalendarStatus::Rest);
        assert_eq!(rest.matches, Some(false));
        let work = check_for_task(Some("custom-team"), CalendarDayType::Workday, false, sh(2026, 11, 28), Some(&cal_path), None)
            .unwrap();
        assert_eq!(work.status, CalendarStatus::Working);
        assert_eq!(work.matches, Some(true));
    }

    #[test]
    fn corrupt_managed_auto_file_falls_back_to_builtin() {
        let dir = TempDir::new("corrupt");
        let auto = dir.path("feishu-work-calendars.auto.json");
        std::fs::write(&auto, "{not valid json").unwrap();
        let r1 = resolve_detailed("cn", None, Some(&auto)).unwrap();
        assert_eq!(r1.source, CalendarSourceKind::Builtin);
        assert_eq!(r1.definition.coverage.end, "2027-12-31");
        let list = list_calendars(None, Some(&auto));
        assert_eq!(list.iter().find(|s| s.id == "cn").map(|s| s.kind), Some(CalendarSourceKind::Builtin));

        std::fs::write(
            &auto,
            r#"{"version": 1, "calendars": {"cn": {
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01"],
              "workDates": ["2028-01-01"]}}}"#,
        )
        .unwrap();
        let r2 = resolve_detailed("cn", None, Some(&auto)).unwrap();
        assert_eq!(r2.source, CalendarSourceKind::Builtin);
        assert_eq!(r2.definition.coverage.end, "2027-12-31");
    }

    #[test]
    fn calendar_resolution_priority_custom_over_auto_over_builtin() {
        let dir = TempDir::new("priority");
        let local = dir.path("feishu-work-calendars.json");
        let auto = dir.path("feishu-work-calendars.auto.json");

        let r = resolve_detailed("cn", Some(&local), Some(&auto)).unwrap();
        assert_eq!(r.source, CalendarSourceKind::Builtin);
        assert_eq!(r.definition.coverage.end, "2027-12-31");

        std::fs::write(
            &auto,
            r#"{"version": 1, "calendars": {"cn": {
              "displayNames": { "zh": "中国法定工作日历", "en": "China Statutory Work Calendar" },
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01"],
              "workDates": ["2028-01-02"]}}}"#,
        )
        .unwrap();
        let r = resolve_detailed("cn", Some(&local), Some(&auto)).unwrap();
        assert_eq!(r.source, CalendarSourceKind::AutoUpdated);
        assert_eq!(r.definition.coverage.end, "2028-12-31");
        assert_eq!(check(&r.definition, "cn", sh(2028, 1, 2)).status, CalendarStatus::Working);

        std::fs::write(
            &local,
            r#"{"version": 1, "calendars": {"cn": {
              "displayNames": { "zh": "自定义中国日历", "en": "Custom CN Calendar" },
              "timeZone": "Asia/Shanghai",
              "coverage": { "start": "2026-01-01", "end": "2028-12-31" },
              "workWeek": [1, 2, 3, 4, 5],
              "restDates": ["2028-01-01", "2028-01-02"],
              "workDates": []}}}"#,
        )
        .unwrap();
        let r = resolve_detailed("cn", Some(&local), Some(&auto)).unwrap();
        assert_eq!(r.source, CalendarSourceKind::Local);
        assert_eq!(r.definition.display_names.as_ref().and_then(|n| n.en.as_deref()), Some("Custom CN Calendar"));
        assert_eq!(check(&r.definition, "cn", sh(2028, 1, 2)).status, CalendarStatus::Rest);
        let listed = list_calendars(Some(&local), Some(&auto));
        assert_eq!(listed.iter().filter(|s| s.id == "cn").count(), 1);
        assert_eq!(listed.iter().find(|s| s.id == "cn").map(|s| s.kind), Some(CalendarSourceKind::Local));
    }

    #[test]
    fn check_for_task_errors_and_manual_bypass() {
        assert_eq!(check_for_task(None, CalendarDayType::Workday, false, sh(2026, 5, 6), None, None), None);
        assert_eq!(check_for_task(Some("  "), CalendarDayType::Workday, false, sh(2026, 5, 6), None, None), None);
        let once = check_for_task(Some("cn"), CalendarDayType::Workday, true, sh(2026, 5, 6), None, None).unwrap();
        assert_eq!(once.reason, CalendarReason::CalendarOnceUnsupported);
        assert_eq!(once.matches, Some(false));
        let missing = check_for_task(Some("nope"), CalendarDayType::Workday, false, sh(2026, 5, 6), None, None).unwrap();
        assert_eq!(missing.reason, CalendarReason::CalendarMissing);
        let invalid = check_for_task(Some("-bad"), CalendarDayType::Workday, false, sh(2026, 5, 6), None, None).unwrap();
        assert_eq!(invalid.reason, CalendarReason::CalendarInvalid);
        assert_eq!(invalid.calendar, "(invalid)");
        let bypass = manual_bypass_check(Some("cn"), CalendarDayType::Restday, None, None).unwrap();
        assert_eq!(bypass.status, CalendarStatus::Bypassed);
        assert_eq!(bypass.reason, CalendarReason::ManualBypass);
        assert_eq!(bypass.matches, Some(true));
        assert!(bypass.display_names.is_some());
    }

    #[test]
    fn iso_dates_names_and_day_math() {
        assert!(is_valid_iso_date("2028-02-29"));
        assert!(!is_valid_iso_date("2027-02-29"));
        assert!(!is_valid_iso_date("2028-02-30"));
        assert!(!is_valid_iso_date("2028-2-01"));
        assert!(!is_valid_iso_date("20280201xx"));
        assert_eq!(normalize_calendar_id(Some(" cn ")).as_deref(), Some("cn"));
        assert_eq!(normalize_calendar_id(Some("None")), None);
        assert_eq!(normalize_calendar_id(Some("a b")), None);
        assert_eq!(days_between_iso_dates("2027-11-30", "2027-12-31"), Some(31));
        assert_eq!(iso_year("2027-12-31"), Some(2027));
        let def = builtin_china();
        assert_eq!(days_until_coverage_end(&def, sh(2027, 11, 30)), Some(31));
        // Definitions round-trip with the app's keys.
        let json = serde_json::to_value(&def).unwrap();
        assert!(json.get("workWeek").is_some() && json.get("restDates").is_some() && json.get("timeZone").is_some());
        assert_eq!(serde_json::from_value::<WorkCalendarDefinition>(json).unwrap(), def);
    }
}
