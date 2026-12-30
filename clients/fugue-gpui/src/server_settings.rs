//! Shared local-server settings read through the same RPCs as FugueServerSettingsKit.
use crate::{language::Language, remote::FugueClient};
use anyhow::{ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use fugue_feishu::schedule::{
    cron::{self, CronExpression, CronParseError},
    timezone::{self, NamedTimeZone},
    types::{iso8601, ScheduleTrigger},
};

#[derive(Deserialize)]
pub struct IntegrationItem {
    pub kind: String,
    pub state: String,
}
#[derive(Deserialize)]
pub struct Harness {
    pub id: String,
    pub detected: bool,
    pub items: Vec<IntegrationItem>,
    #[serde(default)]
    pub session_naming: bool,
}
#[derive(Deserialize)]
pub struct Agents {
    pub harnesses: Vec<Harness>,
}
impl Agents {
    pub fn enabled(&self) -> bool {
        self.harnesses.iter().any(|h| {
            h.items
                .iter()
                .any(|i| matches!(i.state.as_str(), "current" | "outdated"))
        })
    }
    pub fn naming(&self) -> bool {
        self.harnesses.iter().any(|h| h.session_naming)
    }
    pub fn needs_update(&self) -> bool {
        self.enabled()
            && self.harnesses.iter().any(|h| {
                h.detected
                    && h.items
                        .iter()
                        .any(|i| matches!(i.state.as_str(), "missing" | "outdated"))
            })
    }
}
#[derive(Deserialize, Default)]
pub struct Web {
    pub enabled: bool,
    pub url: Option<String>,
    pub display_url: Option<String>,
    pub via: Option<String>,
    pub relay_state: Option<String>,
    pub relay_public_url: Option<String>,
    #[serde(default)]
    pub active_sessions: u64,
}
impl Web {
    pub fn label(&self) -> &'static str {
        if !self.enabled {
            return "Off";
        }
        match self
            .relay_state
            .as_deref()
            .unwrap_or("off")
            .to_ascii_lowercase()
            .as_str()
        {
            "connected" => "Relay connected",
            "off" | "" if self.url.is_none() => "Starting…",
            "off" | "" if self.via.as_deref() == Some("loopback") => "Ready (this PC only)",
            "off" | "" => "Ready (LAN)",
            s if s.starts_with("reconnecting") => "Reconnecting to relay…",
            s if s.starts_with("connecting") => "Connecting to relay…",
            s if s.starts_with("failed") || s.starts_with("error") => "Relay connection failed",
            _ => "Relay disconnected",
        }
    }
    pub fn sessions(&self, language: crate::language::Language) -> String {
        match self.active_sessions {
            0 => language.text("No active browser sessions").into(),
            1 => language.text("1 active browser session").into(),
            n => language
                .text("%d active browser sessions")
                .replace("%d", &n.to_string()),
        }
    }
    pub fn relay_text(&self, language: crate::language::Language) -> String {
        let state = self.relay_state.as_deref().unwrap_or_default();
        if state.is_empty() || state.eq_ignore_ascii_case("off") {
            return language
                .text("No relay: the link works on this PC or its network only.")
                .into();
        }
        if state.eq_ignore_ascii_case("connected") {
            if let Some(public) = self.relay_public_url.as_deref().filter(|v| !v.is_empty()) {
                return language
                    .text("Reachable through the relay at %@")
                    .replace("%@", public);
            }
        }
        let label = language.text(self.label());
        if state.contains(':') {
            format!("{label} ({state})")
        } else {
            label.into()
        }
    }
    pub fn masked(&self) -> String {
        let Some(url) = self.display_url.as_deref().or(self.url.as_deref()) else {
            return String::new();
        };
        // Older servers can omit display_url. Only the pane routing parameter
        // is public. Never show a token (including in a fragment or a duplicate).
        let without_fragment = url.split('#').next().unwrap_or_default();
        let (base, query) = without_fragment
            .split_once('?')
            .unwrap_or((without_fragment, ""));
        let pane = query.split('&').find(|p| p.starts_with("pane="));
        let prefix = pane.map_or(String::new(), |p| format!("{p}&"));
        format!("{base}?{prefix}token=••••••••")
    }
}
#[derive(PartialEq, Eq, Debug, Clone, Copy)]
pub enum Availability {
    Unconfigured,
    Paused,
    Enabled,
}
pub struct Bot {
    pub app_id: String,
    pub owner: String,
    pub target: String,
    pub direct: bool,
    pub relay: bool,
    pub availability: Availability,
    pub paired: bool,
    pub name: String,
    pub state: String,
    pub domain: String,
    pub show_tools: bool,
    pub show_thinking: bool,
    pub bridge: Value,
    pub schedule: Value,
    pub error: String,
}
pub fn string<'a>(val: &'a Value, key: &str) -> &'a str {
    val[key].as_str().unwrap_or_default()
}
impl Bot {
    pub fn new(config: Value, status: Value) -> Result<Self> {
        let enabled = config["enabled"]
            .as_bool()
            .context("Invalid Feishu settings")?;
        let configured = ["app_id", "app_secret"]
            .iter()
            .all(|key| !string(&config, key).trim().is_empty());
        let availability = if !configured {
            Availability::Unconfigured
        } else if enabled {
            Availability::Enabled
        } else {
            Availability::Paused
        };
        // Never keep the server's App Secret in the settings window.
        Ok(Self {
            availability,
            relay: config["web_terminal_relay_enabled"]
                .as_bool()
                .unwrap_or(false),
            app_id: string(&config, "app_id").trim().into(),
            owner: string(&config, "owner_open_id").trim().into(),
            target: string(&config, "receive_id").trim().into(),
            direct: string(&config, "receive_id_type") == "open_id"
                || string(&config, "receive_id").trim().starts_with("ou_"),
            paired: !string(&config, "receive_id").trim().is_empty(),
            name: string(&status, "bot_name").into(),
            state: string(&status, "connection_state").into(),
            domain: if string(&config, "domain") == "lark" {
                "lark"
            } else {
                "feishu"
            }
            .into(),
            show_tools: config["show_tools"].as_bool().unwrap_or(true),
            show_thinking: config["show_thinking"].as_bool().unwrap_or(true),
            bridge: config["bridge"].clone(),
            schedule: config["schedule"].clone(),
            error: string(&status, "last_error").into(),
        })
    }
    pub fn label(&self) -> &'static str {
        match self.availability {
            Availability::Unconfigured => "Not connected",
            Availability::Paused => "Paused",
            Availability::Enabled => match self.state.as_str() {
                "connected" if !self.paired => "Waiting to pair",
                "connected" => "Connected",
                "connecting" => "Connecting…",
                s if s.starts_with("reconnecting") => "Reconnecting…",
                s if s.starts_with("error") || s.starts_with("failed") => "Connection failed",
                _ => "Disconnected",
            },
        }
    }
}
#[derive(Deserialize, Default)]
pub struct Schedule {
    #[serde(skip)]
    pub calendars: Vec<(String, String)>,
    #[serde(skip)]
    pub today: Option<Value>,
    #[serde(skip)]
    pub auto_update: Option<Value>,
    #[serde(skip)]
    pub expired: std::collections::HashSet<String>,
    pub tasks: Vec<Value>,
    #[serde(default)]
    pub runs: Vec<Value>,
}
impl Schedule {
    pub fn calendar_details(&mut self, calendars: &Value, tasks: &Value) {
        self.update_calendars(calendars, Some(tasks));
    }
    pub fn update_calendars(&mut self, calendars:&Value, tasks:Option<&Value>) {
        self.auto_update = calendars.get("auto_update").filter(|v| v.is_object()).cloned();
        let entries = calendars["calendars"].as_array().into_iter().flatten();
        self.today = entries.clone().find(|v| v["id"] == "cn").cloned();
        self.calendars = entries.filter_map(|v| {
            let id = v["id"].as_str()?;
            Some((id.to_owned(), v["label"].as_str().unwrap_or(id).to_owned()))
        }).collect();
        let Some(tasks) = tasks else { return };
        self.expired = tasks["tasks"].as_array().into_iter().flatten()
            .filter(|v| v["calendar_expired"] == true)
            .filter_map(|v| v["id"].as_str().map(str::to_owned)).collect();
    }
}
#[derive(Default, Deserialize)]
pub struct Collaborators {
    pub grants: Vec<fugue_feishu::bridge::grants::FeishuCollaboratorGrant>,
}

#[derive(Default, Debug, Clone, Copy, PartialEq, Eq)]
pub struct FeishuFeatures {
    pub schedules: bool,
    pub registration: bool,
    pub grants: bool,
    pub footer_test: bool,
    pub permissions: bool,
    pub oauth: bool,
}

impl FeishuFeatures {
    fn read(features: &[String]) -> Self {
        let has = |key: &str| features.iter().any(|name| name == key);
        Self {
            schedules: has("feishu_schedules.v1"),
            registration: has("feishu_registration.v1"),
            grants: has("feishu_grants.v1"),
            footer_test: has("feishu_card_footer_test.v1"),
            permissions: has("feishu_permissions.v1"),
            oauth: has("feishu_oauth.v1"),
        }
    }
}

pub(crate) mod commands;

pub struct Report {
    pub commands: Result<Option<commands::Registry>>,
    pub agent_launch: bool,
    pub features: FeishuFeatures,
    pub collaborators: Result<Collaborators>,
    pub agents: Result<Agents>,
    pub web: Result<Web>,
    pub bot: Result<Bot>,
    pub schedule: Result<Schedule>,
}
impl Report {
    /// Older servers accept only a complete document. Read immediately before
    /// writing and never echo the server's own relay back as an app preference.
    pub async fn update_bot(client: &FugueClient, patch: &Value) -> Result<Value> {
        use fugue_feishu::bridge::config_patch::FEATURE;
        ensure!(patch.is_object(), "Missing Feishu settings patch");
        if client.settings_features().await?.iter().any(|feature| feature == FEATURE) {
            return client.call_rpc_async("feishu.update_config", json!({"patch": patch})).await;
        }
        let current = client.call_rpc_async("feishu.get_config", json!({})).await?;
        let document = Self::legacy_document(&current, patch)?;
        client.call_rpc_async("feishu.set_config", document).await
    }

    fn legacy_document(current: &Value, patch: &Value) -> Result<Value> {
        ensure!(current.is_object(), "Invalid Feishu settings document");
        let mut document = fugue_feishu::bridge::config_patch::merge_config_patch(current, patch)?;
        document.as_object_mut().unwrap().remove("saved");
        document["web_terminal_relay_enabled"] = json!(false);
        document["web_terminal_relay_host"] = json!("");
        Ok(document)
    }

    pub async fn load(client: &FugueClient) -> Result<Self> {
        // A failed connection is retryable. Only a successful version reply
        // with a missing flag means the server lacks a feature.
        let advertised = client.settings_features().await?;
        let features = FeishuFeatures::read(advertised);
        let agent_launch = advertised.iter().any(|name| name == "agent_launch.v1");
        let call = |method| client.call_rpc_async(method, json!({}));
        let (agents, web, cfg, status, schedule, grants, commands) = tokio::join!(
            async {
                if !agent_launch {
                    return Ok(Agents { harnesses: Vec::new() });
                }
                let value = call("agent.integrations.status").await?;
                Ok(serde_json::from_value(value)?)
            },
            call("webshell.status"),
            call("feishu.get_config"),
            call("feishu.status"),
            async {
                if !features.schedules { return Ok(Schedule::default()); }
                call("feishu.schedule.state").await.and_then(|v| Ok(serde_json::from_value(v)?))
            },
            async {
                if !features.grants { return Ok(Collaborators::default()); }
                call("feishu.grants.list").await.and_then(|v| Ok(serde_json::from_value(v)?))
            },
            async {
                if !advertised.iter().any(|f| f == commands::FEATURE) { return Ok(None); }
                Ok(Some(serde_json::from_value(call("agent.commands.list").await?)?))
            }
        );
        Ok(Self {
            agent_launch,
            features,
            commands,
            collaborators: grants,
            agents,
            web: web.and_then(|v| Ok(serde_json::from_value(v)?)),
            bot: cfg.and_then(|c| Bot::new(c, status?)),
            schedule,
        })
    }
    #[cfg(any(test, feature = "visual-tests"))]
    pub fn empty() -> Self {
        Self {
            commands: Ok(None),
            agent_launch: true,
            features: FeishuFeatures {
                schedules: true, registration: true, grants: true,
                footer_test: true, permissions: true, oauth: false,
            },
            collaborators: Ok(Collaborators::default()),
            agents: Ok(Agents {
                harnesses: vec![Harness {
                    id: "codex".into(),
                    detected: true,
                    items: vec![],
                    session_naming: false,
                }],
            }),
            web: Ok(Web::default()),
            bot: Bot::new(json!({"enabled":false}), json!({})),
            schedule: Ok(Schedule::default()),
        }
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
pub enum Trigger {
    Cron,
    Interval,
    Once,
}
impl Trigger {
    pub fn label(self) -> &'static str {
        match self {
            Self::Cron => "Cron",
            Self::Interval => "Interval",
            Self::Once => "One-shot",
        }
    }
    pub fn next(self) -> Self {
        match self {
            Self::Cron => Self::Interval,
            Self::Interval => Self::Once,
            Self::Once => Self::Cron,
        }
    }
}
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum DeliveryTarget {
    Inherit,
    Direct,
    Group,
}
#[derive(Clone)]
pub struct TaskDraft {
    pub id: String,
    pub name: String,
    pub prompt: String,
    pub script: String,
    pub script_enabled: bool,
    pub task_idle: String,
    had_script: bool,
    had_idle: bool,
    pub agent: String,
    pub cwd: String,
    pub trigger: Trigger,
    pub target_mode: DeliveryTarget,
    pub calendar: String,
    pub rest_day: bool,
    pub cron: String,
    pub minutes: String,
    pub at: String,
    original_once: Option<(String, String)>,
    pub zone: String,
    pub target: String,
    pub notify: bool,
    pub silent: bool,
    pub missed: bool,
    pub model: String,
    pub effort: String,
    pub title: String,
}
fn valid_chat_id(target: &str) -> bool {
    target.starts_with("oc_") && target.len() > 3 && !target.chars().any(char::is_whitespace)
}
impl TaskDraft {
    pub fn read(task: &Value, default_agent: &str) -> Self {
        let trigger = &task["trigger"];
        let agent=task["agent"].as_str().filter(|a| !a.is_empty())
            .unwrap_or(if default_agent.trim().is_empty() {"claude"} else {default_agent}).to_owned();
        let local=NamedTimeZone::system();
        let saved=iso8601::parse(string(&trigger["once"],"at"));
        let date=saved.unwrap_or_else(|| (std::time::SystemTime::now()+std::time::Duration::from_secs(3600)).into());
        let at=cron::format_local_timestamp(date,local.tz);
        let original_once=saved.map(|date|(at.clone(),iso8601::format(&date)));
        let get = |k| string(task, k).to_owned();
        let kind = if trigger["once"].is_object() {
            Trigger::Once
        } else if trigger["interval"].is_object() {
            Trigger::Interval
        } else {
            Trigger::Cron
        };
        Self {
            id: get("id"),
            name: get("name"),
            prompt: get("prompt").replace("\r\n", "\n"),
            script: string(&task["precondition"], "script").replace("\r\n", "\n"),
            script_enabled: task["precondition"]["enabled"].as_bool()
                .unwrap_or(task["precondition"].is_object()),
            task_idle: task["tabIdleCloseHours"].as_f64().map(|h| h.to_string()).unwrap_or_default(),
            had_script: task["precondition"].is_object(),
            had_idle: task["tabIdleCloseHours"].is_number(),
            agent,
            cwd: task["workingDirectory"].as_str().unwrap_or("~").into(),
            trigger: kind,
            calendar: if task.is_null() { "cn".into() } else { get("calendarID") },
            rest_day: string(task, "calendarDayType") == "restday",
            cron: trigger["cron"]["expression"]
                .as_str()
                .unwrap_or("0 9 * * 1-5")
                .into(),
            zone: string(&trigger["cron"], "timeZoneID").into(),
            minutes: trigger["interval"]["minutes"]
                .as_u64()
                .unwrap_or(60)
                .to_string(),
            at,
            original_once,
            target_mode: match string(task, "target") {
                "direct" => DeliveryTarget::Direct,
                id if id.starts_with("oc_") => DeliveryTarget::Group,
                _ => DeliveryTarget::Inherit,
            },
            target: string(task, "target").starts_with("oc_").then(||get("target")).unwrap_or_default(),
            notify: string(task, "deliveryMode") == "notifyOnly",
            silent: task["silent"].as_bool().unwrap_or(false),
            missed: task["missedAlert"].as_bool().unwrap_or(true),
            model: get("model"),
            effort: get("effort"),
            title: get("titleTemplate"),
        }
    }
    pub fn schedule_trigger(&self, language:Language, local:&NamedTimeZone) -> Result<ScheduleTrigger> {
        Ok(match self.trigger {
            Trigger::Cron => {
                let zone=self.zone.trim();
                let time_zone_id=if zone.is_empty(){None}else{
                    Some(timezone::validated_identifier(zone).with_context(||language.text("Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).").replace("%@",zone))?)
                };
                CronExpression::parse(self.cron.trim())?;
                ScheduleTrigger::Cron {expression:self.cron.trim().to_owned(),time_zone_id}
            }
            Trigger::Interval => {
                let minutes=self.minutes.trim().parse::<i64>().ok().filter(|n| *n>0)
                    .context(language.text("Interval must be a positive integer number of minutes."))?;
                if minutes>10_080 {
                    return Err(CronParseError::OutOfRange {field:"interval".into(), value:minutes,min:1,max:10_080}.into());
                }
                ScheduleTrigger::Interval {minutes}
            }
            Trigger::Once => {
                // Display local minutes, but don't silently change an existing run's
                // seconds or the offset of a repeated hour when editing its name.
                let text=self.at.trim();
                let input=self.original_once.as_ref().filter(|(display,_)| display==text)
                    .map_or(text, |(_,iso)|iso.as_str());
                let at=iso8601::parse(input).or_else(||{
                    let date=cron::parse_once_date(input,local.tz)?;
                    // The scheduler advances a missing DST hour to the next valid
                    // minute. Reject that input in the form instead of silently moving it.
                    let expected=input.replace('T'," ");
                    let format=if expected.len()==16 {"%Y-%m-%d %H:%M"}else{"%Y-%m-%d %H:%M:%S"};
                    (date.with_timezone(&local.tz).format(format).to_string()==expected).then_some(date)
                }).context(language.text("One-shot time must be a valid date and time (for example 2026-12-15 09:00 or ISO 8601)."))?;
                ScheduleTrigger::Once {at}
            }
        })
    }
    pub fn fields(&self,language:Language) -> Result<Value> {
        ensure!(!self.name.trim().is_empty(), "{}",language.text("Schedule name cannot be empty."));
        let trigger=self.schedule_trigger(language,&NamedTimeZone::system())?;
        ensure!(!self.script_enabled || !self.script.trim().is_empty(),"{}",language.text("Precondition script cannot be empty."));
        let hours=self.task_idle.trim().parse::<f64>().ok().filter(|h|h.is_finite() && *h>=0.);
        ensure!(self.notify || self.task_idle.trim().is_empty() || hours.is_some(),"{}",language.text("Tab idle close hours must be a non-negative number (0 disables auto-close)."));
        ensure!(!self.prompt.trim().is_empty(),"{}",language.text("Schedule prompt cannot be empty."));
        let target = match self.target_mode {
            DeliveryTarget::Inherit => "inherit",
            DeliveryTarget::Direct => "direct",
            DeliveryTarget::Group => {
                let id = self.target.trim();
                ensure!(valid_chat_id(id), "{}",language.text("Group target chat ID must start with oc_: %@").replace("%@",id));
                id
            }
        };
        if !self.title.trim().is_empty() {
            fugue_feishu::schedule::title::validate(self.title.trim())
                .map_err(|err|anyhow::anyhow!("{}",schedule_title_error(err,language)))?;
        }
        let mut fields = json!({"name":self.name.trim(),"agent":self.agent,"workingDirectory":self.cwd.trim(),"prompt":self.prompt,"trigger":trigger,
 "target":target,"deliveryMode":if self.notify{"notifyOnly"}else{"launchAgent"},"silent":self.silent,"missedAlert":self.missed});
        for (name, val) in [
            ("model", &self.model),
            ("effort", &self.effort),
            ("titleTemplate", &self.title),
        ] {
            if !self.id.is_empty() || !val.trim().is_empty() {
                fields[name] = json!(val.trim());
            }
        }
        let calendar = if self.trigger == Trigger::Once { "" } else { self.calendar.as_str() };
        if !self.id.is_empty() || !calendar.is_empty() {
            fields["calendarID"] = json!(calendar);
            fields["calendarDayType"] = json!(if self.rest_day { "restday" } else { "workday" });
        }
        if self.script.trim().is_empty() {
            if self.had_script && !self.id.is_empty() {
                fields["precondition"] = json!("clear");
            }
        } else {
            let script = json!({"script":self.script, "enabled":self.script_enabled});
            fields["precondition"] = if self.id.is_empty() { script } else { json!({"set":script}) };
        }
        if let Some(hours)=hours {
            fields["tabIdleCloseHours"] = json!(hours);
        } else if self.had_idle && !self.id.is_empty() && self.task_idle.trim().is_empty() {
            fields["tabIdleCloseHours"] = json!("clear");
        }
        Ok(fields)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Defaults {
    pub group: bool,
    pub target: String,
    pub title: String,
    pub zone: String,
    pub idle: String,
    pub limit: String,
    pub threshold: String,
    pub dedicated: bool,
    pub workspace: String,
}
impl Defaults {
    pub const TEMPLATE: &'static str = "⏰ {{name}} {{date}}";
    pub fn read(s: &Value, language: crate::language::Language) -> Self {
        let text = |key: &str, default: &str| s[key].as_str().filter(|x| !x.is_empty()).unwrap_or(default).to_owned();
        let id = string(s, "default_target");
        let group = id.starts_with("oc_");
        Self {
            group,
            target: if group {id.to_owned()} else {String::new()},
            title: text("default_title_template", Self::TEMPLATE),
            zone: text("default_time_zone", ""),
            idle: s["tab_idle_close_hours"].as_f64().unwrap_or(12.).to_string(),
            limit: s["max_run_hours"].as_f64().unwrap_or(4.).to_string(),
            threshold: s["failure_alert_threshold"].as_u64().unwrap_or(3).to_string(),
            dedicated: s["use_dedicated_workspace"].as_bool().unwrap_or(false),
            workspace: text("workspace_name", language.text("Scheduled Tasks")),
        }
    }

    fn name<'a>(&'a self, language: crate::language::Language) -> &'a str {
        match self.workspace.trim() {
            "" => language.text("Scheduled Tasks"),
            name => name,
        }
    }

    pub fn dirty(&self, saved: &Self, language: crate::language::Language) -> bool {
        self.group != saved.group || self.dedicated != saved.dedicated
            || self.target.trim() != saved.target || self.title.trim() != saved.title.trim()
            || self.zone.trim() != saved.zone || self.idle.trim() != saved.idle
            || self.limit.trim() != saved.limit || self.threshold.trim() != saved.threshold
            || self.name(language) != saved.workspace
    }

    pub fn patch(&self, language: crate::language::Language) -> Result<Value> {
        use fugue_feishu::schedule::{title,timezone};
        use unicode_segmentation::UnicodeSegmentation;
        let target = if self.group {self.target.trim()} else {"direct"};
        ensure!(!self.group || valid_chat_id(target), "{}", language.text("Group target chat ID must start with oc_: %@").replace("%@",target));
        let template = self.title.trim();
        ensure!(!template.is_empty(), "{}", language.text("Global default title template cannot be empty."));
        title::validate(template).map_err(|e|anyhow::anyhow!("{}", schedule_title_error(e, language)))?;
        let zone = self.zone.trim();
        let zone = if zone.is_empty() || zone.eq_ignore_ascii_case("system") {None} else {
            Some(timezone::validated_identifier(zone).with_context(||language.text("Invalid time zone '%@'. Use a valid IANA time zone (e.g. Asia/Singapore).").replace("%@",zone))?)
        };
        let hours = |s: &str| s.trim().parse::<f64>().ok().filter(|n|n.is_finite());
        let idle = hours(&self.idle).filter(|n|*n>=0.).context(language.text("Tab idle close hours must be a non-negative number (0 disables auto-close)."))?;
        let limit = hours(&self.limit).filter(|n|*n>0.).context(language.text("Max run hours must be a positive number."))?;
        let threshold = self.threshold.trim().parse::<i64>().ok().filter(|n|*n>=1)
            .context(language.text("Failure alert threshold must be an integer greater than or equal to 1."))?;
        let name = self.name(language);
        ensure!(!name.chars().any(char::is_control), "{}", language.text("Workspace name cannot contain control characters."));
        ensure!(name.chars().count()<=128 && name.graphemes(true).count()<=60, "{}", language.text("Workspace name must be at most %d characters.").replace("%d","60"));
        Ok(json!({"schedule":{
            "default_target":target,"default_title_template":template,"default_time_zone":zone,
            "tab_idle_close_hours":idle,"max_run_hours":limit,"failure_alert_threshold":threshold,
            "use_dedicated_workspace":self.dedicated,"workspace_name":name
        }}))
    }
}

pub fn schedule_title_error(error: fugue_feishu::schedule::title::TitleValidationError, language: crate::language::Language) -> String {
    use fugue_feishu::schedule::title::TitleValidationError::*;
    let (key, slot) = match error {
        UnmatchedOpenBrace(s) => ("Title template has an unclosed placeholder: %@", s),
        UnmatchedCloseBrace(s) => ("Title template has an unmatched closing delimiter: %@", s),
        EmptyPlaceholder(s) => ("Title template contains an empty placeholder: %@", s),
        UnknownVariable{placeholder,..} => ("Unknown variable in title template placeholder: %@",placeholder),
        UnsupportedArgument{placeholder,..} => ("Unsupported argument in title template placeholder: %@",placeholder),
        UnsupportedFormat{placeholder,..} => ("Unsupported format in title template placeholder: %@",placeholder),
        InvalidOffset{placeholder,..} => ("Invalid offset in title template placeholder: %@",placeholder),
        OffsetOutOfRange{placeholder,max_abs,..} => return language.text("Offset out of range (max ±%d) in title template placeholder: %@").replace("%d",&max_abs.to_string()).replace("%@",&placeholder),
        EmptyFormat{placeholder} => ("Empty format in title template placeholder: %@",placeholder),
        InvalidFormat{placeholder,..} => ("Invalid format in title template placeholder: %@",placeholder),
    };
    language.text(key).replace("%@", &slot)
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn integration_report_follows_installed_items() {
        let agents:Agents=serde_json::from_value(json!({"harnesses":[{"id":"claude","detected":true,"items":[{"kind":"skill","state":"missing"},{"kind":"hook","state":"unsupported"}]}]})).unwrap();
        assert!(!agents.enabled() && !agents.needs_update());
        let mut agents = agents;
        agents.harnesses[0].items[1].state = "current".into();
        assert!(agents.enabled() && agents.needs_update());
    }
    #[test]
    fn paused_and_missing_credentials_are_distinct() {
        for (enabled, secret, expected) in [
            (true, " ", Availability::Unconfigured),
            (false, "x", Availability::Paused),
            (true, "x", Availability::Enabled),
        ] {
            let bot = Bot::new(
                json!({"enabled":enabled,"app_id":"abc","app_secret":secret}),
                Value::Null,
            )
            .unwrap();
            assert_eq!(bot.availability, expected);
        }
        let web = Web {
            url: Some("https://localhost/shell?token=testsecret".into()),
            ..Default::default()
        };
        assert!(!web.masked().contains("testsecret"));
    }
    #[test]
    fn web_shell_status_masking_and_sessions() {
        use crate::language::Language::{English, SimplifiedChinese};
        let mut web: Web = serde_json::from_value(json!({
            "enabled":true,"url":"https://host/w?token=private&pane=abc&token=hidden#secret"
        }))
        .unwrap();
        assert_eq!(web.masked(), "https://host/w?pane=abc&token=••••••••");
        assert_eq!(web.sessions(English), "No active browser sessions");
        web.active_sessions = 1;
        assert_eq!(web.sessions(English), "1 active browser session");
        web.active_sessions = 12;
        assert_eq!(web.sessions(SimplifiedChinese), "12 个在线浏览器会话");
        web.display_url = Some("https://host/w?pane=other".into());
        assert_eq!(web.masked(), "https://host/w?pane=other&token=••••••••");
        for (state, label) in [
            ("Connected", "Relay connected"),
            ("connecting…", "Connecting to relay…"),
            ("Reconnecting: retry", "Reconnecting to relay…"),
            ("error: timeout", "Relay connection failed"),
            ("disconnected", "Relay disconnected"),
            ("off", "Ready (LAN)"),
        ] {
            web.relay_state = Some(state.into());
            assert_eq!(web.label(), label);
            if state.contains(':') {
                assert!(web.relay_text(English).ends_with(&format!("({state})")));
            }
        }
        web.relay_state = Some("connected".into());
        web.relay_public_url = Some("https://relay.test".into());
        assert_eq!(
            web.relay_text(English),
            "Reachable through the relay at https://relay.test"
        );
        web.relay_state = None;
        web.url = None;
        assert_eq!(web.label(), "Starting…");
        web.enabled = false;
        assert_eq!(web.label(), "Off");
    }
    #[test]
    fn feishu_status_distinguishes_pairing_and_reconnect() {
        for (state, target, label) in [
            ("connected", "", "Waiting to pair"),
            ("connected", "chat", "Connected"),
            ("reconnecting: 2s", "", "Reconnecting…"),
            ("failed: timeout", "", "Connection failed"),
        ] {
            let bot=Bot::new(json!({"enabled":true,"app_id":"example","app_secret":"placeholder","receive_id":target}),json!({"connection_state":state})).unwrap();
            assert_eq!(bot.label(), label);
        }
    }
    #[test]
    fn schedule_target_and_calendar_preserve_hidden_values() -> Result<()> {
        let mut task = TaskDraft::read(&Value::Null,"codex");
        assert_eq!(task.calendar,"cn");
        task.name = "test".into();
        task.prompt = "message".into();
        assert_eq!(task.fields(Language::English)?["calendarID"],"cn");
        task.target_mode = DeliveryTarget::Group;
        assert!(task.fields(Language::English).is_err());
        task.target = "oc_example".into();
        task.calendar = "team".into();
        task.rest_day = true;
        let mut existing = task.fields(Language::English)?;
        existing["id"] = json!("example");
        let mut task = TaskDraft::read(&existing,"codex");
        assert!(task.rest_day && task.target_mode == DeliveryTarget::Group);
        task.target_mode = DeliveryTarget::Direct;
        task.trigger = Trigger::Once;
        task.at = "2027-05-03T09:00:00Z".into();
        assert_eq!(task.fields(Language::English)?["calendarID"], "");
        assert_eq!(task.fields(Language::English)?["target"],"direct");
        task.trigger = Trigger::Cron;
        task.target_mode = DeliveryTarget::Group;
        assert_eq!(task.fields(Language::English)?["target"],"oc_example");
        assert_eq!(task.fields(Language::English)?["calendarID"],"team");
        assert_eq!(task.fields(Language::English)?["calendarDayType"],"restday");
        Ok(())
    }
    #[test]
    fn schedule_script_and_idle_create_update_clear() -> Result<()> {
        let mut task = TaskDraft::read(&json!({"name":"test", "prompt":"first\r\nsecond"}), "codex");
        assert_eq!(task.prompt, "first\nsecond");
        assert!(task.fields(Language::English)?.get("precondition").is_none());
        task.script_enabled = true;
        assert!(task.fields(Language::English).is_err());
        task.script = "line one\nline two".into();
        task.task_idle = "0".into();
        let created = task.fields(Language::English)?;
        assert_eq!(created["precondition"]["script"], task.script);
        assert_eq!(created["tabIdleCloseHours"], 0.);
        let mut saved = created;
        saved["id"] = json!("task");
        let mut task = TaskDraft::read(&saved, "codex");
        task.script_enabled = false;
        assert_eq!(task.fields(Language::English)?["precondition"]["set"]["enabled"], false);
        task.script.clear();
        for invalid in ["-1", "NaN", "inf", "abc"] {
            task.task_idle = invalid.into();
            assert!(task.fields(Language::English).is_err());
        }
        task.notify = true;
        assert!(task.fields(Language::English)?.get("tabIdleCloseHours").is_none());
        task.notify = false;
        task.task_idle.clear();
        let cleared = task.fields(Language::English)?;
        assert_eq!(cleared["precondition"], "clear");
        assert_eq!(cleared["tabIdleCloseHours"], "clear");
        Ok(())
    }
    #[test]
    fn feishu_legacy_save_preserves_unrelated_settings_and_clears_relay() {
        let patch = json!({"bridge":{"old":null, "added":true}, "schedule":{"limit":3}});
        let current = json!({
            "saved": true, "app_id":"cli_fixture", "future_key":17,
            "bridge":{"old":"value", "untouched":1}, "schedule":{"zone":"UTC"},
            "web_terminal_relay_host":"relay.invalid", "web_terminal_relay_enabled":true
        });
        assert_eq!(Report::legacy_document(&current, &patch).unwrap(), json!({
            "app_id":"cli_fixture", "future_key":17,
            "bridge":{"untouched":1, "added":true}, "schedule":{"zone":"UTC","limit":3},
            "web_terminal_relay_host":"", "web_terminal_relay_enabled":false
        }));
        assert!(Report::legacy_document(&Value::Null, &patch).is_err());
    }
    #[test]
    fn settings_read_only_advertised_endpoints_and_recheck_on_reconnect() {
        use fugue_protocol::{Frame, FrameKind, RpcRequest, RpcResponse};
        crate::remote::runtime().block_on(async {
            for (modern, agents) in [(false, false), (true, false), (false, true), (true, true)] {
                let (stream, mut peer) = tokio::io::duplex(4096);
                let (client, _events) = FugueClient::from_async_stream(stream, None, None);
                let server = async {
                    let mut calls = Vec::new();
                    while let Some(frame) = Frame::read_from(&mut peer).await.unwrap() {
                        if frame.kind != FrameKind::RpcRequest { continue; }
                        let req: RpcRequest = serde_json::from_slice(&frame.payload).unwrap();
                        if calls.is_empty() {
                            assert_eq!(req.method, "server.version");
                            calls.push(req.method);
                            let err = RpcResponse::err(req.id, "Temporary version failure");
                            Frame::new(FrameKind::RpcResponse, 0, serde_json::to_vec(&err).unwrap())
                                .write_to(&mut peer).await.unwrap();
                            continue;
                        }
                        let reply = match req.method.as_str() {
                            "server.version" => {
                                let mut features = vec!["agent_launch.v10", "agent_commands.v10"];
                                if modern && agents { features.push(commands::FEATURE); }
                                if modern {
                                    features.extend(["feishu_schedules.v1", "feishu_grants.v1", "feishu_config_patch.v1"]);
                                }
                                if agents {
                                    features.push("agent_launch.v1");
                                }
                                json!({"features":features})
                            }
                            "feishu.schedule.state" if modern => json!({"tasks":[]}),
                            "feishu.grants.list" if modern => json!({"grants":[]}),
                            "agent.commands.list" if modern && agents => json!({"commands":[],"config_dir_checked":["claude"]}),
                            "agent.integrations.status" if agents => json!({"harnesses":[]}),
                            "webshell.status" | "feishu.status" => json!({}),
                            "feishu.get_config" => json!({"enabled":false, "revision":calls.len()}),
                            "feishu.update_config" if modern => {
                                assert_eq!(req.params, json!({"patch":{"enabled":true}}));
                                json!({})
                            }
                            "feishu.set_config" if !modern => {
                                assert_eq!(calls.last().unwrap(), "feishu.get_config");
                                assert_eq!(req.params["revision"], json!(calls.len() - 1));
                                assert_eq!(req.params["enabled"], true);
                                json!({})
                            }
                            method => panic!("unexpected settings request {method}"),
                        };
                        calls.push(req.method);
                        let ack = RpcResponse::ok(req.id, reply);
                        Frame::new(FrameKind::RpcResponse, 0, serde_json::to_vec(&ack).unwrap())
                            .write_to(&mut peer).await.unwrap();
                    }
                    calls
                };
                let read = async {
                    assert!(Report::load(&client).await.is_err());
                    let reports = tokio::join!(Report::load(&client), Report::load(&client));
                    for r in [reports.0.unwrap(), reports.1.unwrap()] {
                        assert_eq!(r.agent_launch, agents);
                        assert_eq!(r.commands.unwrap().is_some(), modern && agents);
                        assert!(r.agents.unwrap().harnesses.is_empty());
                        assert_eq!(r.features.schedules, modern);
                        assert_eq!(r.features.grants, modern);
                        assert!(r.collaborators.unwrap().grants.is_empty());
                        assert!(r.schedule.unwrap().tasks.is_empty());
                    }
                    Report::update_bot(&client, &json!({"enabled":true})).await.unwrap();
                    client.disconnect();
                };
                let (calls, ()) = tokio::time::timeout(std::time::Duration::from_secs(4),
                    async { tokio::join!(server, read) }).await.unwrap();
                let count = |key: &str| calls.iter().filter(|s| *s == key).count();
                // One failed attempt, then one shared successful retry.
                assert_eq!(count("server.version"), 2);
                assert_eq!(count("agent.integrations.status"), if agents { 2 } else { 0 });
                assert_eq!(count("agent.commands.list"), if modern && agents { 2 } else { 0 });
                assert_eq!(count("feishu.get_config"), if modern { 2 } else { 3 });
                assert_eq!(count(if modern { "feishu.update_config" } else { "feishu.set_config" }), 1);
                for key in ["feishu.schedule.state", "feishu.grants.list"] {
                    assert_eq!(count(key), if modern { 2 } else { 0 });
                }
            }
        });
    }
    #[test]
    fn feishu_settings_match_independent_version_flags() {
        assert_eq!(FeishuFeatures::read(&[]), FeishuFeatures::default());
        let partial = FeishuFeatures::read(&[
            "feishu_schedules.v1".into(), "feishu_grants.v1".into(), "feishu_oauth.v1".into(),
            "feishu_registration.v2".into(), "feishu_card_footer_test.v10".into(),
        ]);
        assert_eq!(partial, FeishuFeatures {
            schedules: true, grants: true, oauth: true, ..Default::default()
        });
        let other = FeishuFeatures::read(&[
            "feishu_registration.v1".into(), "feishu_card_footer_test.v1".into(),
            "feishu_permissions.v1".into(),
        ]);
        assert_eq!(other, FeishuFeatures {
            registration: true, footer_test: true, permissions: true, ..Default::default()
        });
    }
    #[test]
    fn schedule_triggers_and_patch_validation() -> Result<()> {
        let mut t = TaskDraft::read(&json!({"name":"Test","prompt":"hi"}), "codex");
        assert_eq!(t.fields(Language::English)?["trigger"]["cron"]["expression"], "0 9 * * 1-5");
        t.trigger = Trigger::Interval;
        t.minutes = "0".into();
        assert!(t.fields(Language::English).is_err());
        t.minutes = "45".into();
        assert_eq!(t.fields(Language::English)?["trigger"]["interval"]["minutes"], 45);
        t.trigger = Trigger::Once;
        t.at = "2027-01-20T14:00:00+08:00".into();
        assert_eq!(t.fields(Language::English)?["trigger"]["once"]["at"], "2027-01-20T06:00:00Z");
        let language = crate::language::Language::English;
        let mut defaults = Defaults::read(&Value::Null,language);
        assert_eq!(defaults.patch(language)?["schedule"]["tab_idle_close_hours"], 12.);
        defaults.group = true;
        defaults.target = "oc_".into();
        assert!(defaults.patch(language).is_err());
        defaults.group = false;
        defaults.limit = "0".into();
        assert!(defaults.patch(language).is_err());
        defaults.limit = "NaN".into();
        assert!(defaults.patch(language).is_err());
        Ok(())
    }
    #[test]
    #[ignore = "requires a running local Fugue server"]
    fn live_read_only_settings() -> Result<()> {
        let (client, _events) = FugueClient::connect_local()?;
        let report = crate::remote::runtime().block_on(Report::load(&client))?;
        report.agents?;
        report.web?;
        report.bot?;
        report.schedule?;
        Ok(())
    }
}
