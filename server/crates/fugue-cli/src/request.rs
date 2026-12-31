//! `LocalControlRequest`: the JSON line the CLI writes to a control socket, and its validation.

use crate::failure::{Failure, Result};
use serde_json::{Map, Value};

pub const PROTOCOL_VERSION: i64 = 1;
pub const TERMINAL_CREATOR: &str = "com.superlogical.terminal";
pub const SOCKET_ENV: &str = "FUGUE_SOCKET";
pub const STATE_DIR_ENV: &str = "FUGUE_STATE_DIR";
pub const PANE_ENV: &str = "FUGUE_PANE";
pub const SESSION_ENV: &str = "FUGUE_SESSION";
pub const CLI_ENV: &str = "FUGUE_CLI";

pub fn shell_flavor() -> String {
    format!("{TERMINAL_CREATOR}.shell")
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Request {
    pub op: String,
    pub block: Option<String>,
    pub target: Option<String>,
    pub session: Option<String>,
    pub window: Option<String>,
    pub index: Option<i64>,
    pub text: Option<String>,
    pub label: Option<String>,
    pub command: Option<Vec<String>>,
    pub cwd: Option<String>,
    pub direction: Option<String>,
    pub ratio: Option<i64>,
    pub amount: Option<f64>,
    pub enabled: Option<bool>,
    pub focus: Option<bool>,
    pub action: Option<String>,
    /// Numbers already in the form `JSONEncoder` gives a `ConfigurationValue` (doubles; whole
    /// ones without a fraction).
    pub args: Option<Map<String, Value>>,
    pub method: Option<String>,
    pub scope: Option<String>,
}

pub const OPERATIONS: &[&str] = &[
    "list", "whoami", "version", "inspect", "block-inspect", "capture", "send", "send-key", "new",
    "window-rename", "window-close", "split", "move", "swap", "resize", "focus", "zoom", "kill",
    "rename", "actions", "do", "call", "events", "web", "feishu",
];

pub const DIRECTIONS: &[&str] = &["left", "right", "up", "down"];

/// `new`: the `args` key naming the Feishu group the new tab's topics open in.
pub const NEW_FEISHU_CHAT_ARGUMENT: &str = "feishu_chat_id";
/// `new`: the `args` key opting out of the session's default Feishu group.
pub const NEW_NO_FEISHU_ROUTE_ARGUMENT: &str = "no_feishu_route";

impl Request {
    pub fn op(op: &str) -> Self {
        Request { op: op.to_string(), ..Default::default() }
    }

    pub fn call(method: &str, args: Map<String, Value>) -> Self {
        Request { op: "call".into(), method: Some(method.into()), args: Some(args), ..Default::default() }
    }

    /// The Feishu group a `new` request routes its tab's topics to, if any.
    pub fn new_tab_feishu_chat_id(&self) -> Option<&str> {
        if self.op != "new" {
            return None;
        }
        let chat = self.args.as_ref()?.get(NEW_FEISHU_CHAT_ARGUMENT)?.as_str()?.trim();
        (!chat.is_empty()).then_some(chat)
    }

    /// True when a `new` request opts out of inheriting the session's default Feishu group.
    pub fn new_tab_disable_feishu_route(&self) -> bool {
        self.op == "new"
            && self.args.as_ref().and_then(|a| a.get(NEW_NO_FEISHU_ROUTE_ARGUMENT)).and_then(Value::as_bool).unwrap_or(false)
    }

    /// Requests answered only after talking to Feishu, which can take longer than the usual
    /// local reply deadline.
    pub fn waits_for_feishu(&self) -> bool {
        self.op == "feishu" || self.new_tab_feishu_chat_id().is_some()
    }

    /// The request as JSON (absent fields left out, as `JSONEncoder` leaves out nil).
    pub fn to_value(&self) -> Value {
        let mut m = Map::new();
        m.insert("op".into(), Value::from(self.op.clone()));
        let mut put_s = |k: &str, v: &Option<String>| {
            if let Some(v) = v {
                m.insert(k.into(), Value::from(v.clone()));
            }
        };
        put_s("block", &self.block);
        put_s("target", &self.target);
        put_s("session", &self.session);
        put_s("window", &self.window);
        put_s("text", &self.text);
        put_s("label", &self.label);
        put_s("cwd", &self.cwd);
        put_s("direction", &self.direction);
        put_s("action", &self.action);
        put_s("method", &self.method);
        put_s("scope", &self.scope);
        if let Some(v) = self.index {
            m.insert("index".into(), Value::from(v));
        }
        if let Some(v) = &self.command {
            m.insert("command".into(), Value::from(v.clone()));
        }
        if let Some(v) = self.ratio {
            m.insert("ratio".into(), Value::from(v));
        }
        if let Some(v) = self.amount {
            m.insert("amount".into(), crate::json::encoder_number(v));
        }
        if let Some(v) = self.enabled {
            m.insert("enabled".into(), Value::from(v));
        }
        if let Some(v) = self.focus {
            m.insert("focus".into(), Value::from(v));
        }
        if let Some(v) = &self.args {
            m.insert("args".into(), Value::Object(v.clone()));
        }
        Value::Object(m)
    }

    /// The bytes sent on the wire (one line, no newline).
    pub fn encode(&self) -> String {
        crate::json::to_string(&self.to_value(), false, crate::json::Style::Encoder)
    }

    pub fn validate(&self) -> Result<()> {
        let bad = |m: &str| Err(Failure::new(m));
        if !OPERATIONS.contains(&self.op.as_str()) {
            return Err(Failure::new(format!("Unknown command: {}", self.op)));
        }
        for v in [
            &self.block, &self.target, &self.session, &self.window, &self.cwd, &self.direction,
            &self.label, &self.action, &self.method, &self.scope,
        ]
        .into_iter()
        .flatten()
        {
            if v.len() > 4096 || v.contains('\0') {
                return bad("Invalid command argument");
            }
        }
        let text_len = self.text.as_ref().map(|t| t.len()).unwrap_or(0);
        let cmd_empty = self.command.as_ref().map(|c| c.is_empty()).unwrap_or(false);
        let cmd_count = self.command.as_ref().map(|c| c.len()).unwrap_or(0);
        if text_len > 32768 || cmd_empty || cmd_count > 256 {
            return bad("Command arguments are too large or empty");
        }
        if let Some(command) = &self.command {
            if command[0].is_empty() || !command.iter().all(|a| !a.contains('\0') && a.len() <= 8192) {
                return bad("Invalid executable or argument");
            }
        }
        if let Some(scope) = &self.scope {
            if !["server", "session", "all"].contains(&scope.as_str()) {
                return bad("Event scope must be server, session or all");
            }
        }
        if let Some(direction) = &self.direction {
            if !DIRECTIONS.contains(&direction.as_str()) {
                return bad("Direction must be left, right, up or down");
            }
        }
        if let Some(ratio) = self.ratio {
            if !(1..=99).contains(&ratio) {
                return bad("Split ratio must be between 1 and 99");
            }
        }
        if let Some(amount) = self.amount {
            if !amount.is_finite() || amount <= 0.0 || amount > 1000.0 {
                return bad("Resize amount must be between 1 and 1000");
            }
        }
        if let Some(index) = self.index {
            if index != -1 && !(1..=999).contains(&index) {
                return bad("Window index must be 1..999 or -1");
            }
        }
        let op = self.op.as_str();
        if self.command.is_some() && !["new", "split"].contains(&op) {
            return bad("Only new and split accept a command");
        }
        let ok = (self.text.is_none() || ["send", "send-key", "rename", "window-rename"].contains(&op))
            && (self.label.is_none() || op == "new")
            && (self.cwd.is_none() || ["new", "split"].contains(&op))
            && (self.direction.is_none() || ["split", "move", "resize"].contains(&op))
            && (self.target.is_none() || ["move", "swap"].contains(&op))
            && (self.ratio.is_none() || ["split", "move"].contains(&op))
            && (self.amount.is_none() || op == "resize")
            && (self.enabled.is_none() || op == "zoom")
            && (self.focus.is_none() || ["new", "split", "move"].contains(&op))
            && (self.index.is_none() || op == "focus")
            && (self.action.is_none() || op == "do" || op == "web" || op == "feishu")
            && (self.args.is_none() || op == "do" || op == "call" || op == "feishu" || op == "new")
            && (self.method.is_none() || op == "call")
            && (self.scope.is_none() || op == "events");
        if !ok {
            return bad("A field does not apply to this command");
        }
        if let Some(cwd) = &self.cwd {
            let path = std::path::Path::new(cwd);
            if !is_absolute_path(cwd) || !path.is_dir() {
                return bad("Working directory must be an existing absolute directory");
            }
        }
        let needs_text = |t: &Option<String>| -> Result<()> {
            if t.is_none() {
                Err(Failure::new("This command requires text or a key"))
            } else {
                Ok(())
            }
        };
        match op {
            "send" | "send-key" | "window-rename" | "rename" => needs_text(&self.text)?,
            "new" => {
                if let Some(args) = &self.args {
                    let allowed = [NEW_FEISHU_CHAT_ARGUMENT, NEW_NO_FEISHU_ROUTE_ARGUMENT];
                    if args.is_empty() || !args.keys().all(|k| allowed.contains(&k.as_str())) {
                        return Err(Failure::new(format!(
                            "new accepts only {NEW_FEISHU_CHAT_ARGUMENT} or {NEW_NO_FEISHU_ROUTE_ARGUMENT}"
                        )));
                    }
                    let mut has_chat = false;
                    if let Some(raw) = args.get(NEW_FEISHU_CHAT_ARGUMENT) {
                        if !raw.as_str().is_some_and(|chat| !chat.trim().is_empty()) {
                            return Err(Failure::new(format!("new accepts only a non-empty {NEW_FEISHU_CHAT_ARGUMENT} argument")));
                        }
                        has_chat = true;
                    }
                    let mut has_no_route = false;
                    if let Some(raw) = args.get(NEW_NO_FEISHU_ROUTE_ARGUMENT) {
                        let Some(flag) = raw.as_bool() else {
                            return Err(Failure::new(format!("{NEW_NO_FEISHU_ROUTE_ARGUMENT} must be a boolean")));
                        };
                        has_no_route = flag;
                    }
                    if has_chat && has_no_route {
                        return bad("Choose either --feishu-chat or --no-feishu-route");
                    }
                }
            }
            "move" => {
                if self.block.is_none() || self.target.is_none() || self.direction.is_none() {
                    return bad("Move requires source block, direction and target block");
                }
            }
            "swap" => {
                if self.block.is_none() || self.target.is_none() {
                    return bad("Swap requires two block IDs");
                }
            }
            "resize" => {
                if self.direction.is_none() {
                    return bad("Resize requires a direction");
                }
            }
            "do" => {
                if self.action.as_deref().map(str::is_empty).unwrap_or(true) {
                    return bad("Do requires an action name");
                }
            }
            "call" => {
                if self.method.as_deref().map(str::is_empty).unwrap_or(true) {
                    return bad("Call requires a method name");
                }
            }
            "web" => {
                let sub = self.action.clone().unwrap_or_else(|| "url".into()).to_lowercase();
                if !["url", "qr", "status", "rotate", "on", "off"].contains(&sub.as_str()) {
                    return bad("Use fugue web url|qr|status|rotate|on|off");
                }
            }
            "feishu" => {
                let sub = self.action.clone().unwrap_or_else(|| "status".into()).to_lowercase();
                let valid = ["send", "title", "route", "chats", "status", "auth", "user_send", "trigger_reply"].contains(&sub.as_str())
                    || (sub.starts_with("schedule.") && sub.chars().count() > "schedule.".len());
                if !valid {
                    return bad("Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]");
                }
            }
            _ => {}
        }
        Ok(())
    }
}

/// An absolute path as the Swift CLI accepted one (`hasPrefix("/")`; a drive or UNC path on
/// Windows).
pub fn is_absolute_path(path: &str) -> bool {
    if cfg!(windows) {
        std::path::Path::new(path).is_absolute()
    } else {
        path.starts_with('/')
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn request(op: &str, args: Value) -> Request {
        Request { op: op.into(), args: args.as_object().cloned(), ..Default::default() }
    }

    fn refusal(op: &str, args: Value) -> String {
        request(op, args).validate().unwrap_err().message
    }

    #[test]
    fn new_takes_a_feishu_group_or_the_opt_out_and_nothing_else() {
        assert!(request("new", json!({"feishu_chat_id": "oc_a"})).validate().is_ok());
        assert!(request("new", json!({"no_feishu_route": true})).validate().is_ok());
        // An opt-out that is off leaves the group in force.
        assert!(request("new", json!({"feishu_chat_id": "oc_a", "no_feishu_route": false})).validate().is_ok());
        assert_eq!(refusal("new", json!({"other": "x"})), "new accepts only feishu_chat_id or no_feishu_route");
        assert_eq!(refusal("new", json!({})), "new accepts only feishu_chat_id or no_feishu_route");
        assert_eq!(refusal("new", json!({"feishu_chat_id": ""})), "new accepts only a non-empty feishu_chat_id argument");
        assert_eq!(refusal("new", json!({"feishu_chat_id": "  "})), "new accepts only a non-empty feishu_chat_id argument");
        assert_eq!(refusal("new", json!({"feishu_chat_id": 7})), "new accepts only a non-empty feishu_chat_id argument");
        assert_eq!(refusal("new", json!({"no_feishu_route": "true"})), "no_feishu_route must be a boolean");
        assert_eq!(
            refusal("new", json!({"feishu_chat_id": "oc_a", "no_feishu_route": true})),
            "Choose either --feishu-chat or --no-feishu-route"
        );
        assert_eq!(refusal("split", json!({"feishu_chat_id": "oc_a"})), "A field does not apply to this command");
    }

    #[test]
    fn feishu_route_is_a_feishu_action() {
        let route = Request { op: "feishu".into(), action: Some("route".into()), ..Default::default() };
        assert!(route.validate().is_ok());
        let bogus = Request { op: "feishu".into(), action: Some("bogus".into()), ..Default::default() };
        assert_eq!(bogus.validate().unwrap_err().message, "Use fugue feishu status|chats|send|title|route|auth|schedule [OPTIONS]");
    }

    #[test]
    fn only_requests_that_talk_to_feishu_wait_for_it() {
        let routed = request("new", json!({"feishu_chat_id": " oc_a "}));
        assert_eq!(routed.new_tab_feishu_chat_id(), Some("oc_a"));
        assert!(routed.waits_for_feishu());
        assert!(!routed.new_tab_disable_feishu_route());
        let opted_out = request("new", json!({"no_feishu_route": true}));
        assert!(opted_out.new_tab_disable_feishu_route());
        assert_eq!(opted_out.new_tab_feishu_chat_id(), None);
        assert!(!opted_out.waits_for_feishu());
        assert!(!Request::op("new").waits_for_feishu());
        assert!(Request::op("feishu").waits_for_feishu());
        // The keys mean nothing on another op.
        let call = request("call", json!({"feishu_chat_id": "oc_a", "no_feishu_route": true}));
        assert_eq!(call.new_tab_feishu_chat_id(), None);
        assert!(!call.new_tab_disable_feishu_route());
        assert!(!call.waits_for_feishu());
    }
}
