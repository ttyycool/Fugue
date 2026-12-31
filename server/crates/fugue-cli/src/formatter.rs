//! `ControlCLIFormatter`: the human-readable output of each command.

use crate::failure::{as_bool, as_int, describe, str_at};
use serde_json::{Map, Value};

fn s<'a>(v: &'a Value, k: &str) -> &'a str {
    str_at(v, k).unwrap_or("")
}

fn non_empty<'a>(v: &'a Value, k: &str) -> Option<&'a str> {
    str_at(v, k).filter(|x| !x.is_empty())
}

/// `String.padding(toLength:withPad:" ")`: pads or cuts to exactly `n` characters.
pub fn pad(text: &str, n: usize) -> String {
    let count = text.chars().count();
    if count >= n {
        text.chars().take(n).collect()
    } else {
        format!("{text}{}", " ".repeat(n - count))
    }
}

pub fn format_version(value: &Value, fallback_version: &str, fallback_build: &str) -> String {
    let v = str_at(value, "version").unwrap_or(fallback_version);
    let b = str_at(value, "build").unwrap_or(fallback_build);
    format!("Fugue {v} ({b})")
}

pub fn format_capture(text: &str, trim: bool) -> String {
    if !trim {
        return text.to_string();
    }
    let mut lines: Vec<&str> = text.split('\n').collect();
    while lines.last().is_some_and(|l| l.trim_matches(|c: char| c == ' ' || c == '\t').is_empty()) {
        lines.pop();
    }
    lines.join("\n") + "\n"
}

pub fn format_actions(actions: &[Value]) -> Vec<String> {
    actions
        .iter()
        .map(|row| {
            let mut parts = vec![s(row, "name").to_string(), format!("[{}]", s(row, "origin")), s(row, "title").to_string()];
            let shortcut = s(row, "shortcut");
            if !shortcut.is_empty() {
                parts.push(shortcut.to_string());
            }
            parts.join("  ")
        })
        .collect()
}

pub fn format_listing(records: &[Value]) -> Vec<String> {
    records
        .iter()
        .map(|r| {
            ["session_id", "window_id", "block_id", "label", "title"]
                .iter()
                .filter_map(|k| str_at(r, k))
                .collect::<Vec<_>>()
                .join("  ")
        })
        .collect()
}

pub fn format_api_list(quiet: bool) -> Vec<String> {
    let mut lines = Vec::new();
    for m in crate::catalog::METHODS {
        lines.push(if quiet { m.name.to_string() } else { format!("{}{}", pad(m.name, 32), m.summary) });
    }
    if !quiet {
        lines.push(String::new());
    }
    for m in crate::catalog::BLOCK_METHODS {
        let name = format!("{}.{}", crate::request::TERMINAL_CREATOR, m.name);
        lines.push(if quiet { name } else { format!("{}{}", pad(&name, 44), m.summary) });
    }
    lines
}

pub fn format_api_describe(name: &str, summary: &str, args: &[(String, String)]) -> String {
    let mut lines = vec![format!("{name}\n\n{summary}")];
    if !args.is_empty() {
        lines.push("\nArguments:".into());
        for (arg, text) in args {
            lines.push(format!("  {}{}", pad(arg, 18), text));
        }
    }
    lines.join("\n")
}

/// `value[k] as? [[String: Any]]`: only when every element is an object.
pub fn object_array<'a>(v: &'a Value, k: &str) -> Option<Vec<&'a Value>> {
    let items = v.get(k)?.as_array()?;
    items.iter().all(Value::is_object).then(|| items.iter().collect())
}

pub fn format_keymap(value: &Value) -> Vec<String> {
    let mut lines = Vec::new();
    for binding in object_array(value, "bindings").unwrap_or_default() {
        let keys: Vec<&str> = match binding.get("keys").and_then(Value::as_array) {
            Some(a) if a.iter().all(Value::is_string) => a.iter().filter_map(Value::as_str).collect(),
            _ => vec![],
        };
        let keys = keys.join(" ");
        let width = keys.chars().count().max(18);
        lines.push([pad(&keys, width), s(binding, "action").to_string(), s(binding, "title").to_string()].join("  "));
    }
    lines.extend(format_diagnostics(&object_array(value, "diagnostics").unwrap_or_default()));
    lines
}

pub fn format_config_reload(value: &Value) -> Vec<String> {
    let generation = value.get("generation").map(describe).unwrap_or_else(|| "0".into());
    let mut lines = vec![format!("Reloaded {} (generation {generation})", s(value, "path"))];
    if let Some(error) = str_at(value, "error") {
        lines.push(format!("error: {error}"));
    }
    lines.extend(format_diagnostics(&object_array(value, "diagnostics").unwrap_or_default()));
    lines
}

pub fn format_diagnostics(diagnostics: &[&Value]) -> Vec<String> {
    diagnostics
        .iter()
        .map(|d| format!("{}: {}: {}", s(d, "severity"), s(d, "source"), s(d, "message")))
        .collect()
}

fn short(id: Option<&Value>) -> String {
    match id.and_then(Value::as_str) {
        Some(s) => {
            let chars: Vec<char> = s.chars().collect();
            let tail: String = chars[chars.len().saturating_sub(6)..].iter().collect();
            format!("…{tail}")
        }
        None => String::new(),
    }
}

fn compact(value: Option<&Value>) -> String {
    match value {
        Some(v) => crate::json::to_string(v, false, crate::json::Style::Serialization),
        None => "{}".into(),
    }
}

pub fn format_event(event: &Value) -> String {
    let ty = str_at(event, "type").unwrap_or("?");
    let empty = Value::Object(Map::new());
    let payload = event.get("payload").filter(|p| p.is_object()).unwrap_or(&empty);
    let inner = payload.get("event").filter(|e| e.is_object());
    if ty != "session_event" || inner.is_none() {
        let id = payload
            .get("session_id")
            .or_else(|| payload.get("session").filter(|s| s.is_object()).and_then(|s| s.get("session_id")));
        return format!("{}  {}  {}", pad(ty, 22), short(id), compact(Some(payload)));
    }
    let inner = inner.unwrap();
    let inner_type = str_at(inner, "type").unwrap_or("?");
    let inner_payload = inner.get("payload").filter(|p| p.is_object()).unwrap_or(&empty);
    if inner_type == "block_event" {
        return format!(
            "{}  {}  {}.{} {}",
            pad("block_event", 22),
            short(inner_payload.get("block_id")),
            s(inner_payload, "creator_name"),
            s(inner_payload, "name"),
            compact(inner_payload.get("payload"))
        );
    }
    let subject = inner_payload
        .get("block_id")
        .or_else(|| inner_payload.get("window_id"))
        .or_else(|| payload.get("session_id"));
    let mut details = inner_payload.as_object().cloned().unwrap_or_default();
    details.remove("block_id");
    details.remove("window_id");
    let text = if details.len() == 1 && details.contains_key("revision") {
        format!("revision {}", describe(&details["revision"]))
    } else if details.is_empty() {
        format!("session {}", short(payload.get("session_id")))
    } else {
        compact(Some(&Value::Object(details)))
    };
    format!("{}  {}  {}", pad(inner_type, 22), short(subject), text)
}

pub fn format_web(value: &Value, subcommand: &str) -> String {
    match subcommand.to_lowercase().as_str() {
        "qr" => {
            let qr = s(value, "qr");
            let url = s(value, "url");
            if !qr.is_empty() && !url.is_empty() {
                format!("{qr}\n\n{url}")
            } else {
                url.to_string()
            }
        }
        "status" | "on" | "off" => {
            let enabled = value.get("enabled").and_then(as_bool).unwrap_or(false);
            let mut lines = vec![format!("Web Shell: {}", if enabled { "enabled" } else { "disabled" })];
            if let Some(url) = non_empty(value, "url") {
                lines.push(format!("URL: {url}"));
            }
            if let Some(relay) = non_empty(value, "relay_state") {
                lines.push(format!("Relay: {relay}"));
            }
            if let Some(count) = value.get("active_sessions").and_then(as_int) {
                lines.push(format!("Active sessions: {count}"));
            }
            lines.join("\n")
        }
        _ => s(value, "url").to_string(),
    }
}

pub fn format_feishu_auth(value: &Value, auth_action: &str) -> String {
    match auth_action.to_lowercase().as_str() {
        "token" => s(value, "access_token").to_string(),
        "status" => {
            let authorized = value.get("authorized").and_then(as_bool).unwrap_or(false);
            let mut lines = vec![format!("Feishu User OAuth: {}", if authorized { "authorized" } else { "not authorized" })];
            if let Some(account) = value.get("account").filter(|a| a.is_object()) {
                let name = s(account, "user_name");
                let open_id = s(account, "open_id");
                let who = if name.is_empty() { open_id.to_string() } else { format!("{name} ({open_id})") };
                if !who.is_empty() {
                    lines.push(format!("Account: {who}"));
                }
                if let Some(count) = account.get("granted_scopes_count").and_then(as_int) {
                    lines.push(format!("Scopes: {count}"));
                }
                if let Some(exp) = non_empty(account, "expires_at") {
                    lines.push(format!("Access expires: {exp}"));
                }
                if let Some(rexp) = non_empty(account, "refresh_expires_at") {
                    lines.push(format!("Refresh expires: {rexp}"));
                }
            }
            if let Some(uri) = non_empty(value, "redirect_uri") {
                lines.push(format!("Redirect URI: {uri}"));
            }
            if let Some(keepalive) = value.get("keepalive_enabled").and_then(as_bool) {
                lines.push(format!("Keepalive: {}", if keepalive { "enabled" } else { "disabled" }));
            }
            lines.join("\n")
        }
        "login" | "request" => {
            let status = s(value, "status");
            if status == "reused" || status == "refreshed" {
                let account = value.get("account").filter(|a| a.is_object());
                let who = account
                    .and_then(|a| str_at(a, "user_name").or_else(|| str_at(a, "open_id")))
                    .unwrap_or("user");
                return format!("Feishu User OAuth {status} for {who} (no re-authorization needed).");
            }
            let mut lines = vec!["Open this URL to authorize Feishu User OAuth:".to_string()];
            if let Some(url) = non_empty(value, "auth_url") {
                lines.push(url.to_string());
            }
            if let Some(uri) = non_empty(value, "redirect_uri") {
                lines.push(format!("Redirect URI: {uri}"));
            }
            lines.join("\n")
        }
        "refresh" => {
            let exp = value.get("account").filter(|a| a.is_object()).map(|a| s(a, "expires_at")).unwrap_or("");
            if exp.is_empty() {
                "Refreshed Feishu User OAuth token.".into()
            } else {
                format!("Refreshed Feishu User OAuth token (expires {exp}).")
            }
        }
        "revoke" => {
            if value.get("revoked").and_then(as_bool).unwrap_or(false) {
                "Revoked stored Feishu User OAuth token.".into()
            } else {
                "No stored Feishu User OAuth token found.".into()
            }
        }
        "callback" => str_at(value, "message").unwrap_or("Authorization completed.").to_string(),
        _ => String::new(),
    }
}

fn num_int(v: &Value, k: &str) -> i64 {
    v.get(k)
        .and_then(|x| match x {
            Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|f| f as i64)),
            Value::Bool(b) => Some(*b as i64),
            _ => None,
        })
        .unwrap_or(0)
}

fn num_f64(v: &Value, k: &str) -> Option<f64> {
    match v.get(k)? {
        Value::Number(n) => n.as_f64(),
        Value::Bool(b) => Some(*b as i64 as f64),
        _ => None,
    }
}

fn format_schedule_hours(hours: f64) -> String {
    if hours == 0.0 {
        return "0 (disabled)".into();
    }
    if hours.round() == hours {
        return format!("{}", hours as i64);
    }
    crate::json::format_shortest(hours)
}

fn display_target(raw: &str) -> &str {
    if raw == "direct" {
        "dm"
    } else {
        raw
    }
}

/// The summary of `fugue feishu route`: where the terminal's topics open and whether its live
/// topic is there yet.
pub fn format_feishu_route(value: &Value) -> String {
    let state = str_at(value, "state").unwrap_or("unrouted");
    let chat_id = s(value, "chat_id");
    let chat_name = s(value, "chat_name");
    let group = if chat_name.is_empty() || chat_name == chat_id { chat_id.to_string() } else { format!("{chat_name} ({chat_id})") };
    let mut lines = Vec::new();
    match state {
        "bound" => lines.push(format!("Routed to {group}; live topic {}", s(value, "root_message_id"))),
        "pending" => lines.push(format!("Routed to {group}; the topic opens when an agent runs in this terminal")),
        _ => match (value.get("cleared").and_then(as_bool), str_at(value, "previous_chat_id")) {
            (Some(true), Some(previous)) => lines.push(format!("No longer routed to {previous}; new topics follow the default target")),
            _ => lines.push("Not routed; new topics follow the default target".to_string()),
        },
    }
    if let Some(previous_root) = non_empty(value, "previous_root_message_id") {
        let previous_chat = str_at(value, "previous_chat_id").map(|c| format!(" in {c}")).unwrap_or_default();
        lines.push(format!("Previous topic {previous_root}{previous_chat} stays, with a note"));
    }
    if let Some(warning) = non_empty(value, "warning") {
        lines.push(format!("Warning: {warning}"));
    }
    lines.join("\n")
}

pub fn format_feishu(value: &Value, subcommand: &str) -> String {
    if subcommand == "trigger_reply" {
        return format!("{} {}", s(value, "status"), s(value, "message_id")).trim().to_string();
    }
    if subcommand == "user_send" {
        if let Some(url) = non_empty(value, "auth_url") {
            return format!("Authorize personal sending in your browser:\n{url}");
        }
        if let Some(rows) = value["targets"].as_array() {
            return rows.iter().map(|row| format!("{}\t{}\t{}", s(row,"kind"),s(row,"id"),s(row,"display_name")))
                .collect::<Vec<_>>().join("\n");
        }
        if let Some(rows) = value["tickets"].as_array() {
            return if rows.is_empty() {
                "No personal send requests.".into()
            } else {
                rows.iter().map(|v| format_feishu(v, "user_send")).collect::<Vec<_>>().join("\n")
            };
        }
        let status = s(value, "status");
        let hint = match status {
            "pending_confirmation" => "Confirm in your Feishu bot DM.",
            "unknown" if value["retryable"] == false => "Check the destination. This provider cannot safely retry.",
            "qr_required" if value["dm_card_sent"] == true => "Scan the QR code in your bot DM.",
            "qr_required" => "Run in a terminal or use --dm to scan the sign-in QR code.",
            "completed" => s(&value["account"], "display_name"),
            "unknown" => "Check the destination. Only retry on the original card.",
            "timeout" => "Still pending. Check status before sending again.",
            "dry_run" | "auth_status" => return serde_json::to_string_pretty(value).unwrap_or_default(),
            _ => s(value, "detail"),
        };
        return [status, s(value, "ticket_id"), s(value, "message_id"), hint]
            .into_iter()
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" · ");
    }
    match subcommand.to_lowercase().as_str() {
        "status" => {
            let enabled = value.get("enabled").and_then(as_bool).unwrap_or(false);
            let conn = str_at(value, "connection_state").unwrap_or("disconnected");
            let mut lines = vec![format!("Feishu: {}", if enabled { conn } else { "disabled" })];
            if let Some(bot) = non_empty(value, "bot_name") {
                lines.push(format!("Bot: {bot}"));
            }
            if let Some(target) = non_empty(value, "target_id") {
                let kind = s(value, "target_type");
                lines.push(format!("Target: {target}{}", if kind.is_empty() { String::new() } else { format!(" ({kind})") }));
            }
            if let Some(count) = value.get("bound_topics_count").and_then(as_int) {
                lines.push(format!("Bound topics: {count}"));
            }
            if let Some(topic) = value.get("current_pane_topic").filter(|t| t.is_object()) {
                if let Some(root) = non_empty(topic, "root_message_id") {
                    let layout = str_at(topic, "layout").unwrap_or("topic");
                    let chat = s(topic, "chat_id");
                    let suffix = if chat.is_empty() { String::new() } else { format!(" in {chat}") };
                    lines.push(format!("Current pane: {layout} {root}{suffix}"));
                }
            }
            lines.join("\n")
        }
        "chats" => {
            let chats = object_array(value, "chats").unwrap_or_default();
            if chats.is_empty() {
                return "No Feishu group chats discovered.".into();
            }
            chats
                .iter()
                .map(|row| {
                    let id = s(row, "chat_id");
                    let name = s(row, "name");
                    if name.is_empty() { id.to_string() } else { format!("{id}  {name}") }
                })
                .collect::<Vec<_>>()
                .join("\n")
        }
        "send" => {
            let ids: Vec<&str> = match value.get("message_ids").and_then(Value::as_array) {
                Some(a) if a.iter().all(Value::is_string) => a.iter().filter_map(Value::as_str).collect(),
                _ => vec![],
            };
            let delivery = str_at(value, "delivery").unwrap_or("sent");
            let target = str_at(value, "receive_id").or_else(|| str_at(value, "reply_to")).unwrap_or("");
            let suffix = if target.is_empty() { String::new() } else { format!(" -> {target}") };
            if ids.len() <= 1 {
                let id = ids.first().copied().or_else(|| str_at(value, "message_id")).unwrap_or("");
                return format!("Sent ({delivery}{suffix}){}", if id.is_empty() { String::new() } else { format!(": {id}") });
            }
            format!("Sent {} messages ({delivery}{suffix}): {}", ids.len(), ids.join(", "))
        }
        "title" => {
            let title = s(value, "title");
            let root = s(value, "root_message_id");
            if !root.is_empty() {
                format!("Updated topic title ({root}): {title}")
            } else {
                format!("Updated topic title: {title}")
            }
        }
        "route" => format_feishu_route(value),
        "schedule.list" => {
            let tasks = object_array(value, "tasks").unwrap_or_default();
            if tasks.is_empty() {
                return "No scheduled tasks.".into();
            }
            tasks
                .iter()
                .map(|task| {
                    let id: String = s(task, "id").chars().take(8).collect();
                    let tz = non_empty(task, "time_zone").map(|t| format!("  tz:{t}")).unwrap_or_default();
                    let expired = task.get("calendar_expired").and_then(as_bool) == Some(true);
                    let cal = match non_empty(task, "calendar") {
                        Some(c) if expired => format!("  cal:{c}  [calendar expired]"),
                        Some(c) => format!("  cal:{c}"),
                        None => String::new(),
                    };
                    let target = non_empty(task, "target").map(|t| format!("  target:{}", display_target(t))).unwrap_or_default();
                    let silent = if task.get("silent").and_then(as_bool) == Some(true) { "  [silent]" } else { "" };
                    let last = non_empty(task, "last_run_outcome").map(|o| format!("  last:{o}")).unwrap_or_default();
                    let stats = match task.get("stats").filter(|s| s.is_object()) {
                        Some(st) => {
                            let mut parts = vec![
                                format!("dispatched={}", num_int(st, "dispatched")),
                                format!("completed={}", num_int(st, "completed")),
                                format!("failed={}", num_int(st, "failed")),
                                format!("skipped={}", num_int(st, "skipped")),
                                format!("missed={}", num_int(st, "missed")),
                            ];
                            let streak = num_int(st, "consecutive_failures");
                            if streak > 0 {
                                parts.push(format!("consecutive_failures={streak}"));
                            }
                            format!("  stats:{}", parts.join(","))
                        }
                        None => String::new(),
                    };
                    let next = str_at(task, "next_run_at").map(|n| format!("  next:{n}")).unwrap_or_default();
                    format!(
                        "{id}  [{}]  {}  ({}){tz}{cal}{target}{silent}{last}{stats}{next}",
                        s(task, "state"),
                        s(task, "name"),
                        s(task, "trigger")
                    )
                })
                .collect::<Vec<_>>()
                .join("\n")
        }
        "schedule.show" => {
            let Some(task) = value.get("task").filter(|t| t.is_object()) else { return String::new() };
            let mut lines = vec![
                format!("ID: {}", s(task, "id")),
                format!("Name: {}", s(task, "name")),
                format!("State: {}", s(task, "state")),
            ];
            let kind = s(task, "trigger_kind");
            lines.push(format!("Trigger: {}{}", s(task, "trigger"), if kind.is_empty() { String::new() } else { format!(" ({kind})") }));
            if let Some(tz) = str_at(value, "effective_time_zone").or_else(|| str_at(task, "time_zone")).filter(|t| !t.is_empty()) {
                match str_at(value, "time_zone_source") {
                    Some("default") => lines.push(format!("Time Zone: {tz} (default)")),
                    Some("system") => lines.push(format!("Time Zone: {tz} (system)")),
                    _ => lines.push(format!("Time Zone: {tz}")),
                }
            }
            if let Some(cal) = non_empty(task, "calendar") {
                let day = s(task, "calendar_day_type");
                let expired = value.get("calendar_expired").and_then(as_bool) == Some(true)
                    || task.get("calendar_expired").and_then(as_bool) == Some(true);
                let cov_end = str_at(value, "calendar_coverage_end").or_else(|| str_at(task, "calendar_coverage_end"));
                let mut suffix = if day.is_empty() { String::new() } else { format!(" ({day})") };
                if expired {
                    match cov_end.filter(|c| !c.is_empty()) {
                        Some(c) => suffix.push_str(&format!(" [calendar expired: ended {c}]")),
                        None => suffix.push_str(" [calendar expired]"),
                    }
                }
                lines.push(format!("Calendar: {cal}{suffix}"));
            }
            lines.push(format!("Mode: {}", s(task, "delivery_mode")));
            lines.push(format!("Agent: {}", s(task, "agent")));
            if let Some(command) = non_empty(task, "agent_command") {
                lines.push(format!("Agent Command: {command}"));
            }
            if let Some(m) = non_empty(task, "model") {
                lines.push(format!("Model: {m}"));
            }
            if let Some(e) = non_empty(task, "effort") {
                lines.push(format!("Effort: {e}"));
            }
            lines.push(format!("Working Directory: {}", s(task, "working_directory")));
            let raw_target = str_at(task, "target").unwrap_or("inherit");
            match non_empty(value, "resolved_target") {
                Some(resolved) if raw_target == "inherit" => {
                    lines.push(format!("Target: inherit (resolved: {})", display_target(resolved)))
                }
                _ => lines.push(format!("Target: {}", display_target(raw_target))),
            }
            if let Some(tpl) = non_empty(task, "title_template") {
                lines.push(format!("Title Template: {tpl}"));
            } else if let Some(eff) = non_empty(value, "effective_title_template") {
                lines.push(format!("Title Template: (default: {eff})"));
            }
            let next_run = str_at(value, "next_run_at").or_else(|| str_at(task, "next_run_at"));
            lines.push(format!("Next Run: {}", next_run.unwrap_or("none")));
            if let Some(t) = non_empty(value, "next_title_preview") {
                lines.push(format!("Next Title Preview: {t}"));
            }
            if let Some(c) = non_empty(value, "calendar_check") {
                lines.push(format!("Calendar Check: {c}"));
            }
            let silent = task.get("silent").and_then(as_bool).unwrap_or(false);
            lines.push(format!("Silent: {silent}"));
            let missed = task.get("missed_alert").and_then(as_bool).unwrap_or(true);
            lines.push(format!("Missed Alert: {missed}"));
            if let Some(h) = num_f64(task, "tab_idle_close_hours") {
                lines.push(format!("Tab Idle Close Hours: {}", format_schedule_hours(h)));
            } else if let Some(h) = num_f64(value, "effective_tab_idle_close_hours") {
                lines.push(format!("Tab Idle Close Hours: {} (default)", format_schedule_hours(h)));
            }
            if let Some(pre) = task.get("precondition").filter(|p| p.is_object()) {
                let enabled = pre.get("enabled").and_then(as_bool).unwrap_or(true);
                lines.push(format!("Precondition: {}", if enabled { "enabled" } else { "disabled" }));
                lines.push(s(pre, "script").to_string());
            } else {
                lines.push("Precondition: none".into());
            }
            if let Some(last) = non_empty(task, "last_run_at") {
                let outcome = str_at(task, "last_run_outcome").map(|o| format!(" [{o}]")).unwrap_or_default();
                let summary = str_at(task, "last_run_summary").map(|o| format!(" {o}")).unwrap_or_default();
                lines.push(format!("Last Run: {last}{outcome}{summary}"));
            }
            if let Some(st) = task.get("stats").filter(|s| s.is_object()) {
                lines.push(format!(
                    "Stats: dispatched={} completed={} failed={} skipped={} missed={} consecutive_failures={}",
                    num_int(st, "dispatched"),
                    num_int(st, "completed"),
                    num_int(st, "failed"),
                    num_int(st, "skipped"),
                    num_int(st, "missed"),
                    num_int(st, "consecutive_failures")
                ));
                if let Some(m) = non_empty(st, "last_missed_at") {
                    lines.push(format!("Last Missed: {m}"));
                }
                if let Some(a) = non_empty(st, "failure_alert_sent_at") {
                    lines.push(format!("Failure Alert Sent: {a}"));
                }
            }
            if let Some(c) = non_empty(task, "created_at") {
                lines.push(format!("Created: {c}"));
            }
            if let Some(u) = non_empty(task, "updated_at") {
                lines.push(format!("Updated: {u}"));
            }
            lines.push("Prompt:".into());
            lines.push(s(task, "prompt").to_string());
            lines.join("\n")
        }
        "schedule.defaults" => {
            let Some(d) = value.get("defaults").filter(|d| d.is_object()) else { return String::new() };
            let target = display_target(str_at(d, "target").unwrap_or("direct"));
            let mut lines = vec![format!("Default Target: {target}"), format!("Default Title Template: {}", s(d, "title_template"))];
            if let Some(tz) = non_empty(d, "time_zone") {
                lines.push(format!("Default Time Zone: {tz}"));
            } else if let Some(eff) = non_empty(d, "effective_time_zone") {
                lines.push(format!("Default Time Zone: system ({eff})"));
            } else {
                lines.push("Default Time Zone: system".into());
            }
            if let Some(h) = num_f64(d, "tab_idle_close_hours") {
                lines.push(format!("Tab Idle Close Hours: {}", format_schedule_hours(h)));
            }
            if let Some(h) = num_f64(d, "max_run_hours") {
                lines.push(format!("Max Run Hours: {}", format_schedule_hours(h)));
            }
            if d.get("failure_alert_threshold").is_some_and(|v| v.is_number() || v.is_boolean()) {
                lines.push(format!("Failure Alert Threshold: {}", num_int(d, "failure_alert_threshold")));
            }
            if let Some(dedicated) = d.get("dedicated_workspace").and_then(as_bool) {
                lines.push(format!("Dedicated Workspace: {}", if dedicated { "on" } else { "off" }));
            }
            if let Some(name) = non_empty(d, "workspace_name") {
                lines.push(format!("Workspace Name: {name}"));
            }
            if let Some(sid) = non_empty(d, "dedicated_workspace_id") {
                let open = d.get("dedicated_workspace_open").and_then(as_bool) == Some(true);
                lines.push(format!("Dedicated Workspace Session: {sid} ({})", if open { "open" } else { "closed" }));
            } else if d.get("dedicated_workspace").is_some() {
                lines.push("Dedicated Workspace Session: none".into());
            }
            lines.join("\n")
        }
        "schedule.calendars" => {
            let mut lines: Vec<String> = object_array(value, "calendars")
                .unwrap_or_default()
                .iter()
                .map(|cal| {
                    let id = s(cal, "id");
                    let raw_source = str_at(cal, "source").unwrap_or_else(|| s(cal, "kind"));
                    let source = match raw_source {
                        "builtin" => "builtin",
                        "auto_updated" | "auto" => "auto-updated",
                        "local" | "custom" => "custom",
                        other => other,
                    };
                    let label = str_at(cal, "label").unwrap_or(id);
                    let coverage = match (non_empty(cal, "coverage_start"), non_empty(cal, "coverage_end")) {
                        (Some(a), Some(b)) => format!("  coverage:{a}..{b}"),
                        _ => String::new(),
                    };
                    let status = if let Some(err) = non_empty(cal, "error") {
                        format!("  error:{err}")
                    } else {
                        let combined = [s(cal, "date"), s(cal, "status")].iter().filter(|x| !x.is_empty()).cloned().collect::<Vec<_>>().join(" ");
                        if combined.is_empty() { String::new() } else { format!("  {combined}") }
                    };
                    format!("{id}  [{source}]  {label}{coverage}{status}")
                })
                .collect();
            if let Some(au) = value.get("auto_update").filter(|a| a.is_object()) {
                let enabled = au.get("enabled").and_then(as_bool).unwrap_or(true);
                let mut parts = vec![
                    format!("Auto-update: {}", if enabled { "enabled" } else { "disabled" }),
                    format!("result={}", str_at(au, "outcome").unwrap_or("never_checked")),
                    format!("last_check={}", str_at(au, "last_checked_at").unwrap_or("never")),
                ];
                if let Some(c) = non_empty(au, "coverage_end") {
                    parts.push(format!("coverage_end={c}"));
                }
                let detail = s(au, "detail");
                if !detail.is_empty() {
                    parts.push(format!("({detail})"));
                }
                if !lines.is_empty() {
                    lines.push(String::new());
                }
                lines.push(parts.join("  "));
            }
            lines.join("\n")
        }
        "schedule.runs" => {
            let runs = object_array(value, "runs").unwrap_or_default();
            if runs.is_empty() {
                return "No schedule runs recorded.".into();
            }
            runs.iter()
                .map(|run| {
                    let num = run.get("run_number").filter(|n| n.is_number() || n.is_boolean()).map(|_| format!(" #{}", num_int(run, "run_number"))).unwrap_or_default();
                    let scheduled = non_empty(run, "scheduled_for").map(|x| format!("  scheduled:{x}")).unwrap_or_default();
                    let completed = non_empty(run, "completed_at").map(|x| format!("  completed:{x}")).unwrap_or_default();
                    let detail = s(run, "detail");
                    let detail = if detail.is_empty() { String::new() } else { format!("  {detail}") };
                    format!("{}  [{}]  {}{num}{scheduled}{completed}{detail}", s(run, "started_at"), s(run, "outcome"), s(run, "task_name"))
                })
                .collect::<Vec<_>>()
                .join("\n")
        }
        "schedule.add" | "schedule.update" | "schedule.pause" | "schedule.resume" | "schedule.delete" => {
            match value.get("task").filter(|t| t.is_object()) {
                Some(task) => {
                    let id: String = s(task, "id").chars().take(8).collect();
                    let next = str_at(task, "next_run_at").map(|n| format!("  next:{n}")).unwrap_or_default();
                    format!("{id}  [{}]  {}{next}", s(task, "state"), s(task, "name"))
                }
                None => String::new(),
            }
        }
        "schedule.run" => match value.get("run").filter(|r| r.is_object()) {
            Some(run) => {
                let num = run.get("run_number").filter(|n| n.is_number() || n.is_boolean()).map(|_| format!(" #{}", num_int(run, "run_number"))).unwrap_or_default();
                format!("[{}]  {}{num}  {}", s(run, "outcome"), s(run, "task_name"), s(run, "detail"))
            }
            None => String::new(),
        },
        _ => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn route_output_says_where_topics_open() {
        assert_eq!(
            format_feishu_route(&json!({
                "state": "bound", "chat_id": "oc_d", "chat_name": "project 讨论", "root_message_id": "om_new",
                "previous_root_message_id": "om_old", "previous_chat_id": "oc_p2p",
            })),
            "Routed to project 讨论 (oc_d); live topic om_new\nPrevious topic om_old in oc_p2p stays, with a note"
        );
        assert_eq!(
            format_feishu_route(&json!({"state": "pending", "chat_id": "oc_d", "chat_name": "oc_d"})),
            "Routed to oc_d; the topic opens when an agent runs in this terminal"
        );
        assert_eq!(
            format_feishu_route(&json!({"state": "pending", "chat_id": "oc_d"})),
            "Routed to oc_d; the topic opens when an agent runs in this terminal"
        );
        assert_eq!(
            format_feishu_route(&json!({"state": "unrouted", "cleared": true, "previous_chat_id": "oc_d"})),
            "No longer routed to oc_d; new topics follow the default target"
        );
        // Nothing was routed, so nothing was cleared.
        assert_eq!(format_feishu_route(&json!({"state": "unrouted", "cleared": false})), "Not routed; new topics follow the default target");
        assert_eq!(format_feishu(&json!({"state": "unrouted"}), "route"), "Not routed; new topics follow the default target");
        assert_eq!(format_feishu(&json!({}), "ROUTE"), "Not routed; new topics follow the default target");
    }

    #[test]
    fn route_output_adds_the_previous_topic_and_a_warning() {
        assert_eq!(
            format_feishu_route(&json!({
                "state": "bound", "chat_id": "oc_d", "chat_name": "Dispatch", "root_message_id": "om_new",
                "previous_root_message_id": "om_old",
            })),
            "Routed to Dispatch (oc_d); live topic om_new\nPrevious topic om_old stays, with a note"
        );
        assert_eq!(
            format_feishu_route(&json!({
                "state": "pending", "chat_id": "oc_d", "chat_name": "Dispatch",
                "warning": "The topic did not open yet (timeout); Fugue tries again on its next pass",
            })),
            "Routed to Dispatch (oc_d); the topic opens when an agent runs in this terminal\nWarning: The topic did not open yet (timeout); Fugue tries again on its next pass"
        );
        assert_eq!(
            format_feishu_route(&json!({"state": "pending", "chat_id": "oc_d", "previous_root_message_id": "", "warning": ""})),
            "Routed to oc_d; the topic opens when an agent runs in this terminal"
        );
    }
}
