//! Keeps the China work calendar current from the `holiday-cn` project: a port of
//! `Sources/Fugue/FeishuWorkCalendarUpdater.swift`. New years are merged into
//! `feishu-work-calendars.auto.json`; the user's own calendars file is never touched. The state
//! file (`feishu-work-calendar-state.json`) keeps the last status and the expiry reminders.

use super::calendar::{
    self, builtin_china, is_valid_iso_date, WorkCalendarDefinition, CHINA_CALENDAR_ID, MAX_LOCAL_FILE_BYTES,
};
use super::types::iso8601;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

pub const DEFAULT_PRIMARY_URL_TEMPLATE: &str = "https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/{year}.json";
pub const DEFAULT_FALLBACK_URL_TEMPLATE: &str =
    "https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/{year}.json";
/// How often the engine asks for an update.
pub const CHECK_INTERVAL: Duration = Duration::from_secs(24 * 60 * 60);
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

/// One answer of the holiday data host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FetchResponse {
    pub status_code: u16,
    pub data: Vec<u8>,
}

/// Fetches a URL (`FeishuWorkCalendarFetcher`); an `Err` is a network failure's description.
pub type CalendarFetcher =
    Arc<dyn Fn(String) -> Pin<Box<dyn Future<Output = Result<FetchResponse, String>> + Send>> + Send + Sync>;

/// The fetcher the server uses: a plain GET with a 15 s timeout.
pub fn default_fetcher() -> CalendarFetcher {
    let client = reqwest::Client::builder()
        .timeout(REQUEST_TIMEOUT)
        .build()
        .unwrap_or_else(|_| reqwest::Client::new());
    Arc::new(move |url: String| {
        let client = client.clone();
        Box::pin(async move {
            let response = client
                .get(&url)
                .header("Cache-Control", "no-cache")
                .send()
                .await
                .map_err(|e| e.to_string())?;
            let status_code = response.status().as_u16();
            let data = response.bytes().await.map_err(|e| e.to_string())?.to_vec();
            Ok(FetchResponse { status_code, data })
        })
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HolidayCnDay {
    #[serde(default)]
    pub name: Option<String>,
    pub date: String,
    pub is_off_day: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct HolidayCnPayload {
    pub year: i32,
    #[serde(default)]
    pub papers: Option<Vec<String>>,
    pub days: Vec<HolidayCnDay>,
}

fn epoch() -> DateTime<Utc> {
    DateTime::<Utc>::from_timestamp(0, 0).expect("epoch")
}

fn lenient_date<'de, D: Deserializer<'de>>(d: D) -> Result<DateTime<Utc>, D::Error> {
    Ok(iso8601::option::deserialize(d)?.unwrap_or_else(epoch))
}

fn lenient<'de, D, T>(d: D) -> Result<T, D::Error>
where
    D: Deserializer<'de>,
    T: serde::de::DeserializeOwned + Default,
{
    let v = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(v).unwrap_or_default())
}

/// Where one year of the managed calendar came from.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkCalendarAutoSource {
    pub year: i32,
    pub url: String,
    #[serde(default, deserialize_with = "lenient")]
    pub papers: Vec<String>,
    #[serde(serialize_with = "iso8601::serialize", deserialize_with = "lenient_date", default = "epoch")]
    pub fetched_at: DateTime<Utc>,
}

/// `feishu-work-calendars.auto.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WorkCalendarAutoFile {
    pub version: i64,
    #[serde(serialize_with = "iso8601::serialize", deserialize_with = "lenient_date", default = "epoch")]
    pub updated_at: DateTime<Utc>,
    pub calendars: BTreeMap<String, WorkCalendarDefinition>,
    #[serde(default, deserialize_with = "lenient")]
    pub sources: BTreeMap<String, Vec<WorkCalendarAutoSource>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum AutoUpdateOutcome {
    #[default]
    NeverChecked,
    Updated,
    UpToDate,
    NotPublished,
    Disabled,
    ValidationFailed,
    Failed,
}

impl AutoUpdateOutcome {
    pub fn raw(self) -> &'static str {
        match self {
            Self::NeverChecked => "never_checked",
            Self::Updated => "updated",
            Self::UpToDate => "up_to_date",
            Self::NotPublished => "not_published",
            Self::Disabled => "disabled",
            Self::ValidationFailed => "validation_failed",
            Self::Failed => "failed",
        }
    }

    pub fn is_error(self) -> bool {
        matches!(self, Self::Failed | Self::ValidationFailed)
    }
}

/// Unknown values read as `never_checked`, as the app reads them.
impl<'de> Deserialize<'de> for AutoUpdateOutcome {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = serde_json::Value::deserialize(d)?;
        Ok(match raw.as_str().unwrap_or("") {
            "updated" => Self::Updated,
            "up_to_date" => Self::UpToDate,
            "not_published" => Self::NotPublished,
            "disabled" => Self::Disabled,
            "validation_failed" => Self::ValidationFailed,
            "failed" => Self::Failed,
            _ => Self::NeverChecked,
        })
    }
}

fn default_true() -> bool {
    true
}

/// The last automatic update (`FeishuWorkCalendarAutoUpdateStatus`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AutoUpdateStatus {
    #[serde(default = "default_true", deserialize_with = "lenient_bool_true")]
    pub enabled: bool,
    #[serde(default, with = "iso8601::option", skip_serializing_if = "Option::is_none")]
    pub last_checked_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub outcome: AutoUpdateOutcome,
    #[serde(default, deserialize_with = "lenient")]
    pub detail: String,
    #[serde(default, deserialize_with = "lenient", skip_serializing_if = "Option::is_none")]
    pub current_coverage_end: Option<String>,
    #[serde(default, deserialize_with = "lenient")]
    pub updated_years: Vec<i32>,
    #[serde(default, deserialize_with = "lenient")]
    pub pending_years: Vec<i32>,
}

fn lenient_bool_true<'de, D: Deserializer<'de>>(d: D) -> Result<bool, D::Error> {
    let v = serde_json::Value::deserialize(d)?;
    Ok(v.as_bool().unwrap_or(true))
}

impl Default for AutoUpdateStatus {
    fn default() -> Self {
        Self {
            enabled: true,
            last_checked_at: None,
            outcome: AutoUpdateOutcome::NeverChecked,
            detail: String::new(),
            current_coverage_end: None,
            updated_years: Vec::new(),
            pending_years: Vec::new(),
        }
    }
}

impl AutoUpdateStatus {
    /// `jsonObject()`: the status as the CLI and RPCs report it (snake_case keys).
    pub fn json_object(&self) -> serde_json::Value {
        let mut dict = serde_json::json!({
            "enabled": self.enabled,
            "outcome": self.outcome.raw(),
            "detail": self.detail,
        });
        if let Some(at) = &self.last_checked_at {
            dict["last_checked_at"] = iso8601::format(at).into();
        }
        if let Some(end) = self.current_coverage_end.as_ref().filter(|e| !e.is_empty()) {
            dict["coverage_end"] = end.clone().into();
        }
        if !self.updated_years.is_empty() {
            dict["updated_years"] = serde_json::json!(self.updated_years);
        }
        if !self.pending_years.is_empty() {
            dict["pending_years"] = serde_json::json!(self.pending_years);
        }
        dict
    }
}

fn lenient_date_map<'de, D: Deserializer<'de>>(d: D) -> Result<HashMap<String, DateTime<Utc>>, D::Error> {
    let v = serde_json::Value::deserialize(d)?;
    let Some(obj) = v.as_object() else { return Ok(HashMap::new()) };
    let mut out = HashMap::new();
    for (k, v) in obj {
        match v.as_str().and_then(iso8601::parse) {
            Some(date) => {
                out.insert(k.clone(), date);
            }
            // One bad value fails the whole map in Swift (`try?` on the dictionary).
            None => return Ok(HashMap::new()),
        }
    }
    Ok(out)
}

fn serialize_date_map<S: serde::Serializer>(map: &HashMap<String, DateTime<Utc>>, s: S) -> Result<S::Ok, S::Error> {
    let sorted: BTreeMap<&String, String> = map.iter().map(|(k, v)| (k, iso8601::format(v))).collect();
    sorted.serialize(s)
}

fn lenient_status<'de, D: Deserializer<'de>>(d: D) -> Result<Option<AutoUpdateStatus>, D::Error> {
    let v = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(v).ok())
}

/// `feishu-work-calendar-state.json` (`FeishuWorkCalendarState`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct WorkCalendarState {
    #[serde(default, deserialize_with = "lenient_status", skip_serializing_if = "Option::is_none")]
    pub last_auto_update_status: Option<AutoUpdateStatus>,
    #[serde(default, deserialize_with = "lenient_date_map", serialize_with = "serialize_date_map")]
    pub last_expiry_reminder_at_by_calendar: HashMap<String, DateTime<Utc>>,
    #[serde(default, deserialize_with = "lenient")]
    pub last_expiry_reminder_coverage_end_by_calendar: HashMap<String, String>,
}

impl WorkCalendarState {
    pub fn empty() -> Self {
        Self::default()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum UpdateValidationError {
    InvalidJson(String),
    YearMismatch { expected: i32, actual: i32 },
    InvalidDate(String),
    DateOutsideYear { date: String, expected_year: i32 },
    DuplicateDate(String),
    ConflictingDate(String),
    MergedValidationFailed(String),
}

impl fmt::Display for UpdateValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidJson(reason) => write!(f, "Invalid holiday-cn JSON: {reason}"),
            Self::YearMismatch { expected, actual } => {
                write!(f, "Holiday data year mismatch: expected {expected}, got {actual}")
            }
            Self::InvalidDate(date) => write!(f, "Invalid date in holiday data: {date}"),
            Self::DateOutsideYear { date, expected_year } => {
                write!(f, "Holiday date {date} is outside expected year {expected_year}")
            }
            Self::DuplicateDate(date) => write!(f, "Duplicate date in holiday data: {date}"),
            Self::ConflictingDate(date) => write!(f, "Date appears as both rest day and workday: {date}"),
            Self::MergedValidationFailed(reason) => write!(f, "Merged calendar failed validation: {reason}"),
        }
    }
}

impl std::error::Error for UpdateValidationError {}

/// `{year}` in a URL template.
pub fn url_from_template(template: &str, year: i32) -> Option<String> {
    let rendered = template.replace("{year}", &year.to_string());
    reqwest::Url::parse(&rendered).ok().map(|u| u.to_string())
}

/// Dates of `expected_year`, plus the New Year spillover (`<year-1>-12-25` … `<year-1>-12-31`).
pub fn is_allowed_holiday_cn_date(date: &str, expected_year: i32) -> bool {
    if !is_valid_iso_date(date) {
        return false;
    }
    if date.starts_with(&format!("{expected_year:04}-")) {
        return true;
    }
    let start = format!("{:04}-12-25", expected_year - 1);
    let end = format!("{:04}-12-31", expected_year - 1);
    date >= start.as_str() && date <= end.as_str()
}

/// The rest and work dates of a `holiday-cn` year (sorted). Empty `days` means not published.
pub fn validate_holiday_cn_payload(
    payload: &HolidayCnPayload,
    expected_year: i32,
) -> Result<(Vec<String>, Vec<String>), UpdateValidationError> {
    if payload.year != expected_year {
        return Err(UpdateValidationError::YearMismatch { expected: expected_year, actual: payload.year });
    }
    let mut rest = HashSet::new();
    let mut work = HashSet::new();
    for day in &payload.days {
        if !is_valid_iso_date(&day.date) {
            return Err(UpdateValidationError::InvalidDate(day.date.clone()));
        }
        if !is_allowed_holiday_cn_date(&day.date, expected_year) {
            return Err(UpdateValidationError::DateOutsideYear { date: day.date.clone(), expected_year });
        }
        let (mine, other) = if day.is_off_day { (&mut rest, &work) } else { (&mut work, &rest) };
        if other.contains(&day.date) {
            return Err(UpdateValidationError::ConflictingDate(day.date.clone()));
        }
        if !mine.insert(day.date.clone()) {
            return Err(UpdateValidationError::DuplicateDate(day.date.clone()));
        }
    }
    let mut rest: Vec<String> = rest.into_iter().collect();
    let mut work: Vec<String> = work.into_iter().collect();
    rest.sort();
    work.sort();
    Ok((rest, work))
}

/// `year`'s dates merged into `base`: coverage extended to `<year>-12-31` (the start unchanged),
/// the year's old entries replaced.
pub fn merge(
    year: i32,
    rest_dates: &[String],
    work_dates: &[String],
    base: &WorkCalendarDefinition,
) -> Result<WorkCalendarDefinition, UpdateValidationError> {
    let mut merged = base.clone();
    let new_end = format!("{year:04}-12-31");
    if new_end > merged.coverage.end {
        merged.coverage.end = new_end;
    }
    let prefix = format!("{year:04}-");
    let incoming: HashSet<&String> = rest_dates.iter().chain(work_dates).collect();
    let keep = |dates: &[String]| -> HashSet<String> {
        dates.iter().filter(|d| !d.starts_with(&prefix) && !incoming.contains(d)).cloned().collect()
    };
    let mut rest = keep(&merged.rest_dates);
    let mut work = keep(&merged.work_dates);
    rest.extend(rest_dates.iter().filter(|d| **d >= merged.coverage.start).cloned());
    work.extend(work_dates.iter().filter(|d| **d >= merged.coverage.start).cloned());
    let mut rest: Vec<String> = rest.into_iter().collect();
    let mut work: Vec<String> = work.into_iter().collect();
    rest.sort();
    work.sort();
    merged.rest_dates = rest;
    merged.work_dates = work;
    merged.validated().map_err(|e| UpdateValidationError::MergedValidationFailed(e.to_string()))
}

enum YearFetch {
    Fetched { rest: Vec<String>, work: Vec<String>, url: String, papers: Vec<String> },
    NotPublished,
    ValidationFailed(String),
    NetworkFailed(String),
}

/// `FeishuWorkCalendarUpdater`: extends the managed China calendar up to next year.
pub struct WorkCalendarUpdater {
    pub primary_url_template: String,
    pub fallback_url_template: String,
    /// The user's calendars file (read only, for the coverage the registry resolves).
    pub local_file: Option<PathBuf>,
    /// The managed file the updater writes.
    pub auto_file: Option<PathBuf>,
    pub fetcher: CalendarFetcher,
    stored_status: AutoUpdateStatus,
}

impl WorkCalendarUpdater {
    pub fn new(
        local_file: Option<PathBuf>,
        auto_file: Option<PathBuf>,
        fetcher: CalendarFetcher,
        initial_status: Option<AutoUpdateStatus>,
    ) -> Self {
        Self {
            primary_url_template: DEFAULT_PRIMARY_URL_TEMPLATE.into(),
            fallback_url_template: DEFAULT_FALLBACK_URL_TEMPLATE.into(),
            local_file,
            auto_file,
            fetcher,
            stored_status: initial_status.unwrap_or_default(),
        }
    }

    /// The last status with today's switch and coverage.
    pub fn current_status(&self, enabled: bool) -> AutoUpdateStatus {
        let mut snapshot = self.stored_status.clone();
        snapshot.enabled = enabled;
        snapshot.current_coverage_end = Some(self.resolved_china_coverage_end());
        snapshot
    }

    pub fn load_persisted_status(&mut self, status: Option<AutoUpdateStatus>) {
        if let Some(status) = status {
            self.stored_status = status;
        }
    }

    /// Fetches the years missing up to next year (in the calendar's zone) and merges them into
    /// the managed file. Stops at the first year that is not published, invalid or unreachable,
    /// so coverage stays contiguous. `enabled` is the bridge's "update calendars automatically".
    pub async fn check_for_updates(&mut self, now: DateTime<Utc>, enabled: bool) -> AutoUpdateStatus {
        let coverage_end_before = self.resolved_china_coverage_end();
        if !enabled {
            let status = AutoUpdateStatus {
                enabled: false,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::Disabled,
                detail: fugue_conversations::i18n::l("Automatic work calendar updates are disabled."),
                current_coverage_end: Some(coverage_end_before),
                updated_years: Vec::new(),
                pending_years: Vec::new(),
            };
            self.stored_status = status.clone();
            return status;
        }

        let (base, existing_sources) = self.load_managed_base_china_calendar();
        let base_end_year = calendar::iso_year(&base.coverage.end).unwrap_or(2027);
        let current_year = calendar::local_year(now, base.resolved_time_zone());
        let target_end_year = current_year + 1;
        if base_end_year >= target_end_year {
            let status = AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::UpToDate,
                detail: fugue_conversations::lf!("CN work calendar already covers through %@.", base.coverage.end.clone()),
                current_coverage_end: Some(self.resolved_china_coverage_end()),
                updated_years: Vec::new(),
                pending_years: Vec::new(),
            };
            self.stored_status = status.clone();
            return status;
        }

        let mut working = base;
        let mut sources = existing_sources;
        let mut updated_years = Vec::new();
        let mut pending_years = Vec::new();
        let mut validation_error: Option<String> = None;
        let mut network_error: Option<String> = None;

        for year in (base_end_year + 1)..=target_end_year {
            match self.fetch_and_validate_year(year).await {
                YearFetch::Fetched { rest, work, url, papers } => match merge(year, &rest, &work, &working) {
                    Ok(merged) => {
                        working = merged;
                        sources.retain(|s| s.year != year);
                        sources.push(WorkCalendarAutoSource { year, url, papers, fetched_at: now });
                        sources.sort_by_key(|s| s.year);
                        updated_years.push(year);
                    }
                    Err(e) => validation_error = Some(format!("{year}: {e}")),
                },
                YearFetch::NotPublished => pending_years.push(year),
                YearFetch::ValidationFailed(reason) => validation_error = Some(format!("{year}: {reason}")),
                YearFetch::NetworkFailed(reason) => network_error = Some(format!("{year}: {reason}")),
            }
            if validation_error.is_some() || network_error.is_some() || !pending_years.is_empty() {
                break;
            }
        }

        let mut write_error: Option<String> = None;
        if !updated_years.is_empty() {
            match &self.auto_file {
                Some(path) => {
                    let file = WorkCalendarAutoFile {
                        version: 1,
                        updated_at: now,
                        calendars: BTreeMap::from([(CHINA_CALENDAR_ID.to_string(), working.clone())]),
                        sources: BTreeMap::from([(CHINA_CALENDAR_ID.to_string(), sources.clone())]),
                    };
                    if let Err(e) = write_auto_file(&file, path) {
                        write_error = Some(e.to_string());
                        updated_years.clear();
                    }
                }
                None => {
                    write_error = Some(fugue_conversations::i18n::l("Managed auto-update calendar path is not configured."));
                    updated_years.clear();
                }
            }
        }

        let coverage_end_after = Some(self.resolved_china_coverage_end());
        let status = if let Some(detail) = write_error {
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::Failed,
                detail,
                current_coverage_end: coverage_end_after,
                updated_years: Vec::new(),
                pending_years,
            }
        } else if !updated_years.is_empty() {
            let years = join_years(&updated_years);
            let mut detail = fugue_conversations::lf!(
                "Updated CN work calendar for %@ (coverage through %@).",
                years,
                working.coverage.end.clone()
            );
            if let Some(v) = &validation_error {
                detail.push(' ');
                detail.push_str(&fugue_conversations::lf!("Skipped later year: %@", v));
            } else if !pending_years.is_empty() {
                detail.push(' ');
                detail.push_str(&fugue_conversations::lf!("Not published yet: %@.", join_years(&pending_years)));
            }
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::Updated,
                detail,
                current_coverage_end: coverage_end_after,
                updated_years,
                pending_years,
            }
        } else if let Some(v) = validation_error {
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::ValidationFailed,
                detail: fugue_conversations::lf!("Discarded invalid holiday data (%@).", v),
                current_coverage_end: coverage_end_after,
                updated_years: Vec::new(),
                pending_years,
            }
        } else if let Some(n) = network_error {
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::Failed,
                detail: n,
                current_coverage_end: coverage_end_after,
                updated_years: Vec::new(),
                pending_years,
            }
        } else if !pending_years.is_empty() {
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::NotPublished,
                detail: fugue_conversations::lf!("Holiday data for %@ is not published yet.", join_years(&pending_years)),
                current_coverage_end: coverage_end_after,
                updated_years: Vec::new(),
                pending_years,
            }
        } else {
            AutoUpdateStatus {
                enabled: true,
                last_checked_at: Some(now),
                outcome: AutoUpdateOutcome::UpToDate,
                detail: fugue_conversations::lf!("CN work calendar already covers through %@.", working.coverage.end.clone()),
                current_coverage_end: coverage_end_after,
                updated_years: Vec::new(),
                pending_years: Vec::new(),
            }
        };
        self.stored_status = status.clone();
        status
    }

    async fn fetch_and_validate_year(&self, year: i32) -> YearFetch {
        let mut urls: Vec<String> = Vec::new();
        for template in [&self.primary_url_template, &self.fallback_url_template] {
            if let Some(u) = url_from_template(template, year) {
                if !urls.contains(&u) {
                    urls.push(u);
                }
            }
        }
        if urls.is_empty() {
            return YearFetch::NetworkFailed("No valid holiday-cn URL template configured.".into());
        }
        let mut last_validation: Option<String> = None;
        let mut last_network: Option<String> = None;
        let mut last_was_not_found = false;
        let mut saw_not_found = false;
        for url in urls {
            let response = match (self.fetcher)(url.clone()).await {
                Ok(r) => r,
                Err(e) => {
                    last_network = Some(e);
                    last_was_not_found = false;
                    continue;
                }
            };
            if response.status_code == 404 {
                saw_not_found = true;
                last_was_not_found = true;
                continue;
            }
            if !(200..=299).contains(&response.status_code) {
                let host = reqwest::Url::parse(&url).ok().and_then(|u| u.host_str().map(String::from)).unwrap_or(url.clone());
                last_network = Some(format!("HTTP {} ({host})", response.status_code));
                last_was_not_found = false;
                continue;
            }
            let payload: HolidayCnPayload = match serde_json::from_slice(&response.data) {
                Ok(p) => p,
                Err(e) => {
                    last_validation = Some(UpdateValidationError::InvalidJson(e.to_string()).to_string());
                    last_was_not_found = false;
                    continue;
                }
            };
            match validate_holiday_cn_payload(&payload, year) {
                Ok((rest, work)) if rest.is_empty() && work.is_empty() => return YearFetch::NotPublished,
                Ok((rest, work)) => {
                    return YearFetch::Fetched { rest, work, url, papers: payload.papers.unwrap_or_default() }
                }
                Err(e) => {
                    last_validation = Some(e.to_string());
                    last_was_not_found = false;
                }
            }
        }
        if let Some(v) = last_validation {
            return YearFetch::ValidationFailed(v);
        }
        if last_was_not_found || (saw_not_found && last_network.is_none()) {
            return YearFetch::NotPublished;
        }
        YearFetch::NetworkFailed(last_network.unwrap_or_else(|| "Failed to fetch holiday data.".into()))
    }

    /// The managed China calendar to extend: the auto file's when valid and at least as long as
    /// the built-in one, else the built-in one.
    fn load_managed_base_china_calendar(&self) -> (WorkCalendarDefinition, Vec<WorkCalendarAutoSource>) {
        let builtin = builtin_china();
        let Some(path) = self.auto_file.as_deref() else { return (builtin, Vec::new()) };
        let Ok(meta) = std::fs::metadata(path) else { return (builtin, Vec::new()) };
        if !meta.is_file() || meta.len() > MAX_LOCAL_FILE_BYTES {
            return (builtin, Vec::new());
        }
        let Ok(data) = std::fs::read(path) else { return (builtin, Vec::new()) };
        if let Ok(file) = serde_json::from_slice::<WorkCalendarAutoFile>(&data) {
            if file.version == 1 {
                if let Some(valid) = file.calendars.get(CHINA_CALENDAR_ID).and_then(|c| c.validated().ok()) {
                    if valid.coverage.end >= builtin.coverage.end {
                        let sources = file.sources.get(CHINA_CALENDAR_ID).cloned().unwrap_or_default();
                        return (valid, sources);
                    }
                }
            }
        }
        if let Some(valid) = calendar::load_valid_managed_calendar(CHINA_CALENDAR_ID, Some(path)) {
            if valid.coverage.end >= builtin.coverage.end {
                return (valid, Vec::new());
            }
        }
        (builtin, Vec::new())
    }

    fn resolved_china_coverage_end(&self) -> String {
        calendar::resolve(CHINA_CALENDAR_ID, self.local_file.as_deref(), self.auto_file.as_deref())
            .map(|d| d.coverage.end)
            .unwrap_or_else(|_| builtin_china().coverage.end)
    }
}

fn join_years(years: &[i32]) -> String {
    years.iter().map(i32::to_string).collect::<Vec<_>>().join(", ")
}

/// Writes the managed file (sorted keys, ISO 8601 dates; 0600 on Unix, replaced atomically).
pub fn write_auto_file(file: &WorkCalendarAutoFile, path: &Path) -> std::io::Result<()> {
    let value = serde_json::to_value(file).map_err(std::io::Error::other)?;
    let data = serde_json::to_vec_pretty(&value).map_err(std::io::Error::other)?;
    fugue_conversations::private_file::write_private_file(path, &data)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::schedule::calendar::tests::{shanghai_date, TempDir};
    use crate::schedule::calendar::{check, resolve_detailed};
    use crate::schedule::types::{CalendarReason, CalendarSourceKind, CalendarStatus};
    use parking_lot::Mutex;

    fn fetcher<F>(f: F) -> CalendarFetcher
    where
        F: Fn(&str) -> Result<FetchResponse, String> + Send + Sync + 'static,
    {
        let f = Arc::new(f);
        Arc::new(move |url: String| {
            let f = Arc::clone(&f);
            Box::pin(async move { f(&url) })
        })
    }

    fn ok(status: u16, body: &str) -> Result<FetchResponse, String> {
        Ok(FetchResponse { status_code: status, data: body.as_bytes().to_vec() })
    }

    #[tokio::test]
    async fn updater_normal_merge_fallback_url_and_user_file_untouched() {
        let dir = TempDir::new("updater-merge");
        let local = dir.path("feishu-work-calendars.json");
        let auto = dir.path("feishu-work-calendars.auto.json");
        let requested = Arc::new(Mutex::new(Vec::<String>::new()));
        let json_2028 = r#"{
          "year": 2028,
          "papers": ["https://www.gov.cn/zhengce/content/202711/content_2028.htm"],
          "days": [
            { "name": "元旦", "date": "2028-01-01", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-02", "isOffDay": true },
            { "name": "元旦", "date": "2028-01-03", "isOffDay": true },
            { "name": "春节", "date": "2028-01-22", "isOffDay": false }
          ]
        }"#;
        let seen = Arc::clone(&requested);
        let mut updater = WorkCalendarUpdater::new(
            Some(local.clone()),
            Some(auto.clone()),
            fetcher(move |url| {
                seen.lock().push(url.to_string());
                if url.contains("cdn.jsdelivr.net") {
                    ok(503, "")
                } else {
                    ok(200, json_2028)
                }
            }),
            None,
        );
        let status = updater.check_for_updates(shanghai_date(2027, 11, 15, 10, 0), true).await;
        assert_eq!(status.outcome, AutoUpdateOutcome::Updated);
        assert_eq!(status.updated_years, vec![2028]);
        assert_eq!(status.current_coverage_end.as_deref(), Some("2028-12-31"));
        {
            let urls = requested.lock();
            assert_eq!(urls.len(), 2);
            assert!(urls[0].contains("cdn.jsdelivr.net"));
            assert!(urls[1].contains("raw.githubusercontent.com"));
        }
        assert!(!local.exists());
        assert!(auto.exists());

        let file: WorkCalendarAutoFile = serde_json::from_slice(&std::fs::read(&auto).unwrap()).unwrap();
        assert_eq!(file.version, 1);
        let cn = &file.calendars["cn"];
        assert_eq!(cn.coverage.start, "2026-01-01");
        assert_eq!(cn.coverage.end, "2028-12-31");
        assert!(cn.rest_dates.contains(&"2028-01-01".to_string()));
        assert!(cn.work_dates.contains(&"2028-01-22".to_string()));
        assert!(cn.rest_dates.contains(&"2026-02-17".to_string()));
        assert!(cn.rest_dates.contains(&"2027-02-08".to_string()));
        let source = file.sources["cn"].iter().find(|s| s.year == 2028).unwrap();
        assert!(source.url.contains("raw.githubusercontent.com"));
        assert_eq!(source.papers, vec!["https://www.gov.cn/zhengce/content/202711/content_2028.htm".to_string()]);

        let resolution = resolve_detailed("cn", Some(&local), Some(&auto)).unwrap();
        assert_eq!(resolution.source, CalendarSourceKind::AutoUpdated);
        assert_eq!(resolution.definition.coverage.end, "2028-12-31");
        assert_eq!(check(&resolution.definition, "cn", shanghai_date(2028, 1, 1, 9, 0)).status, CalendarStatus::Rest);
        let makeup = check(&resolution.definition, "cn", shanghai_date(2028, 1, 22, 9, 0));
        assert_eq!(makeup.status, CalendarStatus::Working);
        assert_eq!(makeup.reason, CalendarReason::WorkDate);

        let before = requested.lock().len();
        let second = updater.check_for_updates(shanghai_date(2027, 11, 16, 10, 0), true).await;
        assert_eq!(second.outcome, AutoUpdateOutcome::UpToDate);
        assert_eq!(requested.lock().len(), before);
    }

    #[tokio::test]
    async fn updater_404_and_empty_days_are_not_errors() {
        let dir = TempDir::new("updater-404");
        let auto = dir.path("feishu-work-calendars.auto.json");
        let mut u404 = WorkCalendarUpdater::new(None, Some(auto.clone()), fetcher(|_| ok(404, "")), None);
        let s = u404.check_for_updates(shanghai_date(2027, 10, 1, 10, 0), true).await;
        assert_eq!(s.outcome, AutoUpdateOutcome::NotPublished);
        assert!(!s.outcome.is_error());
        assert_eq!(s.pending_years, vec![2028]);
        assert!(!auto.exists());

        let mut empty = WorkCalendarUpdater::new(
            None,
            Some(auto.clone()),
            fetcher(|_| ok(200, r#"{"year": 2028, "papers": [], "days": []}"#)),
            None,
        );
        let s = empty.check_for_updates(shanghai_date(2027, 10, 1, 10, 0), true).await;
        assert_eq!(s.outcome, AutoUpdateOutcome::NotPublished);
        assert!(!s.outcome.is_error());
        assert_eq!(s.pending_years, vec![2028]);
        assert!(!auto.exists());
    }

    #[tokio::test]
    async fn updater_validation_failures_discard_data_and_record_reason() {
        let bad = [
            ("year mismatch", r#"{"year": 2027, "days": [{"date": "2028-01-01", "isOffDay": true}]}"#),
            ("invalid calendar date", r#"{"year": 2028, "days": [{"date": "2028-02-30", "isOffDay": true}]}"#),
            ("date outside requested year", r#"{"year": 2028, "days": [{"date": "2029-01-01", "isOffDay": true}]}"#),
            (
                "duplicate date",
                r#"{"year": 2028, "days": [{"date": "2028-01-01", "isOffDay": true}, {"date": "2028-01-01", "isOffDay": true}]}"#,
            ),
            (
                "conflicting rest and work",
                r#"{"year": 2028, "days": [{"date": "2028-01-01", "isOffDay": true}, {"date": "2028-01-01", "isOffDay": false}]}"#,
            ),
        ];
        let dir = TempDir::new("updater-bad");
        for (name, json) in bad {
            let auto = dir.path(&format!("auto-{}.json", uuid::Uuid::new_v4()));
            let body = json.to_string();
            let mut u = WorkCalendarUpdater::new(None, Some(auto.clone()), fetcher(move |_| ok(200, &body)), None);
            let s = u.check_for_updates(shanghai_date(2027, 11, 15, 10, 0), true).await;
            assert_eq!(s.outcome, AutoUpdateOutcome::ValidationFailed, "{name}");
            assert!(s.outcome.is_error(), "{name}");
            assert!(!s.detail.is_empty(), "{name}");
            assert_eq!(s.current_coverage_end.as_deref(), Some("2027-12-31"), "{name}");
            assert!(!auto.exists(), "{name}");
        }
    }

    #[tokio::test]
    async fn updater_disabled_does_not_perform_network_requests() {
        let dir = TempDir::new("updater-off");
        let auto = dir.path("feishu-work-calendars.auto.json");
        let count = Arc::new(Mutex::new(0));
        let c = Arc::clone(&count);
        let mut u = WorkCalendarUpdater::new(
            None,
            Some(auto.clone()),
            fetcher(move |_| {
                *c.lock() += 1;
                ok(500, "")
            }),
            None,
        );
        let s = u.check_for_updates(shanghai_date(2027, 11, 15, 10, 0), false).await;
        assert_eq!(*count.lock(), 0);
        assert_eq!(s.outcome, AutoUpdateOutcome::Disabled);
        assert!(!s.enabled);
        assert!(!auto.exists());
    }

    #[tokio::test]
    async fn updater_network_failure_and_missing_auto_path() {
        let mut u = WorkCalendarUpdater::new(None, None, fetcher(|_| Err("offline".into())), None);
        let s = u.check_for_updates(shanghai_date(2027, 11, 15, 10, 0), true).await;
        assert_eq!(s.outcome, AutoUpdateOutcome::Failed);
        assert_eq!(s.detail, "2028: offline");

        let mut u = WorkCalendarUpdater::new(
            None,
            None,
            fetcher(|_| ok(200, r#"{"year": 2028, "days": [{"date": "2028-01-01", "isOffDay": true}]}"#)),
            None,
        );
        let s = u.check_for_updates(shanghai_date(2027, 11, 15, 10, 0), true).await;
        assert_eq!(s.outcome, AutoUpdateOutcome::Failed);
        assert_eq!(s.detail, fugue_conversations::i18n::l("Managed auto-update calendar path is not configured."));
        assert!(s.updated_years.is_empty());
    }

    #[test]
    fn spillover_dates_and_merge() {
        assert!(is_allowed_holiday_cn_date("2027-12-30", 2028));
        assert!(!is_allowed_holiday_cn_date("2027-12-24", 2028));
        assert!(is_allowed_holiday_cn_date("2028-06-01", 2028));
        let merged = merge(2028, &["2027-12-31".into(), "2028-01-01".into()], &[], &builtin_china()).unwrap();
        assert_eq!(merged.coverage.end, "2028-12-31");
        assert!(merged.rest_dates.contains(&"2027-12-31".to_string()));
    }

    #[test]
    fn state_and_status_read_the_apps_json() {
        let raw = r#"{
          "lastAutoUpdateStatus": {"enabled": false, "lastCheckedAt": "2027-11-15T02:00:00Z", "outcome": "mystery",
            "detail": "x", "currentCoverageEnd": "2027-12-31", "updatedYears": [2028]},
          "lastExpiryReminderAtByCalendar": {"cn": "2027-11-30T01:00:00Z"},
          "lastExpiryReminderCoverageEndByCalendar": {"cn": "2027-12-31"}
        }"#;
        let state: WorkCalendarState = serde_json::from_str(raw).unwrap();
        let status = state.last_auto_update_status.clone().unwrap();
        assert!(!status.enabled);
        assert_eq!(status.outcome, AutoUpdateOutcome::NeverChecked);
        assert_eq!(status.updated_years, vec![2028]);
        assert_eq!(state.last_expiry_reminder_at_by_calendar["cn"], shanghai_date(2027, 11, 30, 9, 0));
        let round: WorkCalendarState = serde_json::from_value(serde_json::to_value(&state).unwrap()).unwrap();
        assert_eq!(round, state);
        assert_eq!(serde_json::from_str::<WorkCalendarState>("{}").unwrap(), WorkCalendarState::empty());
        let json = status.json_object();
        assert_eq!(json["outcome"], "never_checked");
        assert_eq!(json["coverage_end"], "2027-12-31");
        assert_eq!(json["last_checked_at"], "2027-11-15T02:00:00Z");
    }
}
