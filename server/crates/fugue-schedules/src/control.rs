//! `fugue feishu schedule.*` against the server's scheduler: a port of the Mac app's
//! `LocalControl.dispatchFeishuControl` (list, show, defaults, calendars, runs, add, update,
//! pause, resume, delete, run). Same arguments, same JSON answers, same messages.

use super::calendar;
use super::cron::parse_once_date;
use super::engine::{NewTaskInput, ScheduleEngine, ScheduleError};
use super::host::ScheduleHost;
use super::model::{
    DeliveryMode, OptionalDoublePatch, PreconditionPatch, SchedulePrecondition, ScheduledTask, ScheduledTaskPatch,
    TaskState,
};
use super::timezone;
use super::title;
use super::types::{iso8601, CalendarDayType, LauncherAgent, ScheduleSettings, ScheduleTarget, ScheduleTrigger};
use serde_json::{json, Map, Value};
use std::fmt;
use std::sync::Arc;

/// `LocalControlFailure`'s codes as these answers use them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ControlErrorCode {
    BadRequest,
    NotFound,
    Conflict,
}

impl ControlErrorCode {
    pub fn raw(self) -> &'static str {
        match self {
            Self::BadRequest => "bad_request",
            Self::NotFound => "not_found",
            Self::Conflict => "conflict",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlError {
    pub message: String,
    pub code: ControlErrorCode,
}

impl ControlError {
    pub fn bad_request(message: impl Into<String>) -> Self {
        Self { message: message.into(), code: ControlErrorCode::BadRequest }
    }

    pub fn not_found(message: impl Into<String>) -> Self {
        Self { message: message.into(), code: ControlErrorCode::NotFound }
    }
}

impl fmt::Display for ControlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for ControlError {}

/// `mapScheduleControlError`.
impl From<ScheduleError> for ControlError {
    fn from(e: ScheduleError) -> Self {
        let code = match e {
            ScheduleError::TaskNotFound(_) => ControlErrorCode::NotFound,
            ScheduleError::TaskInFlight(_) => ControlErrorCode::Conflict,
            _ => ControlErrorCode::BadRequest,
        };
        Self { message: e.to_string(), code }
    }
}

/// `FeishuBridgeSlashHandlers.resolveLauncherAgent`.
pub fn resolve_launcher_agent(raw: &str) -> Option<LauncherAgent> {
    match raw.to_lowercase().as_str() {
        "claude" | "claude-code" | "cc" => Some(LauncherAgent::Claude),
        "codex" => Some(LauncherAgent::Codex),
        "traex" | "trae" => Some(LauncherAgent::Traex),
        "agy" | "antigravity" => Some(LauncherAgent::Antigravity),
        "cursor" | "cursor-agent" => Some(LauncherAgent::Cursor),
        _ => None,
    }
}

fn arg_str<'a>(args: &'a Value, key: &str) -> Option<&'a str> {
    args.get(key).and_then(Value::as_str)
}

/// `as? Bool`: a JSON boolean (or 0/1, as NSNumber bridges).
fn arg_bool(args: &Value, key: &str) -> Option<bool> {
    match args.get(key)? {
        Value::Bool(b) => Some(*b),
        Value::Number(n) => n.as_f64().map(|v| v != 0.0),
        _ => None,
    }
}

/// `as? NSNumber`: a number or a boolean.
fn arg_number(args: &Value, key: &str) -> Option<f64> {
    match args.get(key)? {
        Value::Number(n) => n.as_f64(),
        Value::Bool(b) => Some(if *b { 1.0 } else { 0.0 }),
        _ => None,
    }
}

fn required_id(args: &Value) -> Result<String, ControlError> {
    match arg_str(args, "id") {
        Some(id) if !id.is_empty() => Ok(id.to_string()),
        _ => Err(ControlError::bad_request("Task ID or name is required")),
    }
}

fn parse_schedule_trigger(
    args: &Value,
    required: bool,
    tz: chrono_tz::Tz,
) -> Result<Option<ScheduleTrigger>, ControlError> {
    let count = ["cron", "at", "every"].iter().filter(|k| args.get(**k).is_some()).count();
    if count > 1 {
        return Err(ControlError::bad_request("Specify at most one of --cron, --at, or --every"));
    }
    if let Some(cron) = arg_str(args, "cron") {
        if cron.trim().is_empty() {
            return Err(ControlError::bad_request("--cron expression cannot be empty"));
        }
        return Ok(Some(ScheduleTrigger::Cron { expression: cron.to_string(), time_zone_id: None }));
    }
    if let Some(at) = arg_str(args, "at") {
        let Some(parsed) = parse_once_date(at, tz) else {
            return Err(ControlError::bad_request("Invalid --at date; use ISO-8601 such as 2026-11-30T09:00"));
        };
        return Ok(Some(ScheduleTrigger::Once { at: parsed }));
    }
    if let Some(every) = arg_number(args, "every") {
        return Ok(Some(ScheduleTrigger::Interval { minutes: every as i64 }));
    }
    if required {
        return Err(ControlError::bad_request("Specify one of --cron, --at, or --every"));
    }
    Ok(None)
}

fn parse_schedule_delivery_mode(args: &Value) -> Result<Option<DeliveryMode>, ControlError> {
    let has_mode = args.get("mode").is_some();
    let has_notify = arg_bool(args, "notify") == Some(true);
    if has_mode && has_notify {
        return Err(ControlError::bad_request("--mode and --notify are mutually exclusive"));
    }
    if let Some(mode) = arg_str(args, "mode") {
        return match mode.trim().to_lowercase().as_str() {
            "launch" | "launchagent" => Ok(Some(DeliveryMode::LaunchAgent)),
            "notify" | "notifyonly" => Ok(Some(DeliveryMode::NotifyOnly)),
            _ => Err(ControlError::bad_request("--mode must be launch or notify")),
        };
    }
    Ok(has_notify.then_some(DeliveryMode::NotifyOnly))
}

fn parse_schedule_target(args: &Value, allow_inherit: bool) -> Result<Option<ScheduleTarget>, ControlError> {
    let Some(raw) = arg_str(args, "target") else { return Ok(None) };
    ScheduleTarget::parse(raw, allow_inherit).map(Some).ok_or_else(|| {
        ControlError::bad_request(if allow_inherit {
            "--target must be dm, inherit, or oc_xxx"
        } else {
            "--target must be dm or oc_xxx"
        })
    })
}

const WORKSPACE_NAME_MAX_LENGTH: usize = 60;
const WORKSPACE_NAME_MAX_SCALARS: usize = 128;

/// `FeishuBridgePreferences.validateScheduleWorkspaceName`: the trimmed name, the default for a
/// blank one; refuses control characters and names over 60 characters.
pub fn validate_workspace_name(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(ScheduleSettings::default_workspace_name());
    }
    if trimmed.chars().any(char::is_control) {
        return Err(fugue_conversations::i18n::l("Workspace name cannot contain control characters."));
    }
    if trimmed.chars().count() > WORKSPACE_NAME_MAX_LENGTH || trimmed.chars().count() > WORKSPACE_NAME_MAX_SCALARS {
        return Err(fugue_conversations::lf!("Workspace name must be at most %d characters.", WORKSPACE_NAME_MAX_LENGTH));
    }
    Ok(trimmed.to_string())
}

/// `schedule.defaults`: the arguments checked as `LocalControl` and
/// `FeishuBridgeCoordinator.updateScheduleDefaults` checked them, applied to `current`. None
/// when the arguments change nothing. `group_validator` refuses a group target (a message).
pub fn validate_defaults_update(
    args: &Value,
    current: &ScheduleSettings,
    group_validator: &dyn Fn(&str) -> Option<String>,
) -> Result<Option<ScheduleSettings>, ControlError> {
    let target = parse_schedule_target(args, false)?;
    let title_template = arg_str(args, "title_template").map(String::from);
    // Some(None): use the system zone.
    let time_zone: Option<Option<String>> = match arg_str(args, "time_zone") {
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.to_lowercase() == "system" {
                Some(None)
            } else {
                let Some(valid) = timezone::validated_identifier(trimmed) else {
                    return Err(ControlError::bad_request(format!(
                        "Invalid time zone '{raw}'. Use a valid IANA time zone (e.g. Asia/Singapore) or 'system'."
                    )));
                };
                Some(Some(valid))
            }
        }
        None => None,
    };
    let tab_idle_close_hours = arg_number(args, "tab_idle_close_hours");
    let max_run_hours = match args.get("max_run_hours") {
        None => None,
        Some(Value::Number(n)) if n.as_f64().is_some_and(f64::is_finite) => n.as_f64(),
        Some(_) => return Err(ControlError::bad_request("--max-run-hours expects a positive number")),
    };
    let failure_alert_threshold = match args.get("failure_alert_threshold") {
        None => None,
        Some(Value::Number(n)) if n.as_f64().is_some_and(|v| v.is_finite() && v.floor() == v) => {
            n.as_f64().map(|v| v as i64)
        }
        Some(_) => return Err(ControlError::bad_request("--failure-alert-threshold expects an integer >= 1")),
    };
    let dedicated_workspace = match args.get("dedicated_workspace") {
        None => None,
        Some(Value::Bool(b)) => Some(*b),
        Some(_) => return Err(ControlError::bad_request("--dedicated-workspace expects on or off")),
    };
    let workspace_name = match args.get("workspace_name") {
        None => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => return Err(ControlError::bad_request("--workspace-name expects a string")),
    };
    let has_updates = target.is_some()
        || title_template.is_some()
        || time_zone.is_some()
        || tab_idle_close_hours.is_some()
        || max_run_hours.is_some()
        || failure_alert_threshold.is_some()
        || dedicated_workspace.is_some()
        || workspace_name.is_some();
    if !has_updates {
        return Ok(None);
    }

    let mut next = current.clone();
    if let Some(target) = target {
        if !target.is_valid_default_target() {
            return Err(ScheduleError::InvalidDefaultTarget.into());
        }
        if let ScheduleTarget::Group(raw) = &target {
            let chat = raw.trim();
            if !ScheduleTarget::is_valid_group_chat_id(chat) {
                return Err(ScheduleError::InvalidGroupTarget(raw.clone()).into());
            }
            if let Some(rejection) = group_validator(chat).filter(|r| !r.is_empty()) {
                return Err(ScheduleError::GroupTargetRejected(rejection).into());
            }
            next.default_target = ScheduleTarget::Group(chat.to_string());
        } else {
            next.default_target = target;
        }
    }
    if let Some(template) = title_template {
        let trimmed = template.trim();
        if trimmed.is_empty() {
            return Err(ScheduleError::EmptyTitleTemplate.into());
        }
        title::validate(trimmed).map_err(|e| ControlError::bad_request(e.to_string()))?;
        next.default_title_template = trimmed.to_string();
    }
    if let Some(tz) = time_zone {
        next.default_time_zone = tz;
    }
    if let Some(hours) = tab_idle_close_hours {
        if !(hours.is_finite() && hours >= 0.0) {
            return Err(ScheduleError::InvalidTabIdleCloseHours.into());
        }
        next.tab_idle_close_hours = hours;
    }
    if let Some(hours) = max_run_hours {
        if !(hours.is_finite() && hours > 0.0) {
            return Err(ScheduleError::InvalidMaxRunHours.into());
        }
        next.max_run_hours = hours;
    }
    if let Some(threshold) = failure_alert_threshold {
        if threshold < 1 {
            return Err(ScheduleError::InvalidFailureAlertThreshold.into());
        }
        next.failure_alert_threshold = threshold;
    }
    if let Some(dedicated) = dedicated_workspace {
        next.use_dedicated_workspace = dedicated;
    }
    if let Some(name) = workspace_name {
        next.workspace_name = validate_workspace_name(&name).map_err(ControlError::bad_request)?;
    }
    Ok(Some(next))
}

/// A task as the CLI shows it (`jsonObject(defaultTimeZoneID:systemTimeZone:)`).
pub fn task_json<H: ScheduleHost>(engine: &ScheduleEngine<H>, task: &ScheduledTask) -> Value {
    let system = engine.host().system_time_zone();
    task.json_object(&task.trigger.display_summary(&system), &engine.runtime_time_zone_identifier(task))
}

fn task_json_with_calendar<H: ScheduleHost>(engine: &ScheduleEngine<H>, task: &ScheduledTask) -> Value {
    let mut obj = task_json(engine, task);
    if let Some(status) = engine.calendar_status(task, None) {
        obj["calendar_expired"] = json!(status.is_expired);
        if let Some(end) = status.coverage_end {
            obj["calendar_coverage_end"] = json!(end);
        }
    }
    obj
}

/// Answers `fugue feishu <subcommand>` for the `schedule.*` subcommands.
pub async fn dispatch<H: ScheduleHost>(
    engine: &Arc<ScheduleEngine<H>>,
    subcommand: &str,
    args: &Value,
) -> Result<Value, ControlError> {
    let host = engine.host();
    let system = host.system_time_zone();
    let lower = subcommand.to_lowercase();
    match lower.as_str() {
        "schedule.list" => {
            let items: Vec<Value> = engine.tasks().iter().map(|t| task_json_with_calendar(engine, t)).collect();
            Ok(json!({ "tasks": items }))
        }
        "schedule.show" => {
            let id = required_id(args).map_err(|_| ControlError::bad_request("Task ID or name is required"))?;
            let Some(task) = engine.find_task(&id) else {
                return Err(ControlError::not_found(format!("No scheduled task matched '{id}'")));
            };
            let settings = host.settings();
            let resolved_target = task.target.resolved(&settings.default_target);
            let effective_template = task.title_template.clone().unwrap_or_else(|| settings.default_title_template.clone());
            let effective_idle = task.tab_idle_close_hours.unwrap_or(settings.tab_idle_close_hours);
            let (preview_next, preview_check) = engine.preview(&task, None);
            let next_run_at = if task.state == TaskState::Active { task.next_run_at.or(preview_next) } else { None };
            let next_run_number = engine.next_dispatched_run_number(&task.id);
            let cal_status = engine.calendar_status(&task, None);
            let mut task_obj = task_json(engine, &task);
            if let Some(status) = &cal_status {
                task_obj["calendar_expired"] = json!(status.is_expired);
                if let Some(end) = &status.coverage_end {
                    task_obj["calendar_coverage_end"] = json!(end);
                }
            }
            let mut payload = Map::new();
            payload.insert("task".into(), task_obj);
            payload.insert("resolved_target".into(), json!(resolved_target.json_value()));
            payload.insert("effective_title_template".into(), json!(effective_template));
            payload.insert("effective_tab_idle_close_hours".into(), json!(effective_idle));
            payload.insert("effective_time_zone".into(), json!(engine.runtime_time_zone_identifier(&task)));
            payload.insert("time_zone_source".into(), json!(engine.time_zone_source(&task)));
            if let Some(next) = next_run_at {
                payload.insert("next_run_at".into(), json!(iso8601::format(&next)));
                let preview = title::preview(
                    title::TitleTask {
                        name: &task.name,
                        title_template: task.title_template.as_deref(),
                        trigger: &task.trigger,
                        agent: task.agent,
                    },
                    next,
                    &settings.default_title_template,
                    settings.default_time_zone.as_deref(),
                    &system,
                    next_run_number,
                    Some(fugue_conversations::i18n::language()),
                );
                payload.insert("next_title_preview".into(), json!(preview));
            }
            if let Some(check) = &preview_check {
                payload.insert("calendar_check".into(), json!(check.localized_summary()));
            }
            if let Some(status) = cal_status {
                payload.insert("calendar_expired".into(), json!(status.is_expired));
                if let Some(end) = status.coverage_end {
                    payload.insert("calendar_coverage_end".into(), json!(end));
                }
                if let Some(reason) = status.reason {
                    payload.insert("calendar_reason".into(), json!(reason.raw()));
                }
            }
            Ok(Value::Object(payload))
        }
        "schedule.defaults" => {
            let current = host.settings();
            let validator = |chat: &str| host.validate_group_target(chat);
            if let Some(next) = validate_defaults_update(args, &current, &validator)? {
                host.apply_settings(next);
            }
            let settings = host.settings();
            let dedicated = host.dedicated_workspace_status();
            let effective_tz = settings.default_time_zone.clone().unwrap_or_else(|| system.identifier.clone());
            Ok(json!({
                "defaults": {
                    "target": settings.default_target.json_value(),
                    "title_template": settings.default_title_template,
                    "time_zone": settings.default_time_zone,
                    "effective_time_zone": effective_tz,
                    "tab_idle_close_hours": settings.tab_idle_close_hours,
                    "max_run_hours": settings.max_run_hours,
                    "failure_alert_threshold": settings.failure_alert_threshold,
                    "dedicated_workspace": settings.use_dedicated_workspace,
                    "workspace_name": settings.resolved_workspace_name(),
                    "dedicated_workspace_id": dedicated.session_id,
                    "dedicated_workspace_open": dedicated.is_open,
                }
            }))
        }
        "schedule.calendars" => {
            let check_date = arg_str(args, "date")
                .filter(|d| calendar::is_valid_iso_date(d))
                .and_then(|d| parse_once_date(&format!("{d}T09:00:00+08:00"), system.tz))
                .unwrap_or_else(|| host.now());
            let refresh = arg_bool(args, "refresh") == Some(true);
            let status = if refresh {
                engine.refresh_work_calendars(None).await
            } else {
                engine.work_calendar_auto_update_status()
            };
            let items: Vec<Value> = calendar::list_calendars(engine.calendar_local_file(), engine.calendar_auto_file())
                .into_iter()
                .map(|cal| {
                    let mut dict = json!({
                        "id": cal.id,
                        "kind": match cal.kind {
                            super::types::CalendarSourceKind::Builtin => "builtin",
                            super::types::CalendarSourceKind::AutoUpdated => "auto_updated",
                            super::types::CalendarSourceKind::Local => "local",
                        },
                        "source": cal.kind.cli_source_label(),
                        "label": cal.display_label(),
                    });
                    if let Some(tz) = &cal.time_zone {
                        dict["time_zone"] = json!(tz);
                    }
                    if let Some(cov) = &cal.coverage {
                        dict["coverage_start"] = json!(cov.start);
                        dict["coverage_end"] = json!(cov.end);
                    }
                    if let Some(err) = &cal.error {
                        dict["error"] = json!(err);
                    } else if let Some(check) = calendar::check_for_task(
                        Some(&cal.id),
                        CalendarDayType::Workday,
                        false,
                        check_date,
                        engine.calendar_local_file(),
                        engine.calendar_auto_file(),
                    ) {
                        dict["status"] = json!(check.status.raw());
                        dict["reason"] = json!(check.reason.raw());
                        if let Some(d) = check.date {
                            dict["date"] = json!(d);
                        }
                    }
                    dict
                })
                .collect();
            let mut response = json!({ "calendars": items, "auto_update": status.json_object() });
            if refresh {
                response["refreshed"] = json!(true);
            }
            Ok(response)
        }
        "schedule.runs" => {
            let task_id = arg_str(args, "id");
            let limit = arg_number(args, "limit").map(|n| n as i64).unwrap_or(20).max(1) as usize;
            let runs: Vec<Value> = engine.recent_runs(task_id, limit).iter().map(|r| r.json_object()).collect();
            Ok(json!({ "runs": runs }))
        }
        "schedule.add" => {
            let explicit_tz = match arg_str(args, "time_zone") {
                Some(raw) => Some(timezone::validated_identifier(raw).ok_or_else(|| {
                    ControlError::bad_request(format!(
                        "Invalid time zone '{raw}'. Use a valid IANA time zone (e.g. Asia/Singapore)."
                    ))
                })?),
                None => None,
            };
            let Some(mut trigger) = parse_schedule_trigger(args, true, system.tz)? else {
                return Err(ControlError::bad_request("Specify one of --cron, --at, or --every"));
            };
            if let Some(tz) = explicit_tz {
                let ScheduleTrigger::Cron { expression, .. } = &trigger else {
                    return Err(ControlError::bad_request("--tz only applies to cron schedules"));
                };
                trigger = ScheduleTrigger::Cron { expression: expression.clone(), time_zone_id: Some(tz) };
            }
            let prompt = arg_str(args, "prompt").unwrap_or("").trim().to_string();
            if prompt.is_empty() {
                return Err(ControlError::bad_request("--prompt is required"));
            }
            let day_raw = arg_str(args, "day_type").unwrap_or("workday").to_lowercase();
            let day_type = match day_raw.as_str() {
                "workday" => CalendarDayType::Workday,
                "restday" => CalendarDayType::Restday,
                _ => return Err(ControlError::bad_request("--day must be workday or restday")),
            };
            let agent = match arg_str(args, "agent") {
                Some(raw) => resolve_launcher_agent(raw)
                    .ok_or_else(|| ControlError::bad_request(format!("Unknown agent: '{raw}'")))?,
                None => host.default_launcher_agent(),
            };
            let chat = arg_str(args, "chat").map(String::from);
            let target = parse_schedule_target(args, true)?;
            if target.is_some() && chat.is_some() {
                return Err(ControlError::bad_request("--target and --chat are mutually exclusive"));
            }
            let delivery_mode = parse_schedule_delivery_mode(args)?.unwrap_or_default();
            let precondition = arg_str(args, "precondition_script").map(|script| {
                SchedulePrecondition::new(script, arg_bool(args, "precondition_enabled").unwrap_or(true))
            });
            let input = NewTaskInput {
                name: arg_str(args, "name").unwrap_or("").to_string(),
                trigger,
                calendar_id: arg_str(args, "calendar").map(String::from),
                calendar_day_type: day_type,
                agent,
                agent_command: arg_str(args, "agent_command").map(String::from),
                model: arg_str(args, "model").map(String::from),
                effort: arg_str(args, "effort").map(String::from),
                working_directory: arg_str(args, "cwd").unwrap_or("~").to_string(),
                prompt,
                target_chat_id: chat,
                target,
                delivery_mode,
                title_template: arg_str(args, "title_template").map(String::from),
                precondition,
                silent: arg_bool(args, "silent").unwrap_or(false),
                missed_alert: arg_bool(args, "missed_alert").unwrap_or(true),
                tab_idle_close_hours: arg_number(args, "tab_idle_close_hours"),
            };
            let task = engine.add_task(input)?;
            Ok(json!({ "task": task_json(engine, &task) }))
        }
        "schedule.update" => {
            let id = required_id(args)?;
            let mut patch = ScheduledTaskPatch {
                name: arg_str(args, "name").map(String::from),
                trigger: parse_schedule_trigger(args, false, system.tz)?,
                ..Default::default()
            };
            if let Some(raw) = arg_str(args, "time_zone") {
                patch.time_zone_id = Some(timezone::validated_identifier(raw).ok_or_else(|| {
                    ControlError::bad_request(format!(
                        "Invalid time zone '{raw}'. Use a valid IANA time zone (e.g. Asia/Singapore)."
                    ))
                })?);
            }
            patch.calendar_id = arg_str(args, "calendar").map(String::from);
            if let Some(raw) = arg_str(args, "day_type") {
                patch.calendar_day_type = Some(match raw.to_lowercase().as_str() {
                    "workday" => CalendarDayType::Workday,
                    "restday" => CalendarDayType::Restday,
                    _ => return Err(ControlError::bad_request("--day must be workday or restday")),
                });
            }
            if let Some(raw) = arg_str(args, "agent") {
                patch.agent = Some(
                    resolve_launcher_agent(raw)
                        .ok_or_else(|| ControlError::bad_request(format!("Unknown agent: '{raw}'")))?,
                );
            }
            patch.agent_command = arg_str(args, "agent_command").map(String::from);
            patch.model = arg_str(args, "model").map(String::from);
            patch.effort = arg_str(args, "effort").map(String::from);
            patch.working_directory = arg_str(args, "cwd").map(String::from);
            patch.prompt = arg_str(args, "prompt").map(String::from);
            patch.delivery_mode = parse_schedule_delivery_mode(args)?;
            patch.target = parse_schedule_target(args, true)?;
            patch.title_template = arg_str(args, "title_template").map(String::from);
            let clear_pre = arg_bool(args, "clear_precondition") == Some(true);
            let pre_script = arg_str(args, "precondition_script").map(String::from);
            let pre_enabled = arg_bool(args, "precondition_enabled");
            if clear_pre {
                if pre_script.is_some() || pre_enabled.is_some() {
                    return Err(ControlError::bad_request(
                        "--no-precondition cannot be combined with other precondition options",
                    ));
                }
                patch.precondition = Some(PreconditionPatch::Clear);
            } else if let Some(script) = pre_script {
                patch.precondition = Some(PreconditionPatch::Set { script, enabled: pre_enabled });
            } else if let Some(enabled) = pre_enabled {
                patch.precondition = Some(PreconditionPatch::SetEnabled(enabled));
            }
            patch.silent = arg_bool(args, "silent");
            patch.missed_alert = arg_bool(args, "missed_alert");
            if arg_bool(args, "clear_tab_idle_close_hours") == Some(true) {
                patch.tab_idle_close_hours = Some(OptionalDoublePatch::Clear);
            } else if let Some(hours) = arg_number(args, "tab_idle_close_hours") {
                patch.tab_idle_close_hours = Some(OptionalDoublePatch::Set(hours));
            }
            let updated = engine.update_task(&id, patch)?;
            Ok(json!({ "task": task_json(engine, &updated) }))
        }
        "schedule.pause" | "schedule.resume" => {
            let id = required_id(args)?;
            let pause = lower == "schedule.pause";
            let Some(task) = engine.set_paused(pause, &id) else {
                return Err(ControlError::not_found(format!("No scheduled task matched '{id}'")));
            };
            Ok(json!({ "task": task_json(engine, &task) }))
        }
        "schedule.delete" => {
            let id = required_id(args)?;
            let Some(task) = engine.delete_task(&id) else {
                return Err(ControlError::not_found(format!("No scheduled task matched '{id}'")));
            };
            Ok(json!({ "task": task_json(engine, &task) }))
        }
        "schedule.run" => {
            let id = required_id(args)?;
            let skip = arg_bool(args, "skip_precondition") == Some(true);
            let Some(run) = engine.run_task_now(&id, skip).await else {
                return Err(ControlError::not_found(format!("No scheduled task matched '{id}'")));
            };
            Ok(json!({ "run": run.json_object() }))
        }
        _ => Err(ControlError::bad_request(format!("Unknown Feishu subcommand: {subcommand}"))),
    }
}
