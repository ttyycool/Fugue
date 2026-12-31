//! Types the schedule modules share. Their JSON is what the Mac app wrote
//! (`feishu-schedules.json` and friends, Swift `Codable` with ISO 8601 dates), so the app's
//! files import as they are.

use chrono::{DateTime, SecondsFormat, TimeZone, Utc};
use serde::{Deserialize, Deserializer, Serialize, Serializer};

/// The agent a scheduled task starts (`FeishuLauncherAgent`; raw values are persisted).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum LauncherAgent {
    Codex,
    Traex,
    #[default]
    Claude,
    Antigravity,
    Cursor,
}

impl LauncherAgent {
    pub const ALL: [LauncherAgent; 5] = [
        Self::Codex,
        Self::Traex,
        Self::Claude,
        Self::Antigravity,
        Self::Cursor,
    ];

    pub fn raw(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Traex => "traex",
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
            Self::Cursor => "cursor",
        }
    }

    /// The raw value, or one of the agents' other names (`agy`, `cursor-agent`, `trae`).
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "codex" => Some(Self::Codex),
            "traex" | "trae" => Some(Self::Traex),
            "claude" | "claude-code" => Some(Self::Claude),
            "antigravity" | "agy" => Some(Self::Antigravity),
            "cursor" | "cursor-agent" => Some(Self::Cursor),
            _ => None,
        }
    }

    /// The agent's id for `agent.launch` / `agent.catalog` (contract C3).
    pub fn launch_id(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Traex => "traex",
            Self::Claude => "claude",
            Self::Antigravity => "agy",
            Self::Cursor => "cursor",
        }
    }

    /// `FeishuLauncherAgent.optionLabel`: the launcher's agent picker.
    pub fn option_label(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Traex => "TRAE (traex)",
            Self::Claude => "Claude Code",
            Self::Antigravity => "Antigravity (agy)",
            Self::Cursor => "Cursor (cursor-agent)",
        }
    }

    /// `FeishuLauncherAgent.displayName`.
    pub fn display_name(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::Traex => "TRAE",
            Self::Claude => "Claude Code",
            Self::Antigravity => "Antigravity",
            Self::Cursor => "Cursor",
        }
    }
}

/// When a task fires (`FeishuScheduleTrigger`). JSON as Swift synthesizes it for an enum with
/// associated values: `{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}}`,
/// `{"once":{"at":"2026-12-10T01:00:00Z"}}`, `{"interval":{"minutes":30}}`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ScheduleTrigger {
    #[serde(rename = "cron")]
    Cron {
        expression: String,
        #[serde(rename = "timeZoneID", default, skip_serializing_if = "Option::is_none")]
        time_zone_id: Option<String>,
    },
    #[serde(rename = "once")]
    Once {
        #[serde(with = "iso8601")]
        at: DateTime<Utc>,
    },
    #[serde(rename = "interval")]
    Interval { minutes: i64 },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum CalendarDayType {
    #[default]
    Workday,
    Restday,
}

impl CalendarDayType {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Workday => "workday",
            Self::Restday => "restday",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CalendarStatus {
    Working,
    Rest,
    Error,
    Bypassed,
}

impl CalendarStatus {
    pub fn raw(self) -> &'static str {
        match self {
            Self::Working => "working",
            Self::Rest => "rest",
            Self::Error => "error",
            Self::Bypassed => "bypassed",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CalendarReason {
    WorkDate,
    RestDate,
    WorkWeek,
    RestWeek,
    CalendarMissing,
    CalendarInvalid,
    CalendarOutOfCoverage,
    ManualBypass,
    CalendarOnceUnsupported,
    SearchLimit,
    ScheduleExhausted,
}

impl CalendarReason {
    pub fn raw(self) -> &'static str {
        match self {
            Self::WorkDate => "work_date",
            Self::RestDate => "rest_date",
            Self::WorkWeek => "work_week",
            Self::RestWeek => "rest_week",
            Self::CalendarMissing => "calendar_missing",
            Self::CalendarInvalid => "calendar_invalid",
            Self::CalendarOutOfCoverage => "calendar_out_of_coverage",
            Self::ManualBypass => "manual_bypass",
            Self::CalendarOnceUnsupported => "calendar_once_unsupported",
            Self::SearchLimit => "search_limit",
            Self::ScheduleExhausted => "schedule_exhausted",
        }
    }
}

/// A calendar's names (`FeishuWorkCalendarDisplayNames`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct CalendarDisplayNames {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub zh: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub en: Option<String>,
}

impl CalendarDisplayNames {
    /// The name in the bridge's language (`fugue_conversations::i18n`), else the other one, else "".
    pub fn localized(&self) -> String {
        match fugue_conversations::i18n::language() {
            fugue_conversations::i18n::Language::SimplifiedChinese => {
                self.zh.clone().or_else(|| self.en.clone()).unwrap_or_default()
            }
            fugue_conversations::i18n::Language::English => self.en.clone().or_else(|| self.zh.clone()).unwrap_or_default(),
        }
    }
}

/// The outcome of checking a date against a work calendar (`FeishuCalendarCheck`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CalendarCheck {
    pub calendar: String,
    pub status: CalendarStatus,
    pub reason: CalendarReason,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub date: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_names: Option<CalendarDisplayNames>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub day_type: Option<CalendarDayType>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub matches: Option<bool>,
}

impl CalendarCheck {
    /// `FeishuCalendarCheck.localizedSummary`.
    pub fn localized_summary(&self) -> String {
        let localized = self.display_names.as_ref().map(|n| n.localized()).unwrap_or_default();
        let name = if localized.is_empty() { self.calendar.clone() } else { localized };
        let date = self.date.clone().unwrap_or_default();
        match self.status {
            CalendarStatus::Working => fugue_conversations::lf!("%@: Workday (%@)", name, date),
            CalendarStatus::Rest => fugue_conversations::lf!("%@: Rest day (%@)", name, date),
            CalendarStatus::Bypassed => fugue_conversations::lf!("%@: Manual run (calendar bypassed)", name),
            CalendarStatus::Error => fugue_conversations::lf!("%@: Calendar error (%@)", name, self.reason.raw()),
        }
    }
}

/// Where a calendar definition came from (`FeishuWorkCalendarSummary.Kind`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CalendarSourceKind {
    Builtin,
    AutoUpdated,
    Local,
}

impl CalendarSourceKind {
    pub fn localized_label(self) -> String {
        fugue_conversations::i18n::l(match self {
            Self::Builtin => "Built-in",
            Self::AutoUpdated => "Auto-updated",
            Self::Local => "Custom",
        })
    }

    pub fn cli_source_label(self) -> &'static str {
        match self {
            Self::Builtin => "builtin",
            Self::AutoUpdated => "auto_updated",
            Self::Local => "custom",
        }
    }
}

/// Where a task posts (`FeishuScheduleTarget`). JSON: `"inherit"`, `"direct"` or the group's
/// `oc_…` chat id.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
pub enum ScheduleTarget {
    /// The bridge's default target (`ScheduleSettings::default_target`).
    #[default]
    Inherit,
    /// The owner's direct messages with the bot.
    Direct,
    /// A group chat (`oc_…`).
    Group(String),
}

impl ScheduleTarget {
    pub fn is_valid_group_chat_id(raw: &str) -> bool {
        let trimmed = raw.trim();
        trimmed.starts_with("oc_") && trimmed.chars().count() > 3 && !trimmed.chars().any(char::is_whitespace)
    }

    pub fn parse(raw: &str, allow_inherit: bool) -> Option<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        match trimmed.to_lowercase().as_str() {
            "inherit" => allow_inherit.then_some(Self::Inherit),
            "dm" | "direct" => Some(Self::Direct),
            _ => Self::is_valid_group_chat_id(trimmed).then(|| Self::Group(trimmed.to_string())),
        }
    }

    /// Older apps stored `targetChatID`: `oc_…` is that group, anything else inherits.
    pub fn migrated_from_legacy_target_chat_id(legacy: Option<&str>) -> Self {
        let trimmed = legacy.unwrap_or("").trim();
        if Self::is_valid_group_chat_id(trimmed) {
            Self::Group(trimmed.to_string())
        } else {
            Self::Inherit
        }
    }

    pub fn json_value(&self) -> String {
        match self {
            Self::Inherit => "inherit".into(),
            Self::Direct => "direct".into(),
            Self::Group(chat) => chat.clone(),
        }
    }

    pub fn is_valid_default_target(&self) -> bool {
        *self != Self::Inherit
    }

    pub fn resolved(&self, default_target: &ScheduleTarget) -> ScheduleTarget {
        match self {
            Self::Inherit if default_target.is_valid_default_target() => default_target.clone(),
            Self::Inherit => Self::Direct,
            other => other.clone(),
        }
    }
}

impl Serialize for ScheduleTarget {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&self.json_value())
    }
}

impl<'de> Deserialize<'de> for ScheduleTarget {
    fn deserialize<D: Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(d)?;
        Self::parse(&raw, true)
            .ok_or_else(|| serde::de::Error::custom(format!("Invalid FeishuScheduleTarget value: '{raw}'")))
    }
}

/// The bridge settings the scheduler reads (the app's `FeishuBridgePreferences.schedule*`, the
/// owner and the default target). The app pushes them with the Feishu settings
/// (`feishu.set_config`'s `schedule`); the server keeps the last ones it was given.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ScheduleSettings {
    /// `ownerOpenID`.
    pub owner_open_id: String,
    /// `targetID` / `receiveIDType` (`open_id`, `chat_id`...): the bridge's default conversation.
    pub target_id: String,
    pub receive_id_type: String,
    pub default_target: ScheduleTarget,
    pub default_title_template: String,
    /// IANA name; `None` uses the server's system time zone.
    pub default_time_zone: Option<String>,
    /// Hours after which a finished run's tab is closed (0: never).
    pub tab_idle_close_hours: f64,
    /// Hours after which a run still going counts as timed out (0: never).
    pub max_run_hours: f64,
    pub failure_alert_threshold: i64,
    pub calendar_auto_update: bool,
    pub use_dedicated_workspace: bool,
    pub workspace_name: String,
    /// The launcher's default agent (`defaultLauncherAgent`), for tasks added without one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub default_launcher_agent: Option<String>,
}

impl ScheduleSettings {
    pub const DEFAULT_TITLE_TEMPLATE: &'static str = "⏰ {{name}} {{date}}";
    pub const DEFAULT_TAB_IDLE_CLOSE_HOURS: f64 = 12.0;
    pub const DEFAULT_MAX_RUN_HOURS: f64 = 4.0;
    pub const DEFAULT_FAILURE_ALERT_THRESHOLD: i64 = 3;
    pub const DEFAULT_CALENDAR_AUTO_UPDATE: bool = true;
    pub const DEFAULT_USE_DEDICATED_WORKSPACE: bool = false;

    /// `FeishuBridgePreferences.defaultScheduleWorkspaceName`.
    pub fn default_workspace_name() -> String {
        fugue_conversations::i18n::l("Scheduled Tasks")
    }

    /// `resolvedScheduleWorkspaceName`: the name, or the default when blank.
    pub fn resolved_workspace_name(&self) -> String {
        let trimmed = self.workspace_name.trim();
        if trimmed.is_empty() {
            Self::default_workspace_name()
        } else {
            trimmed.to_string()
        }
    }

    /// `trimmedOwnerOpenID`: the owner, else the default target when it is a person (`ou_…`).
    pub fn trimmed_owner_open_id(&self) -> String {
        let explicit = self.owner_open_id.trim();
        if !explicit.is_empty() {
            return explicit.to_string();
        }
        let target = self.trimmed_target_id();
        if self.effective_receive_id_type() == "open_id" && target.starts_with("ou_") {
            return target;
        }
        String::new()
    }

    /// `effectiveReceiveIDType`: inferred from an `oc_`/`ou_` target, else as configured.
    pub fn effective_receive_id_type(&self) -> String {
        let id = self.trimmed_target_id();
        if id.starts_with("oc_") {
            "chat_id".into()
        } else if id.starts_with("ou_") {
            "open_id".into()
        } else {
            self.receive_id_type.clone()
        }
    }

    pub fn trimmed_target_id(&self) -> String {
        self.target_id.trim().to_string()
    }
}

impl Default for ScheduleSettings {
    fn default() -> Self {
        Self {
            owner_open_id: String::new(),
            target_id: String::new(),
            receive_id_type: "chat_id".into(),
            default_target: ScheduleTarget::Direct,
            default_title_template: Self::DEFAULT_TITLE_TEMPLATE.into(),
            default_time_zone: None,
            tab_idle_close_hours: Self::DEFAULT_TAB_IDLE_CLOSE_HOURS,
            max_run_hours: Self::DEFAULT_MAX_RUN_HOURS,
            failure_alert_threshold: Self::DEFAULT_FAILURE_ALERT_THRESHOLD,
            calendar_auto_update: Self::DEFAULT_CALENDAR_AUTO_UPDATE,
            use_dedicated_workspace: Self::DEFAULT_USE_DEDICATED_WORKSPACE,
            workspace_name: String::new(),
            default_launcher_agent: None,
        }
    }
}

/// ISO 8601 as Swift's `JSONEncoder.dateEncodingStrategy = .iso8601` writes it
/// (`2026-12-10T01:00:00Z`, whole seconds) and reads it (any offset, fractions tolerated).
pub mod iso8601 {
    use super::*;

    pub fn format(date: &DateTime<Utc>) -> String {
        date.to_rfc3339_opts(SecondsFormat::Secs, true)
    }

    pub fn parse(raw: &str) -> Option<DateTime<Utc>> {
        DateTime::parse_from_rfc3339(raw.trim()).ok().map(|d| d.with_timezone(&Utc))
    }

    pub fn serialize<S: Serializer>(date: &DateTime<Utc>, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&format(date))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<DateTime<Utc>, D::Error> {
        let raw = String::deserialize(d)?;
        parse(&raw).ok_or_else(|| serde::de::Error::custom(format!("invalid ISO 8601 date: {raw}")))
    }

    /// For `Option<DateTime<Utc>>` fields (`#[serde(default, with = "iso8601::option")]`). An
    /// unreadable value reads as `None`, as the app's `try?` decoding did.
    pub mod option {
        use super::*;

        pub fn serialize<S: Serializer>(date: &Option<DateTime<Utc>>, s: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(d) => s.serialize_str(&format(d)),
                None => s.serialize_none(),
            }
        }

        pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<DateTime<Utc>>, D::Error> {
            let raw = Option::<serde_json::Value>::deserialize(d)?;
            Ok(raw.and_then(|v| v.as_str().and_then(parse)))
        }
    }
}

/// Whole seconds since 1970 as a UTC date (tests, conversions).
pub fn utc_from_unix(seconds: i64) -> DateTime<Utc> {
    Utc.timestamp_opt(seconds, 0).single().unwrap_or_else(Utc::now)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn triggers_read_and_write_the_apps_json() {
        let cron: ScheduleTrigger =
            serde_json::from_str(r#"{"cron":{"expression":"0 9 * * 1-5","timeZoneID":"Asia/Shanghai"}}"#).unwrap();
        assert_eq!(
            cron,
            ScheduleTrigger::Cron { expression: "0 9 * * 1-5".into(), time_zone_id: Some("Asia/Shanghai".into()) }
        );
        let legacy: ScheduleTrigger = serde_json::from_str(r#"{"cron":{"expression":"@daily"}}"#).unwrap();
        assert_eq!(serde_json::to_string(&legacy).unwrap(), r#"{"cron":{"expression":"@daily"}}"#);
        let once: ScheduleTrigger = serde_json::from_str(r#"{"once":{"at":"2026-12-10T09:30:00+08:00"}}"#).unwrap();
        assert_eq!(serde_json::to_string(&once).unwrap(), r#"{"once":{"at":"2026-12-10T01:30:00Z"}}"#);
        let every: ScheduleTrigger = serde_json::from_str(r#"{"interval":{"minutes":30}}"#).unwrap();
        assert_eq!(every, ScheduleTrigger::Interval { minutes: 30 });
    }

    #[test]
    fn calendar_checks_use_the_apps_keys() {
        let raw = r#"{"calendar":"cn","status":"working","reason":"work_week","date":"2026-12-10","timeZone":"Asia/Shanghai","dayType":"workday","matches":true}"#;
        let check: CalendarCheck = serde_json::from_str(raw).unwrap();
        assert_eq!(check.reason, CalendarReason::WorkWeek);
        assert_eq!(check.time_zone.as_deref(), Some("Asia/Shanghai"));
        assert_eq!(serde_json::to_string(&check).unwrap(), raw);
    }

    #[test]
    fn agents_keep_their_raw_values() {
        assert_eq!(serde_json::to_string(&LauncherAgent::Antigravity).unwrap(), "\"antigravity\"");
        assert_eq!(LauncherAgent::parse("agy"), Some(LauncherAgent::Antigravity));
        assert_eq!(LauncherAgent::Antigravity.launch_id(), "agy");
    }
}
