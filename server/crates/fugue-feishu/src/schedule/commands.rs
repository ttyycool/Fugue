//! `/schedule` from Feishu, answered by the server's scheduler: a port of the Mac app's
//! `FeishuScheduleCommandHandler` (list, show, calendars, runs, pause, resume, delete, run, add,
//! update; the shell-style tokenizer and the `add`/`update` flag parsers) and of the
//! `FeishuScheduleDisplayHelpers` its cards use. Each reply is a launcher status card, as the
//! app's `postStatusReply` posted it; `service.rs` sends them.

use super::service::{CommandContext, CommandReply};
use crate::card20::escape_markdown_inline as esc;
use chrono::{DateTime, Utc};
use fugue_conversations::i18n::l;
use fugue_conversations::lf;
use fugue_schedules::calendar;
use fugue_schedules::calendar_update::AutoUpdateOutcome;
use fugue_schedules::control::resolve_launcher_agent;
use fugue_schedules::cron::{format_local_timestamp, parse_once_date, CronExpression};
use fugue_schedules::engine::{format_hours, NewTaskInput, ScheduleEngine, ScheduleError};
use fugue_schedules::host::ScheduleHost;
use fugue_schedules::model::{
    DeliveryMode, OptionalDoublePatch, PreconditionPatch, RunOutcome, ScheduleRunRecord, ScheduleStats,
    ScheduleTaskCalendarStatus, SchedulePrecondition, ScheduledTask, ScheduledTaskPatch, TaskState, TriggerKind,
};
use fugue_schedules::timezone::{self, NamedTimeZone};
use fugue_schedules::title::{self, TitleTask};
use fugue_schedules::types::{CalendarCheck, CalendarDayType, LauncherAgent, ScheduleSettings, ScheduleTarget, ScheduleTrigger};

/// `ParsedScheduleAdd`.
#[derive(Debug, Clone, PartialEq)]
pub struct ParsedScheduleAdd {
    pub name: String,
    pub trigger: ScheduleTrigger,
    pub calendar_id: Option<String>,
    pub calendar_day_type: CalendarDayType,
    pub agent: LauncherAgent,
    pub agent_command: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub working_directory: String,
    pub prompt: String,
    pub target_chat_id: Option<String>,
    pub target: Option<ScheduleTarget>,
    pub delivery_mode: DeliveryMode,
    pub title_template: Option<String>,
    pub precondition: Option<SchedulePrecondition>,
    pub silent: bool,
    pub missed_alert: bool,
    pub tab_idle_close_hours: Option<f64>,
}

/// `ParsedScheduleUpdate`.
#[derive(Debug, Clone, PartialEq)]
pub struct ParsedScheduleUpdate {
    pub id_or_name: String,
    pub patch: ScheduledTaskPatch,
}

/// `ScheduleCommandParseError`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ScheduleCommandParseError {
    /// Show the usage card.
    ShowUsage,
    Message(String),
}

impl std::fmt::Display for ScheduleCommandParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::ShowUsage => Ok(()),
            Self::Message(text) => f.write_str(text),
        }
    }
}

type ParseResult<T> = Result<T, ScheduleCommandParseError>;

fn msg(text: String) -> ScheduleCommandParseError {
    ScheduleCommandParseError::Message(text)
}

// MARK: - Labels (FeishuScheduleSettingsLogic)

/// `Outcome.localizedLabel`.
pub fn outcome_label(outcome: RunOutcome) -> String {
    l(match outcome {
        RunOutcome::Dispatched => "Started",
        RunOutcome::Completed => "Completed",
        RunOutcome::Failed => "Run Failed",
        RunOutcome::TimedOut => "Timed Out",
        RunOutcome::Interrupted => "Interrupted",
        RunOutcome::SkippedCalendar => "Skipped (Calendar)",
        RunOutcome::SkippedPrecondition => "Skipped (Precondition)",
        RunOutcome::SkippedOverlap => "Skipped (Overlap)",
        RunOutcome::Missed => "Missed",
    })
}

/// `TriggerKind.localizedLabel`.
pub fn trigger_kind_label(kind: TriggerKind) -> String {
    l(match kind {
        TriggerKind::Scheduled => "Scheduled",
        TriggerKind::Manual => "Manual",
    })
}

/// `FeishuWorkCalendarAutoUpdateStatus.Outcome.localizedLabel`.
pub fn auto_update_outcome_label(outcome: AutoUpdateOutcome) -> String {
    l(match outcome {
        AutoUpdateOutcome::NeverChecked => "Never checked",
        AutoUpdateOutcome::Updated => "Updated",
        AutoUpdateOutcome::UpToDate => "Up to date",
        AutoUpdateOutcome::NotPublished => "Not published yet",
        AutoUpdateOutcome::Disabled => "Disabled",
        AutoUpdateOutcome::ValidationFailed => "Validation failed",
        AutoUpdateOutcome::Failed => "Check failed",
    })
}

/// `FeishuCalendarDayType.label`.
pub fn day_type_label(day: CalendarDayType) -> String {
    l(match day {
        CalendarDayType::Workday => "Workday",
        CalendarDayType::Restday => "Rest day",
    })
}

/// A group chat the bot knows, by id and name (`FeishuDiscoveredChat`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DiscoveredChat {
    pub id: String,
    pub name: String,
}

/// `abbreviateChatID`.
pub fn abbreviate_chat_id(chat_id: &str) -> String {
    let trimmed = chat_id.trim();
    let chars: Vec<char> = trimmed.chars().collect();
    if chars.len() <= 16 {
        return trimmed.to_string();
    }
    let head: String = chars[..10].iter().collect();
    let tail: String = chars[chars.len() - 4..].iter().collect();
    format!("{head}…{tail}")
}

/// `groupDisplayName`.
pub fn group_display_name(chat_id: &str, chats: &[DiscoveredChat], include_full_id_with_name: bool) -> String {
    let clean = chat_id.trim();
    if let Some(matched) = chats.iter().find(|c| c.id == clean) {
        let name = matched.name.trim();
        if !name.is_empty() {
            return if include_full_id_with_name { format!("{name} ({clean})") } else { name.to_string() };
        }
    }
    if include_full_id_with_name {
        clean.to_string()
    } else {
        abbreviate_chat_id(clean)
    }
}

/// `targetDisplayText`.
pub fn target_display_text(
    target: &ScheduleTarget,
    default_target: &ScheduleTarget,
    chats: &[DiscoveredChat],
    include_resolved_for_inherit: bool,
) -> String {
    match target {
        ScheduleTarget::Direct => l("Direct Message"),
        ScheduleTarget::Group(chat) => group_display_name(chat, chats, false),
        ScheduleTarget::Inherit => {
            if !include_resolved_for_inherit {
                return l("Inherit Default");
            }
            let effective = target.resolved(default_target);
            let resolved = target_display_text(&effective, default_target, chats, false);
            lf!("Inherit Default (%@)", resolved)
        }
    }
}

/// `ledgerSummaryText`.
pub fn ledger_summary_text(stats: &ScheduleStats) -> String {
    lf!(
        "Runs %d · Done %d · Skipped %d · Failed %d · Missed %d",
        stats.dispatched,
        stats.completed,
        stats.skipped,
        stats.failed,
        stats.missed
    )
}

/// `consecutiveFailuresText`.
pub fn consecutive_failures_text(count: i64) -> Option<String> {
    (count > 0).then(|| lf!("Consecutive failures: %d", count))
}

/// `FeishuScheduleTaskStatusPresentation.Tone`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StatusTone {
    Active,
    Paused,
    Completed,
    Expired,
}

/// `taskStatusPresentation`: `(label, tone, calendar expired)`.
pub fn task_status_presentation(
    task: &ScheduledTask,
    calendar_status: Option<&ScheduleTaskCalendarStatus>,
) -> (String, StatusTone, bool) {
    let expired = calendar_status.is_some_and(|s| s.is_expired);
    match task.state {
        TaskState::Active if expired => (l("Calendar Expired"), StatusTone::Expired, true),
        TaskState::Active => (l("Enabled"), StatusTone::Active, false),
        TaskState::Paused => (l("Paused"), StatusTone::Paused, expired),
        TaskState::Completed => (l("Completed"), StatusTone::Completed, false),
    }
}

/// `maxCardPromptCharacters`.
pub const MAX_CARD_PROMPT_CHARACTERS: usize = 1500;

/// `truncatedPromptForCard`: `(text, truncated, total characters)`.
pub fn truncated_prompt_for_card(prompt: &str, max_characters: usize) -> (String, bool, usize) {
    let limit = max_characters.max(1);
    let total = prompt.chars().count();
    if total <= limit {
        return (prompt.to_string(), false, total);
    }
    (prompt.chars().take(limit).collect(), true, total)
}

/// `markdownCodeFence`: a backtick fence longer than any backtick run in `content`.
pub fn markdown_code_fence(content: &str) -> String {
    let mut max_run = 0;
    let mut current = 0;
    for ch in content.chars() {
        if ch == '`' {
            current += 1;
            max_run = max_run.max(current);
        } else {
            current = 0;
        }
    }
    "`".repeat((max_run + 1).max(3))
}

// MARK: - Tokenizer and parsers

/// `tokenizeShellStyle`: keeps newlines inside quotes and empty quoted tokens.
pub fn tokenize_shell_style(raw: &str) -> Vec<String> {
    let normalized = raw.replace("\r\n", "\n").replace('\r', "\n");
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut has_token = false;
    let mut quote: Option<char> = None;
    let mut escaping = false;
    for ch in normalized.chars() {
        if escaping {
            if quote == Some('"') {
                if matches!(ch, '"' | '\\' | '$' | '`') {
                    current.push(ch);
                } else {
                    current.push('\\');
                    current.push(ch);
                }
            } else {
                current.push(ch);
            }
            has_token = true;
            escaping = false;
            continue;
        }
        if ch == '\\' && quote != Some('\'') {
            escaping = true;
            has_token = true;
            continue;
        }
        if let Some(q) = quote {
            if ch == q {
                quote = None;
            } else {
                current.push(ch);
            }
            has_token = true;
            continue;
        }
        if ch == '"' || ch == '\'' {
            quote = Some(ch);
            has_token = true;
            continue;
        }
        if ch.is_whitespace() {
            if has_token {
                tokens.push(std::mem::take(&mut current));
                has_token = false;
            }
        } else {
            current.push(ch);
            has_token = true;
        }
    }
    if escaping {
        current.push('\\');
        has_token = true;
    }
    if has_token {
        tokens.push(current);
    }
    tokens
}

fn split_long_flag(token: &str) -> (String, Option<String>) {
    if token.starts_with("--") {
        if let Some(eq) = token.find('=') {
            return (token[..eq].to_string(), Some(token[eq + 1..].to_string()));
        }
    }
    (token.to_string(), None)
}

fn parse_bool_flag_value(raw: &str, flag: &str) -> ParseResult<bool> {
    match raw.trim().to_lowercase().as_str() {
        "true" | "1" | "yes" | "on" => Ok(true),
        "false" | "0" | "no" | "off" => Ok(false),
        _ => Err(msg(lf!("%@ expects true or false.", flag))),
    }
}

fn parse_delivery_mode_flag_value(raw: &str) -> ParseResult<DeliveryMode> {
    match raw.trim().to_lowercase().as_str() {
        "launch" | "launchagent" => Ok(DeliveryMode::LaunchAgent),
        "notify" | "notifyonly" => Ok(DeliveryMode::NotifyOnly),
        _ => Err(msg(l("--mode must be launch or notify."))),
    }
}

fn parse_day_type(raw: &str) -> ParseResult<CalendarDayType> {
    match raw.trim().to_lowercase().as_str() {
        "workday" => Ok(CalendarDayType::Workday),
        "restday" => Ok(CalendarDayType::Restday),
        _ => Err(msg(l("--day must be workday or restday."))),
    }
}

fn parse_time_zone_flag(raw: &str) -> ParseResult<String> {
    timezone::validated_identifier(raw).ok_or_else(|| {
        msg(lf!("Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).", raw))
    })
}

fn parse_tab_idle_hours(raw: &str) -> ParseResult<Option<f64>> {
    let trimmed = raw.trim();
    if trimmed.eq_ignore_ascii_case("default") {
        return Ok(None);
    }
    match trimmed.parse::<f64>() {
        Ok(h) if h.is_finite() && h >= 0.0 => Ok(Some(h)),
        _ => Err(msg(l("--tab-idle-close-hours expects a non-negative number or 'default'."))),
    }
}

fn parse_target_flag(raw: &str) -> ParseResult<ScheduleTarget> {
    ScheduleTarget::parse(raw, true)
        .ok_or_else(|| msg(lf!("Invalid target '%@'. Use dm, inherit, or a group chat ID (oc_…).", raw)))
}

fn parse_every(raw: &str) -> ParseResult<i64> {
    match raw.parse::<i64>() {
        Ok(m) if m > 0 => Ok(m),
        _ => Err(msg(l("--every expects a positive integer number of minutes."))),
    }
}

/// Walks tokens, taking a flag's value inline (`--x=v`) or from the next token.
struct Cursor<'a> {
    tokens: &'a [String],
    i: usize,
}

impl Cursor<'_> {
    fn next_val(&mut self, flag: &str, inline: Option<String>) -> ParseResult<String> {
        if let Some(inline) = inline {
            return Ok(inline);
        }
        if self.i + 1 >= self.tokens.len() {
            return Err(msg(lf!("Option %@ is missing its value.", flag)));
        }
        self.i += 1;
        Ok(self.tokens[self.i].clone())
    }
}

/// `parseScheduleAddCommand`. Local dates (`--at 2026-12-10 09:00`) are read in `system`.
pub fn parse_schedule_add_command(
    tokens: &[String],
    default_agent: LauncherAgent,
    system: &NamedTimeZone,
) -> ParseResult<ParsedScheduleAdd> {
    let mut cron_expr: Option<String> = None;
    let mut explicit_tz: Option<String> = None;
    let mut once_at: Option<DateTime<Utc>> = None;
    let mut interval: Option<i64> = None;
    let mut trigger_flags = 0;
    let mut calendar_id = None;
    let mut day_type = CalendarDayType::Workday;
    let mut agent = default_agent;
    let mut agent_command = None;
    let mut model = None;
    let mut effort = None;
    let mut cwd = "~".to_string();
    let mut name = String::new();
    let mut delivery_mode = DeliveryMode::LaunchAgent;
    let (mut saw_mode, mut saw_notify) = (false, false);
    let mut target_chat_id = None;
    let mut raw_target: Option<String> = None;
    let mut title_template = None;
    let mut precondition_script: Option<String> = None;
    let mut precondition_enabled: Option<bool> = None;
    let mut silent = false;
    let (mut saw_silent, mut saw_no_silent) = (false, false);
    let mut missed_alert = true;
    let mut tab_idle_close_hours = None;
    let mut explicit_prompt: Option<String> = None;
    let mut prompt_parts: Vec<String> = Vec::new();
    let mut in_prompt_rest = false;
    let mut c = Cursor { tokens, i: 0 };

    while c.i < tokens.len() {
        let tok = tokens[c.i].clone();
        if in_prompt_rest {
            prompt_parts.push(tok);
            c.i += 1;
            continue;
        }
        if tok == "--" {
            in_prompt_rest = true;
            c.i += 1;
            continue;
        }
        let (flag, inline) = split_long_flag(&tok);
        match flag.as_str() {
            "--prompt-file" | "--precondition-file" => {
                return Err(msg(lf!("%@ is not supported in Feishu chat; pass quoted text inline instead.", flag)));
            }
            "--no-precondition" => return Err(msg(l("--no-precondition only applies to /schedule update."))),
            "--cron" => {
                cron_expr = Some(c.next_val(&flag, inline)?);
                trigger_flags += 1;
            }
            "--at" | "--once" => {
                let raw = c.next_val(&flag, inline)?;
                once_at = Some(
                    parse_once_date(&raw, system.tz)
                        .ok_or_else(|| msg(lf!("Invalid date/time for %@: %@", flag.clone(), raw.clone())))?,
                );
                trigger_flags += 1;
            }
            "--every" | "--interval" => {
                interval = Some(parse_every(&c.next_val(&flag, inline)?)?);
                trigger_flags += 1;
            }
            "--tz" | "--time-zone" => explicit_tz = Some(parse_time_zone_flag(&c.next_val(&flag, inline)?)?),
            "--cal" | "--calendar" => calendar_id = Some(c.next_val(&flag, inline)?),
            "--day" | "--day-type" => day_type = parse_day_type(&c.next_val(&flag, inline)?)?,
            "--agent" => {
                let raw = c.next_val(&flag, inline)?;
                agent = resolve_launcher_agent(&raw).ok_or_else(|| msg(lf!("Unknown agent: %@", raw.clone())))?;
            }
            "--agent-command" => agent_command = Some(c.next_val(&flag, inline)?),
            "--model" => model = Some(c.next_val(&flag, inline)?),
            "--effort" => effort = Some(c.next_val(&flag, inline)?),
            "--cwd" => cwd = c.next_val(&flag, inline)?,
            "--name" => name = c.next_val(&flag, inline)?,
            "--prompt" => explicit_prompt = Some(c.next_val(&flag, inline)?),
            "--mode" => {
                if saw_notify {
                    return Err(msg(l("--mode and --notify cannot be combined.")));
                }
                delivery_mode = parse_delivery_mode_flag_value(&c.next_val(&flag, inline)?)?;
                saw_mode = true;
            }
            "--notify" => {
                if inline.is_some() {
                    return Err(msg(l("--notify does not take a value.")));
                }
                if saw_mode {
                    return Err(msg(l("--mode and --notify cannot be combined.")));
                }
                delivery_mode = DeliveryMode::NotifyOnly;
                saw_notify = true;
            }
            "--chat" => target_chat_id = Some(c.next_val(&flag, inline)?),
            "--target" => raw_target = Some(c.next_val(&flag, inline)?),
            "--title" => title_template = Some(c.next_val(&flag, inline)?),
            "--precondition" => precondition_script = Some(c.next_val(&flag, inline)?),
            "--precondition-enabled" => {
                precondition_enabled = Some(parse_bool_flag_value(&c.next_val(&flag, inline)?, "--precondition-enabled")?)
            }
            "--silent" => {
                if inline.is_some() {
                    return Err(msg(l("--silent does not take a value.")));
                }
                if saw_no_silent {
                    return Err(msg(l("--silent and --no-silent cannot be combined.")));
                }
                silent = true;
                saw_silent = true;
            }
            "--no-silent" => {
                if inline.is_some() {
                    return Err(msg(l("--no-silent does not take a value.")));
                }
                if saw_silent {
                    return Err(msg(l("--silent and --no-silent cannot be combined.")));
                }
                silent = false;
                saw_no_silent = true;
            }
            "--missed-alert" => missed_alert = parse_bool_flag_value(&c.next_val(&flag, inline)?, "--missed-alert")?,
            "--tab-idle-close-hours" => tab_idle_close_hours = parse_tab_idle_hours(&c.next_val(&flag, inline)?)?,
            _ => {
                if tok.starts_with("--") {
                    return Err(msg(lf!("Unknown option: %@", flag)));
                }
                if cron_expr.is_none() && once_at.is_none() && interval.is_none() && !tok.starts_with('-') {
                    // Positional shorthand: a 5-field cron or a date/time.
                    if CronExpression::parse(&tok).is_ok() {
                        cron_expr = Some(tok);
                        trigger_flags += 1;
                    } else if let Some(at) = parse_once_date(&tok, system.tz) {
                        once_at = Some(at);
                        trigger_flags += 1;
                    } else {
                        prompt_parts.push(tok);
                    }
                } else {
                    prompt_parts.push(tok);
                }
            }
        }
        c.i += 1;
    }

    if trigger_flags > 1 {
        return Err(msg(l("Specify at most one of --cron, --at, or --every.")));
    }
    let trigger = if let Some(expression) = cron_expr {
        ScheduleTrigger::Cron { expression, time_zone_id: explicit_tz }
    } else if let Some(at) = once_at {
        if explicit_tz.is_some() {
            return Err(msg(l("--tz can only be set on cron schedules.")));
        }
        ScheduleTrigger::Once { at }
    } else if let Some(minutes) = interval {
        if explicit_tz.is_some() {
            return Err(msg(l("--tz can only be set on cron schedules.")));
        }
        ScheduleTrigger::Interval { minutes }
    } else {
        return Err(ScheduleCommandParseError::ShowUsage);
    };

    let target = match raw_target {
        Some(raw) => {
            if target_chat_id.is_some() {
                return Err(msg(l("--target and --chat cannot be combined.")));
            }
            Some(parse_target_flag(&raw)?)
        }
        None => None,
    };
    if precondition_enabled.is_some() && precondition_script.is_none() {
        return Err(msg(l("--precondition-enabled requires --precondition when creating a task.")));
    }
    let precondition = precondition_script.map(|s| SchedulePrecondition::new(s, precondition_enabled.unwrap_or(true)));
    let prompt = match explicit_prompt {
        Some(p) => {
            if !prompt_parts.is_empty() {
                return Err(msg(l("Specify prompt once using either --prompt or positional text.")));
            }
            p.trim().to_string()
        }
        None => prompt_parts.join(" ").trim().to_string(),
    };
    Ok(ParsedScheduleAdd {
        name,
        trigger,
        calendar_id,
        calendar_day_type: day_type,
        agent,
        agent_command,
        model,
        effort,
        working_directory: cwd,
        prompt,
        target_chat_id,
        target,
        delivery_mode,
        title_template,
        precondition,
        silent,
        missed_alert,
        tab_idle_close_hours,
    })
}

/// `parseScheduleUpdateCommand`. Local dates are read in `system`.
pub fn parse_schedule_update_command(tokens: &[String], system: &NamedTimeZone) -> ParseResult<ParsedScheduleUpdate> {
    if tokens.is_empty() {
        return Err(ScheduleCommandParseError::ShowUsage);
    }
    let mut patch = ScheduledTaskPatch::default();
    let mut positional: Vec<String> = Vec::new();
    let mut trigger_flags = 0;
    let (mut saw_mode, mut saw_notify) = (false, false);
    let (mut saw_precondition, mut saw_no_precondition) = (false, false);
    let mut precondition_script: Option<String> = None;
    let mut precondition_enabled: Option<bool> = None;
    let (mut saw_silent, mut saw_no_silent) = (false, false);
    let mut c = Cursor { tokens, i: 0 };
    let no_pre_conflict = || msg(l("--no-precondition cannot be combined with other precondition options."));

    while c.i < tokens.len() {
        let tok = tokens[c.i].clone();
        if tok == "--" {
            positional.extend(tokens[c.i + 1..].iter().cloned());
            break;
        }
        let (flag, inline) = split_long_flag(&tok);
        match flag.as_str() {
            "--prompt-file" | "--precondition-file" => {
                return Err(msg(lf!("%@ is not supported in Feishu chat; pass quoted text inline instead.", flag)));
            }
            "--chat" => return Err(msg(l("Use --target instead of --chat for /schedule update."))),
            "--name" => patch.name = Some(c.next_val(&flag, inline)?),
            "--cron" => {
                let expression = c.next_val(&flag, inline)?;
                patch.trigger = Some(ScheduleTrigger::Cron { expression, time_zone_id: None });
                trigger_flags += 1;
            }
            "--tz" | "--time-zone" => patch.time_zone_id = Some(parse_time_zone_flag(&c.next_val(&flag, inline)?)?),
            "--at" | "--once" => {
                let raw = c.next_val(&flag, inline)?;
                let at = parse_once_date(&raw, system.tz)
                    .ok_or_else(|| msg(lf!("Invalid date/time for %@: %@", flag.clone(), raw.clone())))?;
                patch.trigger = Some(ScheduleTrigger::Once { at });
                trigger_flags += 1;
            }
            "--every" | "--interval" => {
                let minutes = parse_every(&c.next_val(&flag, inline)?)?;
                patch.trigger = Some(ScheduleTrigger::Interval { minutes });
                trigger_flags += 1;
            }
            "--cal" | "--calendar" => patch.calendar_id = Some(c.next_val(&flag, inline)?),
            "--day" | "--day-type" => patch.calendar_day_type = Some(parse_day_type(&c.next_val(&flag, inline)?)?),
            "--agent" => {
                let raw = c.next_val(&flag, inline)?;
                patch.agent =
                    Some(resolve_launcher_agent(&raw).ok_or_else(|| msg(lf!("Unknown agent: %@", raw.clone())))?);
            }
            "--agent-command" => patch.agent_command = Some(c.next_val(&flag, inline)?),
            "--model" => patch.model = Some(c.next_val(&flag, inline)?),
            "--effort" => patch.effort = Some(c.next_val(&flag, inline)?),
            "--cwd" => patch.working_directory = Some(c.next_val(&flag, inline)?),
            "--prompt" => patch.prompt = Some(c.next_val(&flag, inline)?),
            "--mode" => {
                if saw_notify {
                    return Err(msg(l("--mode and --notify cannot be combined.")));
                }
                patch.delivery_mode = Some(parse_delivery_mode_flag_value(&c.next_val(&flag, inline)?)?);
                saw_mode = true;
            }
            "--notify" => {
                if inline.is_some() {
                    return Err(msg(l("--notify does not take a value.")));
                }
                if saw_mode {
                    return Err(msg(l("--mode and --notify cannot be combined.")));
                }
                patch.delivery_mode = Some(DeliveryMode::NotifyOnly);
                saw_notify = true;
            }
            "--target" => patch.target = Some(parse_target_flag(&c.next_val(&flag, inline)?)?),
            "--title" => patch.title_template = Some(c.next_val(&flag, inline)?),
            "--precondition" => {
                if saw_no_precondition {
                    return Err(no_pre_conflict());
                }
                precondition_script = Some(c.next_val(&flag, inline)?);
                saw_precondition = true;
            }
            "--no-precondition" => {
                if inline.is_some() {
                    return Err(msg(l("--no-precondition does not take a value.")));
                }
                if saw_precondition || precondition_enabled.is_some() {
                    return Err(no_pre_conflict());
                }
                saw_no_precondition = true;
            }
            "--precondition-enabled" => {
                if saw_no_precondition {
                    return Err(no_pre_conflict());
                }
                precondition_enabled = Some(parse_bool_flag_value(&c.next_val(&flag, inline)?, "--precondition-enabled")?);
            }
            "--silent" => {
                if inline.is_some() {
                    return Err(msg(l("--silent does not take a value.")));
                }
                if saw_no_silent {
                    return Err(msg(l("--silent and --no-silent cannot be combined.")));
                }
                patch.silent = Some(true);
                saw_silent = true;
            }
            "--no-silent" => {
                if inline.is_some() {
                    return Err(msg(l("--no-silent does not take a value.")));
                }
                if saw_silent {
                    return Err(msg(l("--silent and --no-silent cannot be combined.")));
                }
                patch.silent = Some(false);
                saw_no_silent = true;
            }
            "--missed-alert" => {
                patch.missed_alert = Some(parse_bool_flag_value(&c.next_val(&flag, inline)?, "--missed-alert")?)
            }
            "--tab-idle-close-hours" => {
                patch.tab_idle_close_hours = Some(match parse_tab_idle_hours(&c.next_val(&flag, inline)?)? {
                    Some(h) => OptionalDoublePatch::Set(h),
                    None => OptionalDoublePatch::Clear,
                })
            }
            _ => {
                if tok.starts_with('-') {
                    return Err(msg(lf!("Unknown option: %@", flag)));
                }
                positional.push(tok);
            }
        }
        c.i += 1;
    }

    if trigger_flags > 1 {
        return Err(msg(l("Specify at most one of --cron, --at, or --every.")));
    }
    if patch.time_zone_id.is_some() {
        if let Some(trigger) = &patch.trigger {
            if !matches!(trigger, ScheduleTrigger::Cron { .. }) {
                return Err(msg(l("--tz can only be set on cron schedules.")));
            }
        }
    }
    if saw_no_precondition {
        patch.precondition = Some(PreconditionPatch::Clear);
    } else if let Some(script) = precondition_script {
        patch.precondition = Some(PreconditionPatch::Set { script, enabled: precondition_enabled });
    } else if let Some(enabled) = precondition_enabled {
        patch.precondition = Some(PreconditionPatch::SetEnabled(enabled));
    }
    let id_or_name = match positional.first() {
        Some(id) if !id.trim().is_empty() => id.clone(),
        _ => return Err(ScheduleCommandParseError::ShowUsage),
    };
    if positional.len() != 1 {
        return Err(msg(l("Unexpected extra arguments for /schedule update.")));
    }
    if patch.is_empty() {
        return Err(msg(l("Specify at least one field to update.")));
    }
    Ok(ParsedScheduleUpdate { id_or_name, patch })
}

// MARK: - Card formatters

/// `formatScheduleListMarkdown`.
pub fn format_schedule_list_markdown(
    tasks: &[ScheduledTask],
    settings: &ScheduleSettings,
    chats: &[DiscoveredChat],
    system: &NamedTimeZone,
    calendar_status: impl Fn(&ScheduledTask) -> Option<ScheduleTaskCalendarStatus>,
) -> String {
    if tasks.is_empty() {
        return format!(
            "<font color='grey'>{}</font>",
            esc(&l("No scheduled tasks yet. Use `/schedule add --cron \"0 9 * * 1-5\" --cal cn <prompt>` or configure tasks in Fugue Settings."))
        );
    }
    tasks
        .iter()
        .take(20)
        .map(|task| {
            let cal_expired = calendar_status(task).is_some_and(|s| s.is_expired);
            let icon = match task.state {
                TaskState::Active if cal_expired => "⚠️",
                TaskState::Active => "🟢",
                TaskState::Paused => "⏸",
                TaskState::Completed => "✅",
            };
            let silent_tag = if task.silent { format!(" · 🔇 {}", l("Silent")) } else { String::new() };
            let tz_id = task.trigger.runtime_time_zone_identifier(settings.default_time_zone.as_deref(), system);
            let cal_badge = task
                .calendar_id
                .as_ref()
                .map(|cal| {
                    if cal_expired {
                        format!(" · 📅 {cal}/{} ⚠️ {}", day_type_label(task.calendar_day_type), l("Calendar expired"))
                    } else {
                        format!(" · 📅 {cal}/{}", day_type_label(task.calendar_day_type))
                    }
                })
                .unwrap_or_default();
            let target_label = target_display_text(&task.target, &settings.default_target, chats, true);
            let next_text = task
                .next_run_at
                .map(|d| format!(" · {}: `{}`", l("Next"), format_local_timestamp(d, system.tz)))
                .unwrap_or_default();
            let streak = consecutive_failures_text(task.stats.consecutive_failures)
                .map(|s| format!(" · <font color='red'>{}</font>", esc(&s)))
                .unwrap_or_default();
            format!(
                "{icon} **{}** (`{}`){silent_tag}\n   `{}` · 🌐 `{tz_id}`{cal_badge} · 🎯 {}{next_text}\n   <font color='grey'>{}</font>{streak}",
                esc(&task.name),
                task.short_id(),
                task.trigger.display_summary(system),
                esc(&target_label),
                esc(&ledger_summary_text(&task.stats)),
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// What `/schedule show` lists beside the task.
pub struct ShowDetails<'a> {
    pub next_run_at: Option<DateTime<Utc>>,
    pub next_title_preview: Option<&'a str>,
    pub calendar_status: Option<&'a ScheduleTaskCalendarStatus>,
    pub calendar_check: Option<&'a CalendarCheck>,
}

/// `formatScheduleShowMarkdown`.
pub fn format_schedule_show_markdown(
    task: &ScheduledTask,
    settings: &ScheduleSettings,
    chats: &[DiscoveredChat],
    details: &ShowDetails<'_>,
    system: &NamedTimeZone,
) -> String {
    let (label, _, cal_expired) = task_status_presentation(task, details.calendar_status);
    let mut status_line = label.clone();
    if cal_expired {
        if let Some(end) = details.calendar_status.and_then(|s| s.coverage_end.clone()).filter(|e| !e.is_empty()) {
            status_line = format!("{label} ({})", lf!("ended %@", end));
        }
    }
    let target_display = match &task.target {
        ScheduleTarget::Inherit => target_display_text(&ScheduleTarget::Inherit, &settings.default_target, chats, true),
        ScheduleTarget::Direct => l("Direct Message"),
        ScheduleTarget::Group(chat) => group_display_name(chat, chats, true),
    };
    let tz_id = task.trigger.runtime_time_zone_identifier(settings.default_time_zone.as_deref(), system);
    let tz_suffix = match task.trigger.resolved_time_zone_source(settings.default_time_zone.as_deref()) {
        "default" => format!(" ({})", l("Default")),
        "system" => format!(" ({})", l("System")),
        _ => String::new(),
    };
    let ts = |d: DateTime<Utc>| format_local_timestamp(d, system.tz);
    let mut lines = vec![
        format!("**{}** (`{}`)", esc(&task.name), task.id),
        format!("• {}: {}", l("Status"), esc(&status_line)),
        format!("• {}: `{}` (`{}`)", l("Schedule"), task.trigger.display_summary(system), task.trigger.kind_label()),
        format!("• {}: `{tz_id}`{tz_suffix}", l("Time Zone")),
    ];
    match &task.calendar_id {
        Some(cal) => {
            let mut desc = format!("`{cal}` ({})", day_type_label(task.calendar_day_type));
            if let Some(summary) = details.calendar_check.map(|c| c.localized_summary()).filter(|s| !s.is_empty()) {
                desc.push_str(&format!(" — {}", esc(&summary)));
            }
            lines.push(format!("• {}: {desc}", l("Work Calendar")));
        }
        None => lines.push(format!("• {}: {}", l("Work Calendar"), l("None"))),
    }
    lines.push(format!("• {}: {}", l("Mode"), esc(&task.delivery_mode.label())));
    lines.push(format!("• {}: {}", l("Agent"), esc(task.agent.display_name())));
    if let Some(command) = &task.agent_command {
        lines.push(format!("• {}: `{}`", l("Agent Command"), command.replace('`', "'")));
    }
    lines.push(format!(
        "• {}: {}",
        l("Model"),
        task.model.as_ref().map(|m| format!("`{m}`")).unwrap_or_else(|| l("Default"))
    ));
    lines.push(format!(
        "• {}: {}",
        l("Effort"),
        task.effort.as_ref().map(|e| format!("`{e}`")).unwrap_or_else(|| l("Default"))
    ));
    lines.push(format!("• {}: `{}`", l("Working Directory"), task.working_directory));
    lines.push(format!("• {}: {}", l("Target"), esc(&target_display)));
    match task.title_template.as_deref().filter(|t| !t.is_empty()) {
        Some(custom) => lines.push(format!("• {}: `{custom}`", l("Title Template"))),
        None => lines.push(format!(
            "• {}: `{}` ({})",
            l("Title Template"),
            settings.default_title_template,
            l("Default")
        )),
    }
    let next_text = details.next_run_at.map(ts).unwrap_or_else(|| l("None"));
    lines.push(format!("• {}: `{next_text}`", l("Next run")));
    if let Some(preview) = details.next_title_preview.filter(|p| !p.is_empty()) {
        lines.push(format!("• {}: {}", l("Next title preview"), esc(preview)));
    }
    let on_off = |b: bool| if b { l("Enabled") } else { l("Disabled") };
    lines.push(format!("• {}: {}", l("Silent"), on_off(task.silent)));
    lines.push(format!("• {}: {}", l("Missed Alert"), on_off(task.missed_alert)));
    let hours_text = |h: f64| if h == 0.0 { l("Disabled (0h)") } else { format!("{}h", format_hours(h)) };
    match task.tab_idle_close_hours {
        Some(h) => lines.push(format!("• {}: {}", l("Idle Tab Close (h)"), hours_text(h))),
        None => lines.push(format!(
            "• {}: {} ({})",
            l("Idle Tab Close (h)"),
            hours_text(settings.tab_idle_close_hours),
            l("Default")
        )),
    }
    match task.last_run_at {
        Some(last) => {
            let outcome_text = task.last_run_outcome.map(outcome_label).unwrap_or_else(|| "-".into());
            let summary = task
                .last_run_summary
                .as_deref()
                .filter(|s| !s.is_empty())
                .map(|s| format!(" — {}", esc(s)))
                .unwrap_or_default();
            lines.push(format!("• {}: `{}` ({}){summary}", l("Last Run"), ts(last), esc(&outcome_text)));
        }
        None => lines.push(format!("• {}: {}", l("Last Run"), l("Never"))),
    }
    let ledger = ledger_summary_text(&task.stats);
    match consecutive_failures_text(task.stats.consecutive_failures) {
        Some(streak) => lines.push(format!(
            "• {}: {} · <font color='red'>{}</font>",
            l("Stats"),
            esc(&ledger),
            esc(&streak)
        )),
        None => lines.push(format!("• {}: {}", l("Stats"), esc(&ledger))),
    }
    if let Some(missed) = task.stats.last_missed_at {
        lines.push(format!("• {}: `{}`", l("Last Missed"), ts(missed)));
    }
    if let Some(sent) = task.stats.failure_alert_sent_at {
        lines.push(format!("• {}: `{}`", l("Failure Alert Sent"), ts(sent)));
    }
    lines.push(format!(
        "• {}: `{}` · {}: `{}`",
        l("Created"),
        ts(task.created_at),
        l("Updated"),
        ts(task.updated_at)
    ));
    let truncated_note = |total: usize| {
        format!(
            "<font color='grey'>{}</font>",
            esc(&lf!(
                "Truncated: showing first %@ of %@ characters.",
                MAX_CARD_PROMPT_CHARACTERS.to_string(),
                total.to_string()
            ))
        )
    };
    match &task.precondition {
        Some(pre) => {
            let (text, truncated, total) = truncated_prompt_for_card(&pre.script, MAX_CARD_PROMPT_CHARACTERS);
            let fence = markdown_code_fence(&text);
            lines.push(format!("• {}: {}", l("Precondition"), on_off(pre.enabled)));
            lines.push(format!("{fence}bash\n{text}\n{fence}"));
            if truncated {
                lines.push(truncated_note(total));
            }
        }
        None => lines.push(format!("• {}: {}", l("Precondition"), l("None"))),
    }
    let (text, truncated, total) = truncated_prompt_for_card(&task.prompt, MAX_CARD_PROMPT_CHARACTERS);
    let fence = markdown_code_fence(&text);
    lines.push(format!("• {}:", l("Prompt")));
    lines.push(format!("{fence}\n{text}\n{fence}"));
    if truncated {
        lines.push(truncated_note(total));
    }
    lines.join("\n")
}

/// `formatScheduleRunsMarkdown`.
pub fn format_schedule_runs_markdown(runs: &[ScheduleRunRecord], system: &NamedTimeZone) -> String {
    if runs.is_empty() {
        return format!("<font color='grey'>{}</font>", esc(&l("No scheduled task runs recorded yet.")));
    }
    runs.iter()
        .map(|run| {
            let icon = match run.outcome {
                RunOutcome::Completed => "✅",
                RunOutcome::Dispatched => "⏳",
                RunOutcome::SkippedCalendar | RunOutcome::SkippedPrecondition | RunOutcome::SkippedOverlap => "⏭",
                RunOutcome::Missed => "⚠️",
                RunOutcome::Failed | RunOutcome::TimedOut | RunOutcome::Interrupted => "❌",
            };
            let run_num = run.run_number.map(|n| format!(" #{n}")).unwrap_or_default();
            let detail = if run.detail.is_empty() { String::new() } else { format!(" — {}", esc(&run.detail)) };
            format!(
                "{icon} `{}` **{}**{run_num} ({} · {}){detail}",
                format_local_timestamp(run.started_at, system.tz),
                esc(&run.task_name),
                esc(&outcome_label(run.outcome)),
                esc(&trigger_kind_label(run.trigger_kind)),
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// `scheduleUsageMarkdown`.
pub fn schedule_usage_markdown() -> String {
    [
        l("• `/schedule [list]` — list all scheduled tasks"),
        l("• `/schedule show <id|name>` — inspect all fields, stats, and next title preview"),
        l("• `/schedule add --cron \"0 9 * * 1-5\" [--tz IANA] [--cal cn] [--day workday|restday] [--agent claude] [--model ...] [--effort ...] [--cwd ~] [--name ...] [--target dm|inherit|oc_...] [--title \"...\"] [--precondition \"...\"] [--silent] [--missed-alert true|false] [--tab-idle-close-hours N] [--notify] <prompt>`"),
        l("• `/schedule update <id|name> [--name ...] [--cron|--at|--every ...] [--tz IANA] [--cal id|none] [--day ...] [--agent ...] [--model ...] [--effort ...] [--cwd ...] [--prompt \"...\"] [--mode launch|notify|--notify] [--target dm|inherit|oc_...] [--title \"...\"] [--precondition \"...\"|--no-precondition|--precondition-enabled true|false] [--silent|--no-silent] [--missed-alert true|false] [--tab-idle-close-hours N|default]`"),
        l("• `--agent-command \"claude-work\"` (add, update) — start the agent with your own command: an alias, a function or a script; `\"\"` goes back to the agent's own"),
        l("• `/schedule run <id|name> [--skip-precondition]` — trigger a task immediately"),
        l("• `/schedule pause|resume|delete <id|name>` — pause, resume, or remove a task"),
        l("• `/schedule runs [id|name]` — show recent run history"),
        l("• `/schedule calendars [YYYY-MM-DD] [--refresh]` — inspect or refresh work calendars"),
    ]
    .join("\n")
}

// MARK: - The handler

fn card(title: String, tag_text: String, tag_color: &str, body: String) -> CommandReply {
    CommandReply::Card { title, tag_text, tag_color: tag_color.to_string(), body }
}

fn usage_card() -> CommandReply {
    card(format!("⏰ {}", l("Scheduled Tasks")), l("Usage"), "blue", schedule_usage_markdown())
}

fn not_found_card(query: &str) -> CommandReply {
    card(
        format!("⏰ {}", l("Scheduled Tasks")),
        l("Not Found"),
        "orange",
        lf!("No scheduled task matched `%@`.", query),
    )
}

fn invalid_card(error: &str) -> CommandReply {
    card(format!("⏰ {}", l("Invalid Schedule")), l("Error"), "red", esc(error))
}

fn title_preview<H: ScheduleHost>(
    engine: &ScheduleEngine<H>,
    task: &ScheduledTask,
    next: DateTime<Utc>,
    settings: &ScheduleSettings,
    system: &NamedTimeZone,
) -> String {
    title::preview(
        TitleTask {
            name: &task.name,
            title_template: task.title_template.as_deref(),
            trigger: &task.trigger,
            agent: task.agent,
        },
        next,
        &settings.default_title_template,
        settings.default_time_zone.as_deref(),
        system,
        engine.next_dispatched_run_number(&task.id),
        Some(fugue_conversations::i18n::language()),
    )
}

/// `handleScheduleCommand`: the owner's `/schedule …` (the caller checked it is the owner's).
pub async fn handle_schedule_command<H: ScheduleHost>(
    engine: &ScheduleEngine<H>,
    args: &str,
    ctx: &CommandContext,
) -> Vec<CommandReply> {
    let tokens = tokenize_shell_style(args.trim());
    let sub = tokens.first().map(|t| t.to_lowercase()).unwrap_or_else(|| "list".into());
    let rest: Vec<String> = tokens.iter().skip(1).cloned().collect();
    let host = engine.host();
    let system = host.system_time_zone();
    let settings = host.settings();
    let query = rest.join(" ").trim().to_string();

    let reply = match sub.as_str() {
        "" | "list" | "ls" => {
            let tasks = engine.tasks();
            let body = format_schedule_list_markdown(&tasks, &settings, &ctx.discovered_chats, &system, |t| {
                engine.calendar_status(t, None)
            });
            card(
                format!("⏰ {}", l("Scheduled Tasks")),
                format!("{}/{}", tasks.iter().filter(|t| t.is_enabled()).count(), tasks.len()),
                "blue",
                body,
            )
        }
        "show" | "get" | "inspect" => {
            if query.is_empty() {
                usage_card()
            } else if let Some(task) = engine.find_task(&query) {
                show_card(engine, &task, &settings, ctx, &system)
            } else {
                not_found_card(&query)
            }
        }
        "calendars" | "cal" => {
            let refresh = rest.iter().any(|r| r == "--refresh");
            let check_date = rest
                .iter()
                .find(|r| *r != "--refresh")
                .filter(|raw| calendar::is_valid_iso_date(raw))
                .and_then(|raw| parse_once_date(&format!("{raw}T09:00:00+08:00"), system.tz))
                .unwrap_or_else(|| host.now());
            if refresh {
                let _ = engine.refresh_work_calendars(None).await;
            }
            calendars_card(engine, check_date, &system)
        }
        "runs" | "history" => {
            let runs = engine.recent_runs((!query.is_empty()).then_some(query.as_str()), 10);
            card(
                format!("📜 {}", l("Schedule Run History")),
                runs.len().to_string(),
                "blue",
                format_schedule_runs_markdown(&runs, &system),
            )
        }
        "pause" | "disable" | "stop" => {
            if query.is_empty() {
                usage_card()
            } else {
                match engine.set_paused(true, &query) {
                    Some(updated) => card(
                        format!("⏸ {}", l("Schedule Paused")),
                        l("Paused"),
                        "neutral",
                        format!("**{}** (`{}`)", esc(&updated.name), updated.short_id()),
                    ),
                    None => not_found_card(&query),
                }
            }
        }
        "resume" | "enable" | "start" => {
            if query.is_empty() {
                usage_card()
            } else {
                match engine.set_paused(false, &query) {
                    Some(updated) => {
                        let next = updated
                            .next_run_at
                            .map(|d| format_local_timestamp(d, system.tz))
                            .unwrap_or_else(|| l("None"));
                        card(
                            format!("▶️ {}", l("Schedule Resumed")),
                            l("Active"),
                            "green",
                            format!("**{}** (`{}`)\n{}: `{next}`", esc(&updated.name), updated.short_id(), l("Next run")),
                        )
                    }
                    None => not_found_card(&query),
                }
            }
        }
        "delete" | "rm" | "remove" => {
            if query.is_empty() {
                usage_card()
            } else {
                match engine.delete_task(&query) {
                    Some(removed) => card(
                        format!("🗑 {}", l("Schedule Deleted")),
                        l("Deleted"),
                        "neutral",
                        format!("**{}** (`{}`)", esc(&removed.name), removed.short_id()),
                    ),
                    None => not_found_card(&query),
                }
            }
        }
        "run" | "trigger" => {
            let skip = rest.iter().any(|t| t == "--skip-precondition");
            let query = rest
                .iter()
                .filter(|t| *t != "--skip-precondition")
                .cloned()
                .collect::<Vec<_>>()
                .join(" ")
                .trim()
                .to_string();
            if query.is_empty() {
                usage_card()
            } else {
                match engine.run_task_now(&query, skip).await {
                    Some(record) => {
                        let color = match record.outcome {
                            RunOutcome::Completed => "green",
                            RunOutcome::Dispatched => "blue",
                            RunOutcome::SkippedCalendar | RunOutcome::SkippedPrecondition | RunOutcome::SkippedOverlap => {
                                "neutral"
                            }
                            RunOutcome::Missed => "orange",
                            RunOutcome::Failed | RunOutcome::TimedOut | RunOutcome::Interrupted => "red",
                        };
                        card(
                            format!("⚡️ {}", l("Manual Schedule Run")),
                            outcome_label(record.outcome),
                            color,
                            format!("**{}** · {}", esc(&record.task_name), esc(&record.detail)),
                        )
                    }
                    None => not_found_card(&query),
                }
            }
        }
        "add" | "create" | "new" => add(engine, &rest, &settings, ctx, &system),
        "update" | "edit" => update(engine, &rest, &settings, ctx, &system),
        _ => usage_card(),
    };
    vec![reply]
}

fn show_card<H: ScheduleHost>(
    engine: &ScheduleEngine<H>,
    task: &ScheduledTask,
    settings: &ScheduleSettings,
    ctx: &CommandContext,
    system: &NamedTimeZone,
) -> CommandReply {
    let (preview_next, preview_check) = engine.preview(task, None);
    let next_run_at = if task.state == TaskState::Active { task.next_run_at.or(preview_next) } else { None };
    let preview_date = next_run_at.or(preview_next).unwrap_or_else(|| engine.host().now());
    let next_title = title_preview(engine, task, preview_date, settings, system);
    let cal_status = engine.calendar_status(task, None);
    let (label, tone, _) = task_status_presentation(task, cal_status.as_ref());
    let color = match tone {
        StatusTone::Active => "green",
        StatusTone::Paused => "neutral",
        StatusTone::Completed => "blue",
        StatusTone::Expired => "red",
    };
    let body = format_schedule_show_markdown(
        task,
        settings,
        &ctx.discovered_chats,
        &ShowDetails {
            next_run_at,
            next_title_preview: Some(&next_title),
            calendar_status: cal_status.as_ref(),
            calendar_check: preview_check.as_ref(),
        },
        system,
    );
    card(format!("📋 {}", l("Scheduled Task Details")), label, color, body)
}

fn calendars_card<H: ScheduleHost>(engine: &ScheduleEngine<H>, check_date: DateTime<Utc>, system: &NamedTimeZone) -> CommandReply {
    let local = engine.calendar_local_file();
    let auto = engine.calendar_auto_file();
    let calendars = calendar::list_calendars(local, auto);
    let mut lines: Vec<String> = calendars
        .iter()
        .map(|cal| {
            let source = cal.kind.localized_label();
            if let Some(err) = &cal.error {
                return format!("• `{}` ({source}) — ⚠️ {err}", cal.id);
            }
            let check = calendar::check_for_task(Some(&cal.id), CalendarDayType::Workday, false, check_date, local, auto);
            let badge = check.map(|c| c.localized_summary()).unwrap_or_default();
            let cov = cal.coverage.as_ref().map(|c| format!("{}..{}", c.start, c.end)).unwrap_or_default();
            format!("• **{}** · `{source}` · `{cov}`\n   {}", esc(&cal.display_label()), esc(&badge))
        })
        .collect();
    let auto_status = engine.work_calendar_auto_update_status();
    let state = if auto_status.enabled { l("Enabled") } else { l("Disabled") };
    let last = auto_status
        .last_checked_at
        .map(|d| format_local_timestamp(d, system.tz))
        .unwrap_or_else(|| l("Never"));
    let cov_end = auto_status.current_coverage_end.clone().unwrap_or_else(|| "-".into());
    lines.push(String::new());
    lines.push(format!(
        "<font color='grey'>{}</font>",
        lf!(
            "Auto-update: %@ · Coverage through: %@ · Last check: %@ (%@)",
            state,
            cov_end,
            last,
            auto_update_outcome_label(auto_status.outcome)
        )
    ));
    card(format!("📅 {}", l("Work Calendars")), calendars.len().to_string(), "blue", lines.join("\n"))
}

fn add<H: ScheduleHost>(
    engine: &ScheduleEngine<H>,
    tokens: &[String],
    settings: &ScheduleSettings,
    ctx: &CommandContext,
    system: &NamedTimeZone,
) -> CommandReply {
    let parsed = match parse_schedule_add_command(tokens, engine.host().default_launcher_agent(), system) {
        Ok(p) => p,
        Err(ScheduleCommandParseError::ShowUsage) => return usage_card(),
        Err(err) => return invalid_card(&err.to_string()),
    };
    let input = NewTaskInput {
        name: parsed.name,
        trigger: parsed.trigger,
        calendar_id: parsed.calendar_id,
        calendar_day_type: parsed.calendar_day_type,
        agent: parsed.agent,
        agent_command: parsed.agent_command,
        model: parsed.model,
        effort: parsed.effort,
        working_directory: parsed.working_directory,
        prompt: parsed.prompt,
        target_chat_id: parsed.target_chat_id,
        target: parsed.target,
        delivery_mode: parsed.delivery_mode,
        title_template: parsed.title_template,
        precondition: parsed.precondition,
        silent: parsed.silent,
        missed_alert: parsed.missed_alert,
        tab_idle_close_hours: parsed.tab_idle_close_hours,
    };
    let task = match engine.add_task(input) {
        Ok(task) => task,
        Err(err) => return invalid_card(&err.to_string()),
    };
    let target_label = target_display_text(&task.target, &settings.default_target, &ctx.discovered_chats, true);
    let mut lines = vec![
        format!("**{}** (`{}`)", esc(&task.name), task.short_id()),
        format!("• {}: `{}`", l("Schedule"), task.trigger.display_summary(system)),
        format!("• {}: `{}`", l("Time Zone"), engine.runtime_time_zone_identifier(&task)),
    ];
    if let Some(cal) = &task.calendar_id {
        lines.push(format!("• {}: `{cal}` ({})", l("Work Calendar"), day_type_label(task.calendar_day_type)));
    }
    lines.push(format!("• {}: {}", l("Target"), esc(&target_label)));
    if let Some(next) = task.next_run_at {
        lines.push(format!("• {}: `{}`", l("Next run"), format_local_timestamp(next, system.tz)));
        let preview = title_preview(engine, &task, next, settings, system);
        lines.push(format!("• {}: {}", l("Next title preview"), esc(&preview)));
    }
    let mode = if task.delivery_mode == DeliveryMode::LaunchAgent {
        task.agent.display_name().to_string()
    } else {
        l("Reminder Card Only")
    };
    lines.push(format!("• {}: {mode}", l("Mode")));
    if task.silent {
        lines.push(format!("• {}: {}", l("Silent"), l("Enabled")));
    }
    if !task.missed_alert {
        lines.push(format!("• {}: {}", l("Missed Alert"), l("Disabled")));
    }
    if let Some(pre) = &task.precondition {
        lines.push(format!(
            "• {}: {}",
            l("Precondition"),
            if pre.enabled { l("Enabled") } else { l("Disabled") }
        ));
    }
    card(format!("⏰ {}", l("Scheduled Task Created")), l("Active"), "green", lines.join("\n"))
}

fn update<H: ScheduleHost>(
    engine: &ScheduleEngine<H>,
    tokens: &[String],
    settings: &ScheduleSettings,
    ctx: &CommandContext,
    system: &NamedTimeZone,
) -> CommandReply {
    let parsed = match parse_schedule_update_command(tokens, system) {
        Ok(p) => p,
        Err(ScheduleCommandParseError::ShowUsage) => return usage_card(),
        Err(err) => return invalid_card(&err.to_string()),
    };
    let updated = match engine.update_task(&parsed.id_or_name, parsed.patch) {
        Ok(task) => task,
        Err(ScheduleError::TaskNotFound(query)) => return not_found_card(&query),
        Err(err) => return invalid_card(&err.to_string()),
    };
    let target_label = target_display_text(&updated.target, &settings.default_target, &ctx.discovered_chats, true);
    let mut lines = vec![
        format!("**{}** (`{}`)", esc(&updated.name), updated.short_id()),
        format!("• {}: `{}`", l("Schedule"), updated.trigger.display_summary(system)),
        format!("• {}: `{}`", l("Time Zone"), engine.runtime_time_zone_identifier(&updated)),
        format!("• {}: {}", l("Target"), esc(&target_label)),
    ];
    if let Some(next) = updated.next_run_at {
        lines.push(format!("• {}: `{}`", l("Next run"), format_local_timestamp(next, system.tz)));
        let preview = title_preview(engine, &updated, next, settings, system);
        lines.push(format!("• {}: {}", l("Next title preview"), esc(&preview)));
    }
    card(format!("✏️ {}", l("Schedule Updated")), l("Updated"), "green", lines.join("\n"))
}

#[cfg(test)]
mod tests {
    //! The `/schedule` cases of `FeishuScheduleSettingsAndCommandsTests`, `FeishuScheduleTests`,
    //! `FeishuScheduleRoutingTests`, `FeishuScheduleTimeZoneTests`, `FeishuScheduleMissedAlertTests`
    //! and `FeishuSchedulePreconditionSilentCleanupTests`, against the engine with a fake host.
    use super::*;
    use chrono::TimeZone;
    use fugue_conversations::i18n::{l_in, Language};
    use fugue_schedules::fake_host::FakeHost;
    use fugue_schedules::host::DispatchResult;
    use fugue_schedules::model::{PaneActivityProbeResult, ScheduleStats};
    use fugue_schedules::precondition::PreconditionResult;
    use fugue_schedules::store::ScheduleStore;
    use std::sync::Arc;

    fn toks(raw: &str) -> Vec<String> {
        tokenize_shell_style(raw)
    }

    fn sys() -> NamedTimeZone {
        NamedTimeZone::named("Asia/Shanghai").unwrap()
    }

    fn shanghai(y: i32, mo: u32, d: u32, h: u32, mi: u32) -> DateTime<Utc> {
        chrono_tz::Asia::Shanghai
            .with_ymd_and_hms(y, mo, d, h, mi, 0)
            .single()
            .unwrap()
            .with_timezone(&Utc)
    }

    fn engine(host: FakeHost) -> Arc<ScheduleEngine<FakeHost>> {
        ScheduleEngine::new(Arc::new(host), ScheduleStore::in_memory(), None, None)
    }

    fn owner_ctx() -> CommandContext {
        CommandContext {
            sender_open_id: "ou_owner".into(),
            chat_id: "p2p_chat".into(),
            chat_type: "p2p".into(),
            message_id: "om_1".into(),
            ..CommandContext::default()
        }
    }

    async fn run(engine: &ScheduleEngine<FakeHost>, args: &str) -> (String, String, String) {
        let replies = handle_schedule_command(engine, args, &owner_ctx()).await;
        assert_eq!(replies.len(), 1);
        match replies.into_iter().next().unwrap() {
            CommandReply::Card { title, tag_text, body, .. } => (title, tag_text, body),
            CommandReply::RawCard(v) => panic!("unexpected raw card {v}"),
        }
    }

    #[test]
    fn tokenize_shell_style_preserves_multiline_quotes_empty_tokens_and_escapes() {
        let multiline = "update my-task --prompt \"Line 1\nLine 2\nLine 3\" --model \"\" --title=''";
        assert_eq!(
            toks(multiline),
            vec!["update", "my-task", "--prompt", "Line 1\nLine 2\nLine 3", "--model", "", "--title="]
        );
        assert_eq!(
            toks("add --cron \"0 9 * * *\" \"First\r\nSecond\rThird\""),
            vec!["add", "--cron", "0 9 * * *", "First\nSecond\nThird"]
        );
        let bash = "update brief --precondition 'if [ -f /tmp/a ]; then\n  printf \"1\\n\"\nfi'";
        assert_eq!(
            toks(bash),
            vec!["update", "brief", "--precondition", "if [ -f /tmp/a ]; then\n  printf \"1\\n\"\nfi"]
        );
        let escaped = r#"update brief --name "Say \"Hi\" \\ ok" --precondition "printf '1\n'""#;
        assert_eq!(
            toks(escaped),
            vec!["update", "brief", "--name", r#"Say "Hi" \ ok"#, "--precondition", r#"printf '1\n'"#]
        );
    }

    #[test]
    fn parse_schedule_add_supports_all_new_flags_and_multiline_prompt() {
        let raw = "--cron \"30 8 * * 1-5\" --cal cn --day workday --agent claude --model claude-opus-4-6 --effort high --cwd ~/repo --name \"Morning Brief\" --target oc_sched_group_1 --title \"📋 {{name}} {{date}}\" --precondition 'test -f /tmp/flag && echo 1' --silent --tab-idle-close-hours 6 --prompt \"Step 1: check PRs\nStep 2: summarize blockers\"";
        let p = parse_schedule_add_command(&toks(raw), LauncherAgent::Codex, &sys()).unwrap();
        assert_eq!(p.name, "Morning Brief");
        assert_eq!(p.trigger, ScheduleTrigger::Cron { expression: "30 8 * * 1-5".into(), time_zone_id: None });
        assert_eq!(p.calendar_id.as_deref(), Some("cn"));
        assert_eq!(p.calendar_day_type, CalendarDayType::Workday);
        assert_eq!(p.agent, LauncherAgent::Claude);
        assert_eq!(p.agent_command, None);
        assert_eq!(p.model.as_deref(), Some("claude-opus-4-6"));
        assert_eq!(p.effort.as_deref(), Some("high"));
        assert_eq!(p.working_directory, "~/repo");
        assert_eq!(p.target, Some(ScheduleTarget::Group("oc_sched_group_1".into())));
        assert_eq!(p.title_template.as_deref(), Some("📋 {{name}} {{date}}"));
        assert_eq!(p.precondition, Some(SchedulePrecondition::new("test -f /tmp/flag && echo 1", true)));
        assert!(p.silent);
        assert_eq!(p.tab_idle_close_hours, Some(6.0));
        assert_eq!(p.prompt, "Step 1: check PRs\nStep 2: summarize blockers");
        assert_eq!(p.delivery_mode, DeliveryMode::LaunchAgent);
        // Without --agent the default agent is used.
        let d = parse_schedule_add_command(&toks("--every 30 hello"), LauncherAgent::Codex, &sys()).unwrap();
        assert_eq!(d.agent, LauncherAgent::Codex);
        assert_eq!(d.trigger, ScheduleTrigger::Interval { minutes: 30 });
    }

    #[test]
    fn parse_schedule_add_validation_errors_and_local_file_flag_rejection() {
        let bad = |args: &[&str]| {
            let tokens: Vec<String> = args.iter().map(|s| s.to_string()).collect();
            parse_schedule_add_command(&tokens, LauncherAgent::Claude, &sys()).is_err()
        };
        assert!(bad(&["--cron", "0 9 * * *", "--prompt-file", "/tmp/p.txt"]));
        assert!(bad(&["--cron", "0 9 * * *", "--precondition-file", "/tmp/p.sh", "hi"]));
        assert!(bad(&["--cron", "0 9 * * *", "--silent", "--no-silent", "hi"]));
        assert!(bad(&["--cron", "0 9 * * *", "--tab-idle-close-hours", "-1", "hi"]));
        assert!(bad(&["--cron", "0 9 * * *", "--precondition-enabled", "true", "hi"]));
        assert!(bad(&["--cron", "0 9 * * *", "--unknown-flag", "x", "hi"]));
        // No trigger at all shows the usage.
        assert_eq!(
            parse_schedule_add_command(&toks("just a prompt"), LauncherAgent::Claude, &sys()),
            Err(ScheduleCommandParseError::ShowUsage)
        );
    }

    #[test]
    fn parse_schedule_update_supports_all_cli_flags_clearing_and_multiline_prompt() {
        let raw = "\"Morning Brief\" --name \"Renamed Brief\" --every 45 --cal none --day restday --agent codex --model \"\" --effort=\"\" --cwd /tmp --mode notify --target dm --title \"\" --no-precondition --no-silent --tab-idle-close-hours default --prompt \"Line A\nLine B\"";
        let p = parse_schedule_update_command(&toks(raw), &sys()).unwrap();
        assert_eq!(p.id_or_name, "Morning Brief");
        let patch = &p.patch;
        assert_eq!(patch.name.as_deref(), Some("Renamed Brief"));
        assert_eq!(patch.trigger, Some(ScheduleTrigger::Interval { minutes: 45 }));
        assert_eq!(patch.calendar_id.as_deref(), Some("none"));
        assert_eq!(patch.calendar_day_type, Some(CalendarDayType::Restday));
        assert_eq!(patch.agent, Some(LauncherAgent::Codex));
        assert_eq!(patch.model.as_deref(), Some(""));
        assert_eq!(patch.effort.as_deref(), Some(""));
        assert_eq!(patch.working_directory.as_deref(), Some("/tmp"));
        assert_eq!(patch.delivery_mode, Some(DeliveryMode::NotifyOnly));
        assert_eq!(patch.target, Some(ScheduleTarget::Direct));
        assert_eq!(patch.title_template.as_deref(), Some(""));
        assert_eq!(patch.precondition, Some(PreconditionPatch::Clear));
        assert_eq!(patch.silent, Some(false));
        assert_eq!(patch.tab_idle_close_hours, Some(OptionalDoublePatch::Clear));
        assert_eq!(patch.prompt.as_deref(), Some("Line A\nLine B"));

        let toggle = parse_schedule_update_command(&toks("task-1 --precondition-enabled=false"), &sys()).unwrap();
        assert_eq!(toggle.patch.precondition, Some(PreconditionPatch::SetEnabled(false)));
        let set = parse_schedule_update_command(
            &toks("task-1 --precondition \"echo 1\" --precondition-enabled true --silent --tab-idle-close-hours 0"),
            &sys(),
        )
        .unwrap();
        assert_eq!(set.patch.precondition, Some(PreconditionPatch::Set { script: "echo 1".into(), enabled: Some(true) }));
        assert_eq!(set.patch.silent, Some(true));
        assert_eq!(set.patch.tab_idle_close_hours, Some(OptionalDoublePatch::Set(0.0)));
    }

    #[test]
    fn parse_schedule_update_rejects_file_flags_conflicts_and_empty_update() {
        let bad = |raw: &str| parse_schedule_update_command(&toks(raw), &sys()).is_err();
        assert!(bad("task-1 --prompt-file /tmp/a.md"));
        assert!(bad("task-1 --precondition-file /tmp/a.sh"));
        assert!(bad("task-1 --no-precondition --precondition \"echo 1\""));
        assert!(bad("task-1 --chat oc_123"));
        assert!(bad("task-1"));
        assert!(bad("task-1 extra --silent"));
    }

    #[test]
    fn feishu_slash_command_time_zone_rules() {
        let with_tz =
            parse_schedule_add_command(&toks(r#"--cron "0 9 * * *" --tz Asia/Singapore --name "Morning" "hello""#), LauncherAgent::Claude, &sys())
                .unwrap();
        assert_eq!(with_tz.trigger, ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Singapore".into()) });
        let without = parse_schedule_add_command(&toks(r#"--cron "0 9 * * *" "hello""#), LauncherAgent::Claude, &sys()).unwrap();
        assert_eq!(without.trigger, ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: None });
        assert!(parse_schedule_add_command(&toks("--cron \"0 9 * * *\" --tz Bad/Zone hello"), LauncherAgent::Claude, &sys()).is_err());
        assert!(parse_schedule_add_command(&toks("--every 30 --tz Asia/Singapore hello"), LauncherAgent::Claude, &sys()).is_err());

        let cron_only = parse_schedule_update_command(&toks("Morning --cron \"30 9 * * *\""), &sys()).unwrap();
        assert_eq!(cron_only.patch.trigger, Some(ScheduleTrigger::Cron { expression: "30 9 * * *".into(), time_zone_id: None }));
        assert!(cron_only.patch.time_zone_id.is_none());
        let tz_only = parse_schedule_update_command(&toks("Morning --tz Asia/Tokyo"), &sys()).unwrap();
        assert!(tz_only.patch.trigger.is_none());
        assert_eq!(tz_only.patch.time_zone_id.as_deref(), Some("Asia/Tokyo"));
        assert!(parse_schedule_update_command(&toks("Morning --tz GMT+8"), &sys()).is_err());
        assert!(parse_schedule_update_command(&toks("Morning --every 30 --tz Asia/Singapore"), &sys()).is_err());
    }

    #[test]
    fn slash_command_missed_alert_support() {
        let p = |raw: &str| parse_schedule_add_command(&toks(raw), LauncherAgent::Claude, &sys());
        assert!(p("--cron \"0 9 * * *\" \"Hello\"").unwrap().missed_alert);
        assert!(!p("--cron \"0 9 * * *\" --missed-alert false \"Hello\"").unwrap().missed_alert);
        assert!(p("--cron \"0 9 * * *\" --missed-alert=true \"Hello\"").unwrap().missed_alert);
        assert!(p("--cron \"0 9 * * *\" --missed-alert invalid \"Hello\"").is_err());
        let u = |raw: &str| parse_schedule_update_command(&toks(raw), &sys());
        assert_eq!(u("task-1 --missed-alert false").unwrap().patch.missed_alert, Some(false));
        assert_eq!(u("task-1 --missed-alert=true").unwrap().patch.missed_alert, Some(true));
        assert!(u("task-1 --missed-alert nope").is_err());
        assert!(schedule_usage_markdown().contains("--missed-alert"));
    }

    #[test]
    fn schedule_runs_formatting_shows_all_nine_outcomes() {
        let now = shanghaiish();
        let outcomes = [
            (RunOutcome::Dispatched, "已启动"),
            (RunOutcome::Completed, "已完成"),
            (RunOutcome::Failed, "失败"),
            (RunOutcome::TimedOut, "超时"),
            (RunOutcome::Interrupted, "中断"),
            (RunOutcome::SkippedCalendar, "日历跳过"),
            (RunOutcome::SkippedPrecondition, "前置条件跳过"),
            (RunOutcome::SkippedOverlap, "重叠跳过"),
            (RunOutcome::Missed, "错过"),
        ];
        let records: Vec<ScheduleRunRecord> = outcomes
            .iter()
            .enumerate()
            .map(|(i, (outcome, _))| {
                let mut r = ScheduleRunRecord::new(
                    "t1",
                    "Demo",
                    now + chrono::Duration::minutes(i as i64),
                    now + chrono::Duration::minutes(i as i64) + chrono::Duration::seconds(5),
                    if i % 2 == 0 { TriggerKind::Scheduled } else { TriggerKind::Manual },
                    *outcome,
                );
                r.run_number = Some(i as i64 + 1);
                r.detail = format!("detail-{i}");
                r
            })
            .collect();
        let markdown = format_schedule_runs_markdown(&records, &sys());
        for (outcome, chinese) in outcomes {
            assert!(markdown.contains(&outcome_label(outcome)), "{markdown}");
            // The Chinese labels the Swift test expected are the app's translations.
            assert!(l_in(Language::SimplifiedChinese, &l_in(Language::English, match outcome {
                RunOutcome::Dispatched => "Started",
                RunOutcome::Completed => "Completed",
                RunOutcome::Failed => "Run Failed",
                RunOutcome::TimedOut => "Timed Out",
                RunOutcome::Interrupted => "Interrupted",
                RunOutcome::SkippedCalendar => "Skipped (Calendar)",
                RunOutcome::SkippedPrecondition => "Skipped (Precondition)",
                RunOutcome::SkippedOverlap => "Skipped (Overlap)",
                RunOutcome::Missed => "Missed",
            })).contains(chinese));
        }
        assert!(markdown.contains(&trigger_kind_label(TriggerKind::Scheduled)));
        assert!(markdown.contains(&trigger_kind_label(TriggerKind::Manual)));
        assert!(markdown.contains("#9"));
        assert!(markdown.contains("2026-12-01 09:00"), "times in the system zone: {markdown}");
    }

    fn shanghaiish() -> DateTime<Utc> {
        shanghai(2026, 12, 1, 9, 0)
    }

    #[test]
    fn schedule_show_truncates_long_prompt_at_1500_chars_and_list_includes_target_and_ledger() {
        let long_prompt = "A".repeat(1620);
        let mut task = ScheduledTask::new(
            "abcd1234-5678-90ab-cdef-1234567890ab",
            "Daily Digest",
            ScheduleTrigger::Cron { expression: "0 9 * * 1-5".into(), time_zone_id: Some("Asia/Shanghai".into()) },
            long_prompt.clone(),
        );
        task.calendar_id = Some("cn".into());
        task.agent = LauncherAgent::Claude;
        task.model = Some("claude-opus-4-6".into());
        task.effort = Some("high".into());
        task.working_directory = "~/proj".into();
        task.target = ScheduleTarget::Group("oc_daily_digest_group".into());
        task.title_template = Some("📌 {{name}} {{date}}".into());
        task.precondition = Some(SchedulePrecondition::new("echo 1", true));
        task.silent = true;
        task.tab_idle_close_hours = Some(8.0);
        task.next_run_at = Some(shanghai(2026, 12, 2, 9, 0));
        task.stats = ScheduleStats { dispatched: 12, completed: 11, skipped: 3, failed: 1, missed: 0, consecutive_failures: 2, ..Default::default() };
        let chats = vec![DiscoveredChat { id: "oc_daily_digest_group".into(), name: "晨报专用群".into() }];
        let settings = ScheduleSettings::default();
        let status = ScheduleTaskCalendarStatus {
            calendar_id: "cn".into(),
            is_expired: false,
            coverage_end: Some("2027-12-31".into()),
            reason: None,
            summary: None,
        };
        let show = format_schedule_show_markdown(
            &task,
            &settings,
            &chats,
            &ShowDetails {
                next_run_at: task.next_run_at,
                next_title_preview: Some("📌 Daily Digest 2026-12-02"),
                calendar_status: Some(&status),
                calendar_check: None,
            },
            &sys(),
        );
        let ledger = ledger_summary_text(&task.stats);
        assert!(show.contains("Daily Digest"));
        assert!(show.contains("晨报专用群"));
        assert!(show.contains("claude-opus-4-6"));
        assert!(show.contains("📌 Daily Digest 2026-12-02"));
        assert!(show.contains(&ledger));
        assert!(show.contains(&consecutive_failures_text(2).unwrap()));
        assert!(show.contains("1500"));
        assert!(show.contains("1620"));
        assert!(!show.contains(&long_prompt));
        // The app's Chinese wording of the ledger.
        assert_eq!(
            fugue_conversations::i18n::lf_in(
                Language::SimplifiedChinese,
                "Runs %d · Done %d · Skipped %d · Failed %d · Missed %d",
                &[12.into(), 11.into(), 3.into(), 1.into(), 0.into()]
            ),
            "执行 12 · 完成 11 · 跳过 3 · 失败 1 · 错过 0"
        );

        let list = format_schedule_list_markdown(&[task], &settings, &chats, &sys(), |_| None);
        assert!(list.contains("晨报专用群"));
        assert!(list.contains(&ledger));
        assert!(list.contains(&consecutive_failures_text(2).unwrap()));
        assert!(schedule_usage_markdown().contains("/schedule update"));
        assert!(schedule_usage_markdown().contains("/schedule show"));
    }

    #[test]
    fn display_helpers() {
        assert_eq!(abbreviate_chat_id("oc_0123456789abcdefXYZ"), "oc_0123456…fXYZ");
        assert_eq!(abbreviate_chat_id("oc_short"), "oc_short");
        assert_eq!(markdown_code_fence("a ```` b"), "`````");
        assert_eq!(markdown_code_fence("plain"), "```");
        assert_eq!(truncated_prompt_for_card("héllo", 2), ("hé".to_string(), true, 5));
        let inherit = target_display_text(&ScheduleTarget::Inherit, &ScheduleTarget::Direct, &[], true);
        assert_eq!(inherit, fugue_conversations::lf!("Inherit Default (%@)", l("Direct Message")));
    }

    #[tokio::test]
    async fn slash_schedule_lifecycle() {
        let host = FakeHost::new(shanghai(2026, 12, 1, 8, 0));
        let dispatched = Arc::new(parking_lot::Mutex::new(Vec::new()));
        let seen = Arc::clone(&dispatched);
        *host.dispatch.lock() = Box::new(move |req: fugue_schedules::host::DispatchRequest| {
            seen.lock().push(req.task.prompt.clone());
            DispatchResult { outcome: RunOutcome::Completed, message_id: Some("om_card".into()), pane_id: None, detail: "sent".into() }
        });
        let engine = engine(host);

        let (title, _, _) = run(&engine, "add --cron \"0 9 * * 1-5\" --cal cn --name \"晨间简报\" --notify 整理今日重点").await;
        assert!(title.contains(&l("Scheduled Task Created")), "{title}");
        let created = engine.tasks()[0].clone();
        assert_eq!(created.name, "晨间简报");
        assert_eq!(created.calendar_id.as_deref(), Some("cn"));
        assert_eq!(created.delivery_mode, DeliveryMode::NotifyOnly);

        let (_, tag, body) = run(&engine, &format!("run {}", created.short_id())).await;
        assert_eq!(tag, outcome_label(RunOutcome::Completed));
        assert!(body.contains("晨间简报"));
        assert_eq!(dispatched.lock().clone(), vec!["整理今日重点".to_string()]);

        let (_, tag, _) = run(&engine, &format!("pause {}", created.short_id())).await;
        assert_eq!(tag, l("Paused"));
        assert_eq!(engine.tasks()[0].state, TaskState::Paused);
        let (_, tag, body) = run(&engine, &format!("resume {}", created.short_id())).await;
        assert_eq!(tag, l("Active"));
        assert!(body.contains(&l("Next run")));
        assert_eq!(engine.tasks()[0].state, TaskState::Active);

        let (_, tag, body) = run(&engine, "runs").await;
        assert_eq!(tag, "1");
        assert!(body.contains("晨间简报"));

        let (_, tag, _) = run(&engine, &format!("delete {}", created.short_id())).await;
        assert_eq!(tag, l("Deleted"));
        assert!(engine.tasks().is_empty());

        let (_, tag, body) = run(&engine, "pause nothing-like-it").await;
        assert_eq!(tag, l("Not Found"));
        assert!(body.contains("nothing-like-it"));
        let (_, tag, _) = run(&engine, "bogus").await;
        assert_eq!(tag, l("Usage"));
        let (_, tag, _) = run(&engine, "").await;
        assert_eq!(tag, "0/0");
    }

    #[tokio::test]
    async fn slash_commands_set_show_and_clear_the_agent_command() {
        let engine = engine(FakeHost::new(shanghai(2026, 12, 1, 8, 0)));
        run(&engine, "add --every 60 --name Own --agent claude --agent-command \"claude-work --profile team\" hi").await;
        assert_eq!(engine.tasks()[0].agent_command.as_deref(), Some("claude-work --profile team"));
        assert_eq!(engine.tasks()[0].prompt, "hi");
        let (_, _, body) = run(&engine, "show Own").await;
        assert!(body.contains(&format!("• {}: `claude-work --profile team`", l("Agent Command"))), "{body}");

        // What cannot take the agent's options is refused with the reason, and changes nothing.
        let (_, _, body) = run(&engine, "update Own --agent-command \"claude-work; true\"").await;
        assert!(body.contains(&fugue_conversations::agent_command::AgentCommandError::NotOneCommand.to_string()), "{body}");
        let (_, _, body) = run(&engine, "add --every 60 --agent-command \"claude-work\nrm x\" hi").await;
        assert!(body.contains(&fugue_conversations::agent_command::AgentCommandError::ControlCharacters.to_string()), "{body}");
        assert_eq!(engine.tasks().len(), 1);
        assert_eq!(engine.tasks()[0].agent_command.as_deref(), Some("claude-work --profile team"));

        run(&engine, "update Own --agent-command \"\"").await;
        assert_eq!(engine.tasks()[0].agent_command, None);
        let (_, _, body) = run(&engine, "show Own").await;
        assert!(!body.contains(&l("Agent Command")), "nothing of it without one: {body}");
        assert!(schedule_usage_markdown().contains("--agent-command"));
    }

    #[tokio::test]
    async fn slash_add_update_show_and_runs_end_to_end() {
        let engine = engine(FakeHost::new(shanghai(2026, 12, 1, 8, 0)));
        let add = "add --cron \"0 9 * * 1-5\" --cal cn --name \"Standup\" --target oc_sched_only --title \"☀️ {{name}} {{date}}\" --precondition \"echo 1\" --silent --tab-idle-close-hours 4 \"Line 1\nLine 2\"";
        let (_, _, body) = run(&engine, add).await;
        assert!(body.contains(&l("Next title preview")), "{body}");
        let created = engine.tasks()[0].clone();
        assert_eq!(created.name, "Standup");
        assert_eq!(created.target, ScheduleTarget::Group("oc_sched_only".into()));
        assert_eq!(created.title_template.as_deref(), Some("☀️ {{name}} {{date}}"));
        assert_eq!(created.precondition, Some(SchedulePrecondition::new("echo 1", true)));
        assert!(created.silent);
        assert_eq!(created.tab_idle_close_hours, Some(4.0));
        assert_eq!(created.prompt, "Line 1\nLine 2");

        let update = format!(
            "update {} --name \"Standup v2\" --target dm --title \"\" --no-silent --precondition-enabled false --tab-idle-close-hours default --prompt \"Updated 1\nUpdated 2\"",
            created.short_id()
        );
        let (title, _, _) = run(&engine, &update).await;
        assert!(title.contains(&l("Schedule Updated")), "{title}");
        let updated = engine.tasks()[0].clone();
        assert_eq!(updated.id, created.id);
        assert_eq!(updated.name, "Standup v2");
        assert_eq!(updated.target, ScheduleTarget::Direct);
        assert!(updated.title_template.is_none());
        assert!(!updated.silent);
        assert_eq!(updated.precondition, Some(SchedulePrecondition::new("echo 1", false)));
        assert!(updated.tab_idle_close_hours.is_none());
        assert_eq!(updated.prompt, "Updated 1\nUpdated 2");

        let (title, _, body) = run(&engine, &format!("show {}", created.short_id())).await;
        assert!(title.contains(&l("Scheduled Task Details")));
        assert!(body.contains("Standup v2"));
        assert!(body.contains("Updated 1"));
        assert!(body.contains("Updated 2"));
        assert!(body.contains(&l("Next title preview")));

        let (_, tag, _) = run(&engine, "update nothing-like-it --name x").await;
        assert_eq!(tag, l("Not Found"));
        let (_, tag, body) = run(&engine, "add --cron \"bad cron\" hello").await;
        assert_eq!(tag, l("Error"), "{body}");
    }

    #[tokio::test]
    async fn slash_schedule_add_in_group_defaults_to_inherit_and_allows_explicit_target() {
        let host = FakeHost::new(shanghai(2026, 12, 1, 8, 0));
        *host.group_validator.lock() = Box::new(|chat: String| {
            (chat == "oc_session_group").then(|| fugue_schedules::routing::session_bound_group_rejection_message(&chat))
        });
        let engine = engine(host);
        let ctx = CommandContext { chat_id: "oc_session_group".into(), chat_type: "group".into(), ..owner_ctx() };
        handle_schedule_command(&engine, "add --cron \"0 9 * * *\" --name \"FromGroup\" --notify hello", &ctx).await;
        assert_eq!(engine.find_task("FromGroup").unwrap().target, ScheduleTarget::Inherit);
        handle_schedule_command(&engine, "add --cron \"0 10 * * *\" --name \"ExplicitGroup\" --target oc_sched_explicit --notify hello", &ctx).await;
        assert_eq!(
            engine.find_task("ExplicitGroup").unwrap().target,
            ScheduleTarget::Group("oc_sched_explicit".into())
        );
        let replies = handle_schedule_command(&engine, "add --cron \"0 11 * * *\" --name \"BadTarget\" --target oc_session_group --notify hello", &ctx).await;
        assert!(engine.find_task("BadTarget").is_none());
        assert!(matches!(&replies[0], CommandReply::Card { tag_text, .. } if *tag_text == l("Error")));
    }

    #[tokio::test]
    async fn slash_time_zone_updates_keep_the_cron_zone() {
        let host = FakeHost::new(Utc.with_ymd_and_hms(2026, 12, 1, 0, 30, 0).unwrap());
        host.set_system("America/Los_Angeles");
        host.edit_settings(|s| s.default_time_zone = Some("Asia/Singapore".into()));
        let engine = engine(host);
        run(&engine, r#"add --cron "0 9 * * *" --name "SG Slash" "brief""#).await;
        assert_eq!(
            engine.tasks()[0].trigger,
            ScheduleTrigger::Cron { expression: "0 9 * * *".into(), time_zone_id: Some("Asia/Singapore".into()) }
        );
        engine.host().edit_settings(|s| s.default_time_zone = None);
        run(&engine, r#"update "SG Slash" --cron "45 9 * * *""#).await;
        assert_eq!(
            engine.tasks()[0].trigger,
            ScheduleTrigger::Cron { expression: "45 9 * * *".into(), time_zone_id: Some("Asia/Singapore".into()) }
        );
        let (_, _, body) = run(&engine, r#"update "SG Slash" --tz Asia/Tokyo"#).await;
        assert_eq!(
            engine.tasks()[0].trigger,
            ScheduleTrigger::Cron { expression: "45 9 * * *".into(), time_zone_id: Some("Asia/Tokyo".into()) }
        );
        assert!(body.contains("Asia/Tokyo"));
        let (_, _, list) = run(&engine, "list").await;
        assert!(list.contains("🌐 `Asia/Tokyo`"), "{list}");
    }

    #[tokio::test]
    async fn slash_run_skip_precondition_flag() {
        let host = FakeHost::new(shanghai(2026, 12, 1, 8, 0));
        *host.precondition.lock() = Some(Box::new(|_| PreconditionResult::Skip { detail: "nothing to do".into() }));
        *host.probe.lock() = Box::new(|_| PaneActivityProbeResult::AwaitingAgent);
        let engine = engine(host);
        run(&engine, "add --every 60 --name Pre --precondition \"exit 1\" --notify hi").await;
        let (_, tag, _) = run(&engine, "run Pre").await;
        assert_eq!(tag, outcome_label(RunOutcome::SkippedPrecondition));
        let (_, tag, _) = run(&engine, "run Pre --skip-precondition").await;
        assert_ne!(tag, outcome_label(RunOutcome::SkippedPrecondition));
    }

    #[tokio::test]
    async fn slash_calendars_lists_the_builtin_china_calendar() {
        let engine = engine(FakeHost::new(shanghai(2026, 12, 1, 8, 0)));
        let (title, _, body) = run(&engine, "calendars 2026-10-01").await;
        assert!(title.contains(&l("Work Calendars")));
        assert!(body.contains("cn"), "{body}");
        assert!(body.contains("2026-10-01"), "the check date's status: {body}");
    }
}
